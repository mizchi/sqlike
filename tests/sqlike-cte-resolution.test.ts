import { test } from "node:test";
import assert from "node:assert/strict";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { compareSixQueries, sixPaths } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";

const message = (pattern: RegExp) => (error: unknown) =>
  error instanceof Error && pattern.test(error.message);
const escape = (text: string) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

const schema = [
  "CREATE TABLE t(a INTEGER PRIMARY KEY, b INTEGER)",
  "CREATE TABLE u(x INTEGER)",
  "CREATE TABLE d(v INTEGER)",
];
const seed = [
  "INSERT INTO t VALUES(1,10),(2,20),(3,30)",
  "INSERT INTO u VALUES(1),(2),(3)",
  "INSERT INTO d VALUES(7)",
];

async function pinnedAgree(sql: string[], expectError: boolean) {
  const native = new NodeDatabase(":memory:");
  const sqlite = await sqlite3InitModule();
  const official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  const errors: string[] = [];
  try {
    for (const s of [...schema, ...seed]) {
      native.raw.exec(s);
      official.raw.exec(s);
    }
    for (const q of sql) {
      if (!expectError) {
        assert.deepEqual(official.values(q), nativeValues(native, q), q);
        continue;
      }
      let expected = "";
      try {
        native.raw.exec(q);
      } catch (error) {
        expected = (error as Error).message;
      }
      assert.notEqual(expected, "", q);
      assert.throws(() => official.raw.exec(q), message(new RegExp(escape(expected))), q);
      errors.push(expected);
    }
  } finally {
    native.close();
    official.raw.close();
  }
  return errors;
}

// Forward references, recursion without RECURSIVE, unused CTEs, shadowing,
// recursive seeds of several arms and LIMIT/OFFSET subqueries over CTEs.
const queries = [
  "WITH c AS (SELECT * FROM e), e AS (SELECT 1 AS v) SELECT * FROM c",
  "WITH c AS (SELECT 1 AS v), e AS (SELECT * FROM f), f AS (SELECT v+1 AS v FROM c) SELECT * FROM e",
  "WITH c AS (SELECT * FROM d), d AS (SELECT a AS v FROM t) SELECT count(*) FROM c",
  "WITH k AS (SELECT 1 AS v) SELECT (WITH b AS (SELECT * FROM c), c AS (SELECT v FROM k) SELECT * FROM b)",
  "WITH e AS (WITH c AS (SELECT 2 AS v) SELECT * FROM c), c AS (SELECT * FROM e) SELECT * FROM c",
  "WITH b AS (SELECT * FROM b) SELECT 1",
  "WITH b AS (SELECT * FROM c), c AS (SELECT * FROM b) SELECT a FROM t ORDER BY a",
  "WITH c AS (SELECT abs(-9223372036854775808)) SELECT 1",
  "WITH c AS (SELECT nocol) SELECT 2",
  "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c",
  "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c AS x, c AS y WHERE x.n=y.n ORDER BY 1",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3 UNION ALL SELECT n+10 FROM c WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 INTERSECT SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT 1 UNION SELECT n+1 FROM c WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM t JOIN c ON t.a=c.n WHERE n<3) SELECT * FROM c",
  "WITH c AS (SELECT 2 AS v) SELECT x FROM u ORDER BY x LIMIT (SELECT v FROM c)",
  "WITH c AS (SELECT 1 AS v), e AS (SELECT v FROM c) SELECT x FROM u ORDER BY x LIMIT 1 OFFSET (SELECT v FROM e)",
  "SELECT a,(WITH c AS (SELECT a AS v) SELECT v FROM c LIMIT (SELECT 1)) FROM t ORDER BY a",
  "SELECT a,(WITH c AS (SELECT 2 AS v), e AS (SELECT a AS w) SELECT w FROM e LIMIT (SELECT v FROM c)) FROM t ORDER BY a",
  "SELECT a,(SELECT x FROM u ORDER BY x LIMIT (SELECT count(*) FROM t AS z WHERE z.a<2)) FROM t ORDER BY a",
  "SELECT a FROM t WHERE a=(SELECT x FROM u WHERE x=t.a LIMIT 1 OFFSET (SELECT 0)) ORDER BY a",
  "SELECT x FROM u ORDER BY x LIMIT true",
];

const errors = [
  "SELECT a,(SELECT x FROM u LIMIT a) FROM t",
  "SELECT a,(SELECT x FROM u LIMIT 1 OFFSET a) FROM t",
  "SELECT a,(SELECT x FROM u ORDER BY x LIMIT t.a) FROM t",
  "SELECT a,(SELECT count(*) FROM (SELECT x FROM u LIMIT a)) FROM t",
  "SELECT a FROM t WHERE a IN (SELECT x FROM u LIMIT a)",
  "SELECT a FROM t WHERE EXISTS (SELECT 1 FROM u LIMIT a-1)",
  "SELECT a,(SELECT x FROM u LIMIT (SELECT a)) FROM t",
  "SELECT a,(SELECT x FROM u LIMIT (SELECT b FROM t AS z WHERE z.a=t.a)) FROM t",
  "SELECT a,(SELECT x FROM u LIMIT 1 OFFSET (SELECT max(a) FROM t AS q WHERE q.a<t.a)) FROM t",
  "SELECT a,(WITH c AS (SELECT a AS v) SELECT x FROM u LIMIT (SELECT v FROM c)) FROM t",
  "SELECT x FROM u LIMIT x",
  "SELECT x AS y FROM u LIMIT y",
  "SELECT x FROM u ORDER BY x LIMIT 2 OFFSET x",
  "SELECT x FROM u LIMIT rowid",
  "UPDATE t SET b=(SELECT x FROM u LIMIT a)",
  "DELETE FROM t WHERE b=(SELECT x FROM u LIMIT 1 OFFSET a)",
  "INSERT INTO t(b) SELECT (SELECT x FROM u LIMIT a) FROM t",
  "WITH c AS (SELECT * FROM c) SELECT * FROM c",
  "WITH t AS (SELECT * FROM t) SELECT * FROM t",
  "WITH u AS (SELECT x*10 AS x FROM u) SELECT * FROM u",
  "WITH c AS (SELECT * FROM e), e AS (SELECT * FROM c) SELECT * FROM c",
  "WITH c AS (SELECT * FROM e), e AS (SELECT * FROM c) SELECT * FROM e",
  "WITH c AS (SELECT (SELECT count(*) FROM c)) SELECT * FROM c",
  "WITH e AS (SELECT * FROM g) SELECT * FROM e",
  "WITH c AS (SELECT 1), c AS (SELECT 2) SELECT * FROM c",
  "WITH c AS (SELECT 1), C AS (SELECT 2) SELECT 3",
  "WITH k AS (SELECT 1 AS v) SELECT (WITH c AS (SELECT v+1 AS v FROM c) SELECT v FROM c) FROM k",
  "WITH RECURSIVE c AS (SELECT * FROM c) SELECT * FROM c",
  "WITH c(n) AS (SELECT 1 UNION ALL SELECT (SELECT max(n) FROM c) LIMIT 3) SELECT * FROM c",
  "WITH c(n) AS (SELECT n FROM c UNION ALL SELECT 1) SELECT * FROM c",
  "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n IN (SELECT n FROM c) LIMIT 3) SELECT * FROM c",
  "WITH k AS (SELECT nocol FROM t), b AS (SELECT * FROM b) SELECT * FROM k, b",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3 UNION ALL SELECT 7) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION SELECT n+1 FROM c WHERE n<3 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT x.n+1 FROM c AS x, c AS y WHERE x.n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 INTERSECT SELECT n FROM c) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM (SELECT n FROM c) WHERE n<3) SELECT * FROM c",
];

test("CTE forward references, unused CTEs, implicit recursion and LIMIT scopes match native SQLite on six paths", async () => {
  await pinnedAgree(queries, false);
  await compareSixQueries(queries, schema, seed);
});

test("self references, cycles, duplicates and LIMIT/OFFSET outer columns fail with SQLite's message before any write", async () => {
  const expected = await pinnedAgree(errors, true);
  const native = new NodeDatabase(":memory:");
  const db = new MoonDatabase();
  try {
    for (const s of [...schema, ...seed]) {
      native.raw.exec(s);
      db.run(s);
    }
    for (const [i, sql] of errors.entries())
      assert.throws(() => db.run(sql), message(new RegExp(`^${escape(expected[i]!)}$`)), sql);
    for (const table of ["t", "u", "d"]) {
      const read = `SELECT * FROM ${table} ORDER BY 1`;
      assert.deepEqual(db.values(read), nativeValues(native, read), table);
    }
  } finally {
    db.close();
    native.close();
  }
  // Catalogs reject the same statements when they are built.
  for (const sql of ["UPDATE t SET b=(SELECT x FROM u LIMIT a)", errors[17]!]) {
    await assert.rejects(
      sixPaths(schema, [{ name: "bad", sql, write: sql.startsWith("UPDATE") }]),
      message(/no such column: a|circular reference: c/),
      sql,
    );
  }
});
