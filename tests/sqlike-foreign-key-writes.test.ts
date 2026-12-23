// SQLite compiles a write's foreign key checks, actions and triggers before it
// reads a row (`sqlite3FkCheck`, `sqlite3FkOldmask`, `fkActionTrigger`), so a
// key it cannot resolve fails the statement however many rows it matches: a
// parent table dropped while the children's keys were NULL (`no such table`),
// a view or a parent without the key (`foreign key mismatch`). An UPDATE that
// changes no key column checks nothing, and an INSERT of one row outside a
// trigger does not look at the keys that reference its table. These states
// are reachable with foreign keys on; each statement runs on SQLite and on
// SQLike's JS and Wasm engines, dynamic and prepared.
import { test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { readFileSync } from "node:fs";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { aotValue } from "../src/aot-values.ts";
import type { Cell } from "../src/contract.ts";

type Engine = typeof js;
const wasm = (
  await WebAssembly.instantiate(
    readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"),
    {},
    { builtins: ["js-string"], importedStringConstants: "_" },
  )
).instance.exports as unknown as Engine;

const json = (value: unknown) => JSON.stringify(value, (_k, v) => (typeof v === "bigint" ? `${v}n` : v));
const message = (run: () => unknown) => {
  try {
    run();
    return "ok";
  } catch (error) {
    return (error as Error).message;
  }
};
const outcome = (text: string) => {
  const out = JSON.parse(text);
  if (out.error) throw Error(String(out.error.message ?? out.error));
  return (out.rows as (Cell[] | Record<string, Cell>)[]).map((row) =>
    (Array.isArray(row) ? row : Object.values(row)).map(aotValue),
  );
};

type Case = { setup: string[]; statement: string; check?: string; native?: string };

function compare(name: string, { setup, statement, check = "SELECT * FROM c", native: expected }: Case) {
  const native = new DatabaseSync(":memory:", { enableForeignKeyConstraints: true });
  try {
    for (const step of setup) native.exec(step);
    const result = message(() => native.exec(statement));
    if (expected !== undefined) assert.equal(result, expected, `${name}: SQLite`);
    const rows = json(native.prepare(check).all().map((row) => Object.values(row as object)));
    for (const [engineName, engine] of [["js", js], ["wasm", wasm]] as const) {
      for (const prepared of [false, true]) {
        const label = `${name} (${engineName}${prepared ? ", prepared" : ""})`;
        const db = engine.database_open();
        for (const step of setup) outcome(engine.database_exec(db, step, "[]", false));
        const got = message(() =>
          outcome(
            prepared
              ? engine.database_prepared_exec(engine.database_prepare(db, statement), "[]", false, true)
              : engine.database_exec(db, statement, "[]", false),
          ),
        );
        assert.equal(got, result, label);
        const after = outcome(engine.database_query_values(db, check, "[]"));
        const plain = after.map((row) => row.map((v) => (typeof v === "bigint" ? Number(v) : v)));
        assert.equal(json(plain), rows, `${label}: ${check}`);
      }
    }
  } finally {
    native.close();
  }
}

const dropped = [
  "CREATE TABLE p(id INTEGER PRIMARY KEY)",
  "CREATE TABLE c(x REFERENCES p, z)",
  "INSERT INTO c VALUES(NULL, 0)",
  "DROP TABLE p",
];
const missing = "no such table: main.p";
const withTrigger = (event: string, body: string) => [
  ...dropped,
  "CREATE TABLE t(a, b)",
  "INSERT INTO t VALUES(1, 1)",
  `CREATE TRIGGER tr AFTER ${event} ON t BEGIN ${body}; END`,
];

test("a child whose parent table was dropped: only writes to its keys fail", () => {
  const unique = ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p, z UNIQUE)",
    "INSERT INTO c VALUES(NULL, 0), (NULL, 1)", "DROP TABLE p"];
  const cases: Record<string, Case> = {
    "UPDATE of another column": { setup: dropped, statement: "UPDATE c SET z = 1", native: "ok" },
    "UPDATE of another column, no row": { setup: dropped, statement: "UPDATE c SET z = 1 WHERE 0", native: "ok" },
    "UPDATE … RETURNING": { setup: dropped, statement: "UPDATE c SET z = 2 RETURNING z", native: "ok" },
    "UPDATE … FROM": { setup: [...dropped, "CREATE TABLE o(y)", "INSERT INTO o VALUES(7)"],
      statement: "UPDATE c SET z = o.y FROM o", native: "ok" },
    "UPDATE of another column fails on its own constraint": { setup: unique,
      statement: "UPDATE c SET z = 1 WHERE z = 0", native: "UNIQUE constraint failed: c.z" },
    "UPDATE of the key": { setup: dropped, statement: "UPDATE c SET x = NULL", native: missing },
    "UPDATE of the key, no row": { setup: dropped, statement: "UPDATE c SET x = 1 WHERE 0", native: missing },
    "UPDATE of both": { setup: dropped, statement: "UPDATE c SET z = 1, x = NULL", native: missing },
    "UPDATE … FROM of the key": { setup: [...dropped, "CREATE TABLE o(y)"],
      statement: "UPDATE c SET x = NULL FROM o", native: missing },
    "INTEGER PRIMARY KEY child, other column": {
      setup: ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(id INTEGER PRIMARY KEY REFERENCES p, z)", "DROP TABLE p"],
      statement: "UPDATE c SET z = 1", native: "ok" },
    "INTEGER PRIMARY KEY child, its key": {
      setup: ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(id INTEGER PRIMARY KEY REFERENCES p, z)", "DROP TABLE p"],
      statement: "UPDATE c SET id = 1 WHERE 0", native: missing },
    "a generated key that reads the column": {
      setup: ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(z, g AS (z + 1) REFERENCES p)", "DROP TABLE p"],
      statement: "UPDATE c SET z = 1 WHERE 0", native: missing },
    "DELETE": { setup: dropped, statement: "DELETE FROM c", native: missing },
    "DELETE, no row": { setup: dropped, statement: "DELETE FROM c WHERE 0", native: missing },
    "INSERT": { setup: dropped, statement: "INSERT INTO c VALUES(NULL, 1)", native: missing },
    "INSERT … SELECT, no row": { setup: dropped, statement: "INSERT INTO c SELECT 1, 2 WHERE 0", native: missing },
    "REPLACE": { setup: dropped, statement: "REPLACE INTO c VALUES(NULL, 1)", native: missing },
    "upsert": { setup: unique, statement: "INSERT INTO c VALUES(NULL, 0) ON CONFLICT(z) DO UPDATE SET z = 5", native: missing },
    "the parent named in another case": {
      setup: ["CREATE TABLE p(id INTEGER PRIMARY KEY)", 'CREATE TABLE c(x REFERENCES "P", z)', "DROP TABLE p"],
      statement: "INSERT INTO c VALUES(NULL, 1)", native: "no such table: main.P" },
    "two missing parents: the last key declared": {
      setup: ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE q(id INTEGER PRIMARY KEY)",
        "CREATE TABLE c(x REFERENCES p, y REFERENCES q)", "DROP TABLE p", "DROP TABLE q"],
      statement: "INSERT INTO c VALUES(NULL, NULL)", native: "no such table: main.q" },
    "names are resolved first": { setup: dropped, statement: "UPDATE c SET x = 1 WHERE nosuch = 1", native: "no such column: nosuch" },
    "SET names are resolved first": { setup: dropped, statement: "UPDATE c SET nosuch = 1", native: "no such column: nosuch" },
    "DELETE names are resolved first": { setup: dropped, statement: "DELETE FROM c WHERE nosuch", native: "no such column: nosuch" },
    "DROP TABLE of the child": { setup: dropped, statement: "DROP TABLE c", check: "SELECT name FROM sqlite_schema", native: "ok" },
    "foreign keys off": { setup: ["PRAGMA foreign_keys = OFF", "CREATE TABLE c(x REFERENCES p, z)", "INSERT INTO c VALUES(1, 0)"],
      statement: "UPDATE c SET x = 2", native: "ok" },
  };
  for (const [name, c] of Object.entries(cases)) compare(name, c);
});

test("triggers that write the child fail when the statement is prepared, without a row", () => {
  const cases: Record<string, Case> = {
    "INSERT trigger inserting into the child, no row": {
      setup: withTrigger("INSERT", "INSERT INTO c VALUES(NULL, 9)"), statement: "INSERT INTO t SELECT 1, 1 WHERE 0",
      check: "SELECT * FROM t", native: missing },
    "UPDATE trigger updating another column of the child": {
      setup: withTrigger("UPDATE", "UPDATE c SET z = 9"), statement: "UPDATE t SET a = 2", native: "ok" },
    "UPDATE trigger updating the key, no row": {
      setup: withTrigger("UPDATE", "UPDATE c SET x = NULL"), statement: "UPDATE t SET a = 2 WHERE 0", native: missing },
    "DELETE trigger deleting from the child, no row": {
      setup: withTrigger("DELETE", "DELETE FROM c"), statement: "DELETE FROM t WHERE 0", native: missing },
    "UPDATE OF a column the statement does not set": {
      setup: withTrigger("UPDATE OF b", "INSERT INTO c VALUES(NULL, 9)"), statement: "UPDATE t SET a = 2 WHERE 0", native: "ok" },
    "UPDATE OF a column the statement sets": {
      setup: withTrigger("UPDATE OF b", "INSERT INTO c VALUES(NULL, 9)"), statement: "UPDATE t SET b = 2 WHERE 0", native: missing },
    "a WHEN that is never true": {
      setup: [...dropped, "CREATE TABLE t(a)", "CREATE TRIGGER tr AFTER INSERT ON t WHEN 0 BEGIN INSERT INTO c VALUES(NULL, 9); END"],
      statement: "INSERT INTO t VALUES(1)", check: "SELECT * FROM t", native: missing },
    "a trigger fired by the trigger, no row": {
      setup: [...dropped, "CREATE TABLE t(a)", "CREATE TABLE u(a)",
        "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO u VALUES(1); END",
        "CREATE TRIGGER tu AFTER INSERT ON u BEGIN INSERT INTO c VALUES(NULL, 9); END"],
      statement: "INSERT INTO t SELECT 1 WHERE 0", check: "SELECT * FROM t", native: missing },
    "a trigger on the child itself": {
      setup: [...dropped, "CREATE TRIGGER tc AFTER UPDATE ON c BEGIN INSERT INTO c VALUES(NULL, 9); END"],
      statement: "UPDATE c SET z = 1 WHERE 0", native: missing },
    "a recursive trigger that updates another column": {
      setup: [...dropped, "CREATE TABLE t(a)",
        "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO t SELECT 1 WHERE 0; UPDATE c SET z = 1; END"],
      statement: "INSERT INTO t VALUES(1)", native: "ok" },
    "a trigger that only reads the child": {
      setup: [...dropped, "CREATE TABLE t(a)", "CREATE TRIGGER tr AFTER INSERT ON t BEGIN SELECT * FROM c; END"],
      statement: "INSERT INTO t VALUES(1)", check: "SELECT * FROM t", native: "ok" },
    "the newest trigger first": {
      setup: [...dropped, "CREATE TABLE q(id INTEGER PRIMARY KEY)", "CREATE TABLE d(x REFERENCES q)", "DROP TABLE q",
        "CREATE TABLE t(a)", "CREATE TRIGGER t1 AFTER INSERT ON t BEGIN INSERT INTO c VALUES(NULL, 1); END",
        "CREATE TRIGGER t2 AFTER INSERT ON t BEGIN INSERT INTO d VALUES(NULL); END"],
      statement: "INSERT INTO t SELECT 1 WHERE 0", check: "SELECT * FROM t", native: "no such table: main.q" },
    "an INSERT's BEFORE triggers before its AFTER triggers": {
      setup: [...dropped, "CREATE TABLE t(a)", "CREATE TRIGGER t1 BEFORE INSERT ON t BEGIN SELECT nosuch FROM t; END",
        "CREATE TRIGGER t2 AFTER INSERT ON t BEGIN INSERT INTO c VALUES(NULL, 1); END"],
      statement: "INSERT INTO t SELECT 1 WHERE 0", check: "SELECT * FROM t", native: "no such column: nosuch" },
    "OR REPLACE reaches the trigger's INSERT": {
      setup: [...dropped, "CREATE TABLE q(id INTEGER PRIMARY KEY)", "CREATE TABLE r(x REFERENCES p, y REFERENCES q ON DELETE CASCADE)",
        "CREATE TABLE t(a)", "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO q VALUES(new.a); END"],
      statement: "INSERT OR REPLACE INTO t SELECT 1 WHERE 0", check: "SELECT * FROM t", native: missing },
    "a plain INSERT does not": {
      setup: [...dropped, "CREATE TABLE q(id INTEGER PRIMARY KEY)", "CREATE TABLE r(x REFERENCES p, y REFERENCES q ON DELETE CASCADE)",
        "CREATE TABLE t(a)", "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO q VALUES(new.a); END"],
      statement: "INSERT INTO t VALUES(1)", check: "SELECT * FROM q", native: "ok" },
    "a nested trigger's own names": {
      setup: ["CREATE TABLE t(a)", "CREATE TABLE u(a)", "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO u VALUES(1); END",
        "CREATE TRIGGER tu AFTER INSERT ON u BEGIN SELECT nosuch FROM u; END"],
      statement: "INSERT INTO t SELECT 1 WHERE 0", check: "SELECT * FROM t", native: "no such column: nosuch" },
  };
  for (const [name, c] of Object.entries(cases)) compare(name, c);
});

test("foreign key actions that write the child are prepared with the statement", () => {
  const parent = (child: string, extra: string[] = []) => [
    ...dropped, "CREATE TABLE q(id INTEGER PRIMARY KEY, v)", child, ...extra, "INSERT INTO q VALUES(1, 0)",
  ];
  const Q = "SELECT * FROM q";
  const cases: Record<string, Case> = {
    "ON DELETE CASCADE, no row": { setup: parent("CREATE TABLE r(x REFERENCES p, y REFERENCES q ON DELETE CASCADE)"),
      statement: "DELETE FROM q WHERE 0", check: Q, native: missing },
    "ON DELETE CASCADE": { setup: parent("CREATE TABLE r(x REFERENCES p, y REFERENCES q ON DELETE CASCADE)"),
      statement: "DELETE FROM q", check: Q, native: missing },
    "ON DELETE SET NULL": { setup: parent("CREATE TABLE r(x REFERENCES p, y REFERENCES q ON DELETE SET NULL)"),
      statement: "DELETE FROM q", check: Q, native: "ok" },
    "ON DELETE SET DEFAULT": { setup: parent("CREATE TABLE r(x REFERENCES p, y REFERENCES q ON DELETE SET DEFAULT)"),
      statement: "DELETE FROM q WHERE 0", check: Q, native: "ok" },
    "ON DELETE RESTRICT": { setup: parent("CREATE TABLE r(x REFERENCES p, y REFERENCES q ON DELETE RESTRICT)"),
      statement: "DELETE FROM q WHERE 0", check: Q, native: "ok" },
    "ON UPDATE CASCADE": { setup: parent("CREATE TABLE r(x REFERENCES p, y REFERENCES q ON UPDATE CASCADE)"),
      statement: "UPDATE q SET id = 2", check: Q, native: "ok" },
    "two cascades": {
      setup: [...dropped, "CREATE TABLE q(id INTEGER PRIMARY KEY)",
        "CREATE TABLE r(id INTEGER PRIMARY KEY, y REFERENCES q ON DELETE CASCADE)",
        "CREATE TABLE s(z REFERENCES r ON DELETE CASCADE, x REFERENCES p)", "INSERT INTO q VALUES(1)"],
      statement: "DELETE FROM q WHERE 0", check: Q, native: missing },
    "a cascade into a table whose trigger writes the child": {
      setup: parent("CREATE TABLE r(y REFERENCES q ON DELETE CASCADE)",
        ["CREATE TRIGGER tr AFTER DELETE ON r BEGIN INSERT INTO c VALUES(NULL, 1); END"]),
      statement: "DELETE FROM q WHERE 0", check: Q, native: missing },
    "a trigger before an action": {
      setup: parent("CREATE TABLE r(x REFERENCES p, y REFERENCES q ON DELETE CASCADE)",
        ["CREATE TABLE p2(id INTEGER PRIMARY KEY)", "CREATE TABLE s(x REFERENCES p2)", "DROP TABLE p2",
          "CREATE TRIGGER tq AFTER DELETE ON q BEGIN INSERT INTO s VALUES(NULL); END"]),
      statement: "DELETE FROM q WHERE 0", check: Q, native: "no such table: main.p2" },
    "ON UPDATE CASCADE when the key is not set": {
      setup: parent("CREATE TABLE r(x REFERENCES p, y REFERENCES q ON UPDATE CASCADE)",
        ["CREATE TRIGGER tr AFTER UPDATE ON r BEGIN INSERT INTO r VALUES(NULL, NULL); END"]),
      statement: "UPDATE q SET v = 1", check: Q, native: "ok" },
    "ON UPDATE CASCADE into a table whose trigger writes the child": {
      setup: parent("CREATE TABLE r(x REFERENCES p, y REFERENCES q ON UPDATE CASCADE)",
        ["CREATE TRIGGER tr AFTER UPDATE ON r BEGIN INSERT INTO r VALUES(NULL, NULL); END"]),
      statement: "UPDATE q SET id = 2 WHERE 0", check: Q, native: missing },
  };
  for (const [name, c] of Object.entries(cases)) compare(name, c);
});

test("a write's names, triggers and actions fail in SQLite's order", () => {
  const nested = (inner: string, outer: string) => [
    "CREATE TABLE root(a)", "CREATE TABLE u(a)", "CREATE TABLE p(k)", "CREATE TABLE c(x REFERENCES p(k))",
    `CREATE TRIGGER tu AFTER INSERT ON u BEGIN ${inner}; END`, `CREATE TRIGGER tr AFTER INSERT ON root BEGIN ${outer}; END`,
  ];
  const mismatch = 'foreign key mismatch - "c" referencing "p"';
  // Each child's trigger writes a child of a dropped parent, m1 or m2.
  const children = (first: string, second: string) => [
    "CREATE TABLE p(id INTEGER PRIMARY KEY)", `CREATE TABLE ${first}(y REFERENCES p ON DELETE CASCADE)`,
    `CREATE TABLE ${second}(y REFERENCES p ON DELETE CASCADE)`, "CREATE TABLE m1(id INTEGER PRIMARY KEY)",
    "CREATE TABLE m2(id INTEGER PRIMARY KEY)", "CREATE TABLE d1(x REFERENCES m1)", "CREATE TABLE d2(x REFERENCES m2)",
    "DROP TABLE m1", "DROP TABLE m2",
    "CREATE TRIGGER t1 AFTER DELETE ON c1 BEGIN INSERT INTO d1 VALUES(NULL); END",
    "CREATE TRIGGER t2 AFTER DELETE ON c2 BEGIN INSERT INTO d2 VALUES(NULL); END",
    "INSERT INTO p VALUES(1)",
  ];
  const cases: Record<string, Case> = {
    "INSERT SELECT: the number of values before the keys": {
      setup: ["CREATE TABLE p(a)", "CREATE TABLE c(x REFERENCES p(a))"], statement: "INSERT INTO p SELECT 1, 2",
      check: "SELECT * FROM p", native: "table p has 1 columns but 2 values were supplied" },
    "INSERT VALUES: the number of values before the keys": {
      setup: ["CREATE TABLE p(a)", "CREATE TABLE c(x REFERENCES p(a))"], statement: "INSERT INTO p VALUES(1, 2), (3, 4)",
      check: "SELECT * FROM p", native: "table p has 1 columns but 2 values were supplied" },
    "a body write's trigger before the next body write": {
      setup: nested("SELECT nosuch FROM u", "INSERT INTO u VALUES(1); INSERT INTO p VALUES(1)"),
      statement: "INSERT INTO root SELECT 1 WHERE 0", check: "SELECT * FROM root", native: "no such column: nosuch" },
    "a body write's trigger before the next body statement's names": {
      setup: nested("INSERT INTO p VALUES(1)", "INSERT INTO u VALUES(1); SELECT nosuch FROM root"),
      statement: "INSERT INTO root SELECT 1 WHERE 0", check: "SELECT * FROM root", native: mismatch },
    "a body UPDATE's trigger before the next body write": {
      setup: [...nested("SELECT 1", "UPDATE u SET a = 1; INSERT INTO p VALUES(1)"),
        "CREATE TRIGGER tv AFTER UPDATE ON u BEGIN SELECT nosuch FROM u; END"],
      statement: "INSERT INTO root SELECT 1 WHERE 0", check: "SELECT * FROM root", native: "no such column: nosuch" },
    "the newest child's action first": {
      setup: children("c1", "c2"), statement: "DELETE FROM p WHERE 0", check: "SELECT * FROM p",
      native: "no such table: main.m2" },
    "the newest child's action first, children created the other way": {
      setup: children("c2", "c1"), statement: "DELETE FROM p WHERE 0", check: "SELECT * FROM p",
      native: "no such table: main.m1" },
    "the newest key's action first within a child": {
      setup: ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE m1(id INTEGER PRIMARY KEY)",
        "CREATE TABLE m2(id INTEGER PRIMARY KEY)",
        "CREATE TABLE c(y REFERENCES p ON DELETE CASCADE, z REFERENCES p ON DELETE SET NULL, w REFERENCES m1, v REFERENCES m2)",
        "DROP TABLE m1", "DROP TABLE m2"],
      statement: "DELETE FROM p WHERE 0", check: "SELECT * FROM p", native: "no such table: main.m2" },
  };
  for (const [name, c] of Object.entries(cases)) compare(name, c);
});

test("a parent without the key fails the writes SQLite checks it for", () => {
  const schema = (extra: string[] = [], child = "CREATE TABLE c(x REFERENCES p(k), z)") => [
    "CREATE TABLE p(id INTEGER PRIMARY KEY, k)", child, ...extra,
  ];
  const mismatch = 'foreign key mismatch - "c" referencing "p"';
  const P = "SELECT * FROM p";
  const cases: Record<string, Case> = {
    // With foreign keys on, no row can be written to the child.
    "INSERT of a NULL key into the child": { setup: schema(), statement: "INSERT INTO c VALUES(NULL, 0)", native: mismatch },
    "UPDATE of the child's other column": { setup: schema(), statement: "UPDATE c SET z = 1", native: "ok" },
    "UPDATE of the child's key": { setup: schema(), statement: "UPDATE c SET x = NULL", native: mismatch },
    "DELETE from the child": { setup: schema(), statement: "DELETE FROM c", native: mismatch },
    "DELETE from the parent": { setup: schema(["INSERT INTO p VALUES(1, 1)"]), statement: "DELETE FROM p", check: P, native: mismatch },
    "DELETE from the parent, no row": { setup: schema(["INSERT INTO p VALUES(1, 1)"]), statement: "DELETE FROM p WHERE 0", check: P, native: mismatch },
    "UPDATE of the parent's other column": { setup: schema(["INSERT INTO p VALUES(1, 1)"]), statement: "UPDATE p SET id = 2", check: P, native: "ok" },
    "UPDATE of the parent's column": { setup: schema(["INSERT INTO p VALUES(1, 1)"]), statement: "UPDATE p SET k = 2", check: P, native: mismatch },
    "UPDATE of a key another child references": {
      setup: schema(["CREATE TABLE d(x REFERENCES p)", "INSERT INTO p VALUES(1, 1)"]), statement: "UPDATE p SET id = 5", check: P, native: mismatch },
    "INSERT of one row into the parent": { setup: schema(), statement: "INSERT INTO p VALUES(1, 1)", check: P, native: "ok" },
    "INSERT of DEFAULT VALUES": { setup: schema(), statement: "INSERT INTO p DEFAULT VALUES", check: P, native: "ok" },
    "INSERT of two rows": { setup: schema(), statement: "INSERT INTO p VALUES(1, 1), (2, 2)", check: P, native: mismatch },
    "INSERT … SELECT": { setup: schema(), statement: "INSERT INTO p SELECT 1, 1", check: P, native: mismatch },
    "INSERT … RETURNING": { setup: schema(), statement: "INSERT INTO p VALUES(1, 1) RETURNING id", check: P, native: mismatch },
    "INSERT with an INSERT trigger": {
      setup: schema(["CREATE TABLE o(a)", "CREATE TRIGGER tp AFTER INSERT ON p BEGIN INSERT INTO o VALUES(1); END"]),
      statement: "INSERT INTO p VALUES(1, 1)", check: P, native: mismatch },
    "INSERT with only a DELETE trigger": {
      setup: schema(["CREATE TABLE o(a)", "CREATE TRIGGER tp AFTER DELETE ON p BEGIN INSERT INTO o VALUES(1); END"]),
      statement: "INSERT INTO p VALUES(1, 1)", check: P, native: "ok" },
    "INSERT with a deferred key": { setup: schema([], "CREATE TABLE c(x REFERENCES p(k) DEFERRABLE INITIALLY DEFERRED, z)"),
      statement: "INSERT INTO p VALUES(1, 1)", check: P, native: mismatch },
    "INSERT with defer_foreign_keys": { setup: schema(["PRAGMA defer_foreign_keys = ON"]),
      statement: "INSERT INTO p VALUES(1, 1)", check: P, native: mismatch },
    "INSERT OR REPLACE": { setup: schema(), statement: "INSERT OR REPLACE INTO p VALUES(1, 1)", check: P, native: mismatch },
    "INSERT OR IGNORE": { setup: schema(), statement: "INSERT OR IGNORE INTO p VALUES(1, 1)", check: P, native: "ok" },
    "upsert DO NOTHING": { setup: schema(), statement: "INSERT INTO p VALUES(1, 1) ON CONFLICT DO NOTHING", check: P, native: "ok" },
    "upsert updating the column": { setup: schema(["INSERT INTO p VALUES(1, 1)"]),
      statement: "INSERT INTO p VALUES(1, 1) ON CONFLICT(id) DO UPDATE SET k = 3", check: P, native: mismatch },
    "upsert updating another column": { setup: schema(["INSERT INTO p VALUES(1, 1)"]),
      statement: "INSERT INTO p VALUES(1, 1) ON CONFLICT(id) DO UPDATE SET id = 3", check: P, native: "ok" },
    "INSERT in a trigger, no row": {
      setup: schema(["CREATE TABLE o(a)", "CREATE TRIGGER t1 AFTER INSERT ON o BEGIN INSERT INTO p VALUES(new.a, new.a); END"]),
      statement: "INSERT INTO o SELECT 1 WHERE 0", check: P, native: mismatch },
    "a key to a missing column": { setup: schema(["INSERT INTO p VALUES(1, 1)"], "CREATE TABLE c(x REFERENCES p(nosuch), z)"),
      statement: "DELETE FROM p", check: P, native: mismatch },
    "a key to a parent without a primary key": {
      setup: ["CREATE TABLE p(id, k)", "CREATE TABLE c(x REFERENCES p, z)", "INSERT INTO p VALUES(1, 1)"],
      statement: "DELETE FROM p", check: P, native: mismatch },
    "UPDATE of a parent without a primary key": {
      setup: ["CREATE TABLE p(id, k)", "CREATE TABLE c(x REFERENCES p ON UPDATE CASCADE, z)", "INSERT INTO p VALUES(1, 1)"],
      statement: "UPDATE p SET k = 2", check: P, native: "ok" },
    "a view as the parent, other column": {
      setup: ["CREATE VIEW p AS SELECT 1 AS id", "CREATE TABLE c(x REFERENCES p, z)"], statement: "UPDATE c SET z = 1", native: "ok" },
    "a view as the parent, its key": {
      setup: ["CREATE VIEW p AS SELECT 1 AS id", "CREATE TABLE c(x REFERENCES p, z)"], statement: "UPDATE c SET x = 1", native: mismatch },
    "quoted names": {
      setup: ['CREATE TABLE "a""b"(id INTEGER PRIMARY KEY, k)', 'CREATE TABLE "c""d"(x REFERENCES "a""b"(k), z)'],
      statement: 'INSERT INTO "c""d" VALUES(NULL, 1)', check: "SELECT 1", native: 'foreign key mismatch - "c""d" referencing "a""b"' },
    "a missing parent before a mismatch": {
      setup: ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE q(id, k)", "CREATE TABLE c(y REFERENCES q(k), x REFERENCES p)", "DROP TABLE p"],
      statement: "INSERT INTO c VALUES(NULL, NULL)", native: missing },
    "a mismatch before a missing parent": {
      setup: ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE q(id, k)", "CREATE TABLE c(x REFERENCES p, y REFERENCES q(k))", "DROP TABLE p"],
      statement: "INSERT INTO c VALUES(NULL, NULL)", native: 'foreign key mismatch - "c" referencing "q"' },
    "PRAGMA foreign_key_check": { setup: schema(), statement: "PRAGMA foreign_key_check(c)", native: mismatch },
  };
  for (const [name, c] of Object.entries(cases)) compare(name, c);
});

test("a prepared program is prepared again after the schema or the settings change", () => {
  const sequences: Record<string, string[]> = {
    "DROP TABLE of the parent": [
      "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE q(id INTEGER PRIMARY KEY)",
      "CREATE TABLE r(x REFERENCES p, y REFERENCES q ON DELETE CASCADE)", "DELETE FROM q WHERE 0",
      "DROP TABLE p", "DELETE FROM q WHERE 0", "CREATE TABLE p(id INTEGER PRIMARY KEY)", "DELETE FROM q WHERE 0",
    ],
    "ROLLBACK": [
      "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p, z)", "CREATE TABLE t(a)",
      "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO c VALUES(NULL, 1); END", "INSERT INTO t SELECT 1 WHERE 0",
      "BEGIN", "DROP TABLE p", "INSERT INTO t SELECT 1 WHERE 0", "ROLLBACK", "INSERT INTO t SELECT 1 WHERE 0",
      "BEGIN", "SAVEPOINT s", "DROP TABLE p", "INSERT INTO t SELECT 1 WHERE 0", "ROLLBACK TO s", "INSERT INTO t SELECT 1 WHERE 0", "COMMIT",
    ],
    "ROLLBACK of the schema the program was prepared for": [
      "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p, z)", "CREATE TABLE t(a)",
      "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO c VALUES(NULL, 1); END", "DROP TABLE p",
      "INSERT INTO t SELECT 1 WHERE 0", "BEGIN", "CREATE TABLE p(id INTEGER PRIMARY KEY)", "INSERT INTO t SELECT 1 WHERE 0",
      "ROLLBACK", "INSERT INTO t SELECT 1 WHERE 0", "BEGIN", "SAVEPOINT s", "CREATE TABLE p(id INTEGER PRIMARY KEY)",
      "INSERT INTO t SELECT 1 WHERE 0", "ROLLBACK TO s", "INSERT INTO t SELECT 1 WHERE 0", "ROLLBACK",
    ],
    "a trigger created later": [
      "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p, z)", "INSERT INTO c VALUES(NULL, 0)",
      "DROP TABLE p", "CREATE TABLE t(a, b)", "UPDATE t SET a = 1", "CREATE TRIGGER tr AFTER UPDATE OF a ON t BEGIN DELETE FROM c; END",
      "UPDATE t SET b = 1", "UPDATE t SET a = 1", "DROP TRIGGER tr", "UPDATE t SET a = 1",
    ],
    "ALTER TABLE": [
      "CREATE TABLE p(id INTEGER PRIMARY KEY, k)", "CREATE TABLE c(x REFERENCES p(k))", "INSERT INTO p VALUES(1, 1)",
      "UPDATE p SET id = 2", "ALTER TABLE p RENAME COLUMN id TO k2", "UPDATE p SET k = 2", "ALTER TABLE p RENAME TO p0", "UPDATE p0 SET k = 3",
    ],
    "ALTER TABLE … ADD COLUMN of a key": [
      "CREATE TABLE p(id INTEGER PRIMARY KEY, k)", "CREATE TABLE c(z)", "INSERT INTO p VALUES(1, 1)",
      "UPDATE p SET k = 2", "ALTER TABLE c ADD COLUMN y REFERENCES p(k)", "UPDATE p SET k = 3",
    ],
    "foreign_keys and defer_foreign_keys": [
      "CREATE TABLE p(id INTEGER PRIMARY KEY, k)", "CREATE TABLE c(x REFERENCES p(k))",
      "PRAGMA foreign_keys = OFF", "INSERT INTO p VALUES(1, 1)", "PRAGMA foreign_keys = ON", "INSERT INTO p VALUES(2, 2)",
      "PRAGMA defer_foreign_keys = ON", "INSERT INTO p VALUES(3, 3)", "PRAGMA defer_foreign_keys = OFF", "INSERT INTO p VALUES(4, 4)",
    ],
    "recursive_triggers and the rows REPLACE deletes": [
      "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p, z)", "INSERT INTO c VALUES(NULL, 0)", "DROP TABLE p",
      "CREATE TABLE t(id INTEGER PRIMARY KEY)", "CREATE TRIGGER tr AFTER DELETE ON t BEGIN DELETE FROM c; END",
      "REPLACE INTO t SELECT 1 WHERE 0", "PRAGMA recursive_triggers = ON", "REPLACE INTO t SELECT 1 WHERE 0",
      "PRAGMA recursive_triggers = OFF", "REPLACE INTO t SELECT 1 WHERE 0",
    ],
  };
  for (const [name, steps] of Object.entries(sequences)) {
    const native = new DatabaseSync(":memory:", { enableForeignKeyConstraints: true });
    const expected = steps.map((step) => message(() => native.exec(step)));
    native.close();
    assert.ok(expected.some((m) => m !== "ok"), `${name}: SQLite fails a step`);
    for (const [engineName, engine] of [["js", js], ["wasm", wasm]] as const) {
      const db = engine.database_open();
      const got = steps.map((step) => message(() => outcome(engine.database_exec(db, step, "[]", false))));
      assert.deepEqual(got, expected, `${name} (${engineName})`);
    }
  }
});
