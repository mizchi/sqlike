// The error texts applications read, against native SQLite: CHECK constraint
// names, STRICT and datatype errors, names already taken, the kind a DROP or
// a write needs, PRIMARY KEY and DEFAULT definitions, unknown functions and
// their argument counts, which error a statement with several reports, and
// the texts of row values, sub-selects, joins, parameters and JSON paths.
// Each case runs on native SQLite 3.53.4, sqlite-wasm 3.54.1 and the SQLike
// JS and Wasm builds: every statement's outcome, and the schema after, must
// be identical. The runtime errors run on all six SQLike paths too.
import { test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { readFileSync } from "node:fs";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { sixPaths } from "./compatibility/six-paths.ts";
import { aotValue } from "../src/aot-values.ts";
import type { Cell, Value } from "../src/contract.ts";

type Runtime = typeof js;
const wasm = (
  await WebAssembly.instantiate(
    readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"),
    {},
    { builtins: ["js-string"], importedStringConstants: "_" },
  )
).instance.exports as unknown as Runtime;
const sqlite = await sqlite3InitModule();

type Out = Value[][] | { error: string };
type Run = (query: string) => Out;
type Group = { topic: string; setup: string[]; cases: string[][] };
const groups: Group[] = JSON.parse(readFileSync("tests/fixtures/sqlite-error-texts.json", "utf8"));

const nativeSide = (): Run => {
  const db = new DatabaseSync(":memory:");
  return (query) => {
    try {
      const stmt = db.prepare(query);
      stmt.setReadBigInts(true);
      stmt.setReturnArrays(true);
      if (stmt.columns().length === 0) {
        stmt.run();
        return [];
      }
      return stmt.all() as unknown as Value[][];
    } catch (error) {
      return { error: (error as Error).message };
    }
  };
};
const officialSide = (db: InstanceType<typeof sqlite.oo1.DB>): Run => (query) => {
  try {
    return db.exec(query, { rowMode: "array", returnValue: "resultRows" }) as Value[][];
  } catch (error) {
    return { error: (error as Error).message.replace(/^SQLITE_\w+: sqlite3 result code \d+: /, "") };
  }
};
const sqlikeSide = (runtime: Runtime): Run => {
  const db = runtime.database_open();
  return (query) => {
    const out = JSON.parse(runtime.database_exec(db, query, "[]", false));
    if (out.error) return { error: String(out.error.message ?? out.error) };
    return ((out.rows ?? []) as Record<string, Cell>[]).map((row) => Object.values(row).map(aotValue));
  };
};
// sqlite-wasm returns numbers where node:sqlite returns safe bigints.
const normal = (o: unknown) =>
  JSON.stringify(o, (_k, v) =>
    typeof v === "bigint"
      ? Number.isSafeInteger(Number(v))
        ? Number(v)
        : v.toString()
      : v instanceof Uint8Array
        ? [...v]
        : v,
  );
const schema =
  "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE name NOT LIKE 'sqlite_autoindex%' ORDER BY type, name";

/** Every statement's outcome, then the schema, on one engine. */
function observe(run: Run, setup: string[], steps: string[]) {
  for (const query of setup) {
    const out = run(query);
    assert.ok(Array.isArray(out), `setup ${query}: ${normal(out)}`);
  }
  return [...steps.map(run), run(schema)];
}

for (const group of groups) {
  test(`error texts: ${group.topic}`, () => {
    for (const steps of group.cases) {
      const label = steps.join(" ; ");
      const expected = observe(nativeSide(), group.setup, steps);
      const db = new sqlite.oo1.DB(":memory:");
      try {
        assert.equal(normal(observe(officialSide(db), group.setup, steps)), normal(expected), `3.54.1: ${label}`);
      } finally {
        db.close();
      }
      assert.deepEqual(observe(sqlikeSide(js), group.setup, steps), expected, `js: ${label}`);
      assert.deepEqual(observe(sqlikeSide(wasm), group.setup, steps), expected, `wasm: ${label}`);
    }
  });
}

// The texts themselves, so that a change on either side is read here.
test("error texts read as SQLite writes them", () => {
  const run = sqlikeSide(js);
  for (const query of [
    "CREATE TABLE c(a CHECK(a > 0), b, CONSTRAINT k CHECK(b < 10), CHECK(\"a\" <> 5))",
    "CREATE TABLE s(x INT) STRICT",
    "CREATE TABLE t(a, b)",
    "CREATE VIEW v AS SELECT * FROM t",
  ])
    run(query);
  const cases: [string, string][] = [
    ["INSERT INTO c VALUES(0, 1)", "CHECK constraint failed: a > 0"],
    ["INSERT INTO c VALUES(1, 11)", "CHECK constraint failed: k"],
    ["INSERT INTO c VALUES(5, 1)", "CHECK constraint failed: a"],
    ["INSERT INTO s VALUES('x')", "cannot store TEXT value in INT column s.x"],
    ["SELECT 1 LIMIT 'a'", "datatype mismatch"],
    ["CREATE TABLE \"T\"(x)", 'table "T" already exists'],
    ["CREATE INDEX v ON t(a)", "there is already a table named v"],
    ["DROP TABLE v", "use DROP VIEW to delete view v"],
    ["INSERT INTO v VALUES(1, 2)", "cannot modify v because it is a view"],
    ["INSERT INTO T(zz) VALUES(1)", "table T has no column named zz"],
    ["CREATE TABLE q(a PRIMARY KEY, b PRIMARY KEY)", 'table "q" has more than one primary key'],
    ["CREATE TABLE q(a DEFAULT (b))", "default value of column [a] is not constant"],
    ["SELECT NoSuch(1)", "no such function: NoSuch"],
    ["SELECT Abs(1, 2)", "wrong number of arguments to function Abs()"],
    ["SELECT a FROM t WHERE Sum(a)", "misuse of aggregate function Sum()"],
    ["SELECT abs(a) OVER () FROM t", "abs() may not be used as a window function"],
    ["SELECT nosuch(zz) FROM t", "no such column: zz"],
    ["SELECT nosuch1(nosuch2())", "no such function: nosuch2"],
    ["SELECT abs(1, nosuch())", "wrong number of arguments to function abs()"],
    ['SELECT "zz" FROM t', 'no such column: "zz" - should this be a string literal in single-quotes?'],
    ["SELECT (SELECT 1, 2)", "sub-select returns 2 columns - expected 1"],
    ["SELECT (1, 2) = (1, 2, 3)", "row value misused"],
    ["SELECT a FROM t HAVING a > 0", "HAVING clause on a non-aggregate query"],
    ["SELECT ?0", "variable number must be between ?1 and ?32766"],
    ["SELECT json_extract('{}', 'a')", "bad JSON path: 'a'"],
    ["SELECT json_set('{}', '$.a')", "json_set() needs an odd number of arguments"],
    ["VALUES(1), (1, 2)", "all VALUES must have the same number of terms"],
  ];
  for (const [query, message] of cases) assert.deepEqual(run(query), { error: message }, query);
});

// A RAISE message that reads like a datatype error keeps the trigger's code
// on the paths that report one; a STRICT error keeps the datatype code.
test("error codes follow the error, not its text", async () => {
  const definitions = [
    "CREATE TABLE g(a)",
    "CREATE TRIGGER gt BEFORE INSERT ON g BEGIN SELECT RAISE(ABORT, 'cannot store custom'); END",
    "CREATE TABLE s(x INT) STRICT",
  ];
  const queries = ["INSERT INTO g VALUES(1)", "INSERT INTO s VALUES('a')"];
  const steps = queries.map((sql, i) => ({ name: `q${i}`, sql, write: true }));
  const codes: Record<number, string> = { 1811: "SQLITE_CONSTRAINT_TRIGGER", 3091: "SQLITE_CONSTRAINT_DATATYPE" };
  const paths = await sixPaths(definitions, steps);
  const native = new DatabaseSync(":memory:");
  try {
    for (const sql of definitions) native.exec(sql);
    for (const step of steps) {
      let expected: { message: string; code: string | undefined } = { message: "", code: undefined };
      try {
        native.prepare(step.sql).run();
      } catch (error) {
        const e = error as Error & { errcode: number };
        expected = { message: e.message, code: codes[e.errcode] };
      }
      assert.ok(expected.code, step.sql);
      let reported = 0;
      for (const [i, path] of paths.entries()) {
        const got = await path.execute(step.name).then(
          () => ({ message: "", code: undefined }),
          (error: Error & { code?: string }) => ({ message: error.message, code: error.code }),
        );
        assert.equal(got.message, expected.message, `${i}: ${step.sql}`);
        if (got.code === undefined) continue;
        reported++;
        assert.equal(got.code, expected.code, `${i}: ${step.sql}`);
      }
      assert.ok(reported > 0, step.sql);
    }
  } finally {
    native.close();
    await Promise.all(paths.map((p) => p.close()));
  }
});

// Where SQLite would run the statement and SQLike cannot, the refusal stays
// SQLike's own and names what is missing.
test("error texts: SQLike's own refusals do not read as SQLite's", () => {
  const run = sqlikeSide(js);
  run("CREATE TABLE t(a)");
  assert.deepEqual(run("SELECT abs(DISTINCT a) FROM t"), { error: "unsupported SQL DISTINCT on abs" });
  assert.deepEqual(run("SELECT sqlite_source_id()"), { error: "unsupported SQL function or arity: sqlite_source_id" });
  assert.deepEqual(run("SELECT (1, 2) = (SELECT 1, 2)"), { error: "unsupported row value subquery operand" });
});

// Constraint and datatype errors raised while statements run, on plain SQL,
// portable AOT and binary defined, each on JS and Wasm.
test("runtime error texts match SQLite on six paths", async () => {
  const definitions = [
    'CREATE TABLE c(a CHECK(a > 0), b, CONSTRAINT k CHECK(b < 10), CHECK("a" <> 5))',
    "CREATE TABLE s(x INT, y TEXT) STRICT",
    "CREATE TABLE n(x NOT NULL, u UNIQUE)",
  ];
  const queries = [
    "INSERT INTO c VALUES(0, 1)",
    "INSERT INTO c VALUES(1, 11)",
    "INSERT INTO c VALUES(5, 1)",
    "INSERT INTO c VALUES(1, 1)",
    "UPDATE c SET b = 20",
    "INSERT INTO s VALUES('a', 'b')",
    "INSERT INTO s VALUES(1, x'00')",
    "INSERT INTO s VALUES(1.5, 'b')",
    "INSERT INTO n VALUES(NULL, 1)",
    "INSERT INTO n VALUES(1, 1)",
    "INSERT INTO n VALUES(2, 1)",
    "SELECT * FROM c",
    "SELECT 1 LIMIT 'a'",
    "SELECT 1 LIMIT 1 OFFSET 'x'",
  ];
  const steps = queries.map((sql, i) => ({ name: `q${i}`, sql, write: /^\s*(INSERT|UPDATE|DELETE)\b/i.test(sql) }));
  const paths = await sixPaths(definitions, steps);
  const native = nativeSide();
  try {
    for (const sql of definitions) native(sql);
    for (const step of steps) {
      const expected = native(step.sql);
      for (const [i, path] of paths.entries()) {
        let got: Out;
        try {
          got = (await path.execute(step.name)) as Value[][];
        } catch (error) {
          got = { error: (error as Error).message };
        }
        assert.equal(normal(got), normal(expected), `${i}: ${step.sql}`);
      }
    }
  } finally {
    await Promise.all(paths.map((p) => p.close()));
  }
});
