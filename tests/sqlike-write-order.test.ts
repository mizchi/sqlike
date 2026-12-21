// The order SQLite writes the rows of an UPDATE or DELETE in. With triggers,
// RETURNING or foreign keys it collects the targets first and writes them in a
// full scan's order (rowid, or the PRIMARY KEY index of a WITHOUT ROWID table
// with its collations and DESC), whichever index answered WHERE; RETURNING,
// triggers, foreign key actions and each row's UNIQUE / NOT NULL checks follow
// that order. Storage keeps rows in insertion order and moves a replaced row
// to the end, which SQLike used to write in. A foreign key action on a parent
// row runs the keys with the last one parsed first and visits the child rows
// in scan order too. Compared with native SQLite on plain SQL (JS / Wasm),
// portable AOT (JS / Wasm) and binary defined (JS / Wasm).
//
// Where nothing sees the order, SQLike writes in storage order, which is
// faster, but still reports the failure of the first row in scan order. A
// UNIQUE key that may change keeps the scan order, also through a generated
// column, an expression or a partial index, and so does RAISE in a trigger
// body's SET: RAISE(IGNORE) keeps the rows written before it.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";

const wasm = (
  await WebAssembly.instantiate(
    readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"),
    {},
    { builtins: ["js-string"], importedStringConstants: "_" },
  )
).instance.exports as unknown as typeof js;
const runtimes = [
  ["JS", js],
  ["Wasm", wasm],
] as const;

// Queries, schema and seed rows, as `compareSixQueries` takes them.
type Group = [string[], string[], string[]];

const log = "CREATE TABLE log(n INTEGER PRIMARY KEY AUTOINCREMENT, what)";
const logged = (name: string, table: string, event: string, value: string) =>
  `CREATE TRIGGER ${name} AFTER ${event} ON ${table} BEGIN INSERT INTO log(what) VALUES(${value}); END`;

const targets: Group = [
  [
    // An index answers WHERE, but the targets are written in rowid order.
    "UPDATE t SET v = 1 WHERE g > 0 RETURNING id",
    "UPDATE t SET v = 2 WHERE g > 0 AND v >= 0 RETURNING id",
    "UPDATE t SET v = 3 WHERE id IN (3, 1, 2) RETURNING id",
    "UPDATE t SET v = 4 WHERE id > 1 RETURNING id",
    "UPDATE t SET v = 5 WHERE g IN (30, 10) RETURNING id",
    "UPDATE t SET v = 6 WHERE g = 20 OR k = 10 RETURNING id",
    "UPDATE t SET v = 7 WHERE id IN (SELECT x FROM s) RETURNING id",
    "SELECT what FROM log ORDER BY n",
    // The row INSERT OR REPLACE moved to the end of storage keeps its rowid.
    "INSERT OR REPLACE INTO t VALUES(1, 30, 10, 8)",
    "UPDATE t SET v = 9 RETURNING id, v",
    // A row whose rowid changes is written in its old rowid's order.
    "UPDATE t SET id = id + 10 RETURNING id",
    "UPDATE t SET id = 100 - id RETURNING id",
    "SELECT what FROM log ORDER BY n",
    // A WITHOUT ROWID table in its key's order, NOCASE and DESC included.
    "UPDATE w SET g = g + 1 RETURNING a, b",
    "UPDATE w SET g = g + 1 WHERE g > 1 RETURNING a, b",
    "UPDATE u SET id = id || '1' RETURNING id",
    "UPDATE u SET v = 1 RETURNING id",
    // UPDATE FROM already wrote in this order.
    "UPDATE r SET v = s.x FROM s WHERE s.x = r.id RETURNING id, v",
    // A trigger body's UPDATE and DELETE, and rows a trigger deleted.
    "INSERT INTO q VALUES(9, 0)",
    "SELECT what FROM log ORDER BY n",
    "DELETE FROM w WHERE g >= 0 RETURNING a, b",
    "DELETE FROM u WHERE EXISTS (SELECT 1 FROM s WHERE s.x > 0) RETURNING id",
    "DELETE FROM t WHERE id <> 87 RETURNING id",
    "DELETE FROM log",
    "DELETE FROM r RETURNING id",
    "SELECT what FROM log ORDER BY n",
  ],
  [
    log,
    "CREATE TABLE t(id INTEGER PRIMARY KEY, g, k UNIQUE, v)",
    "CREATE INDEX tg ON t(g)",
    logged("tu", "t", "UPDATE", "'u' || new.id"),
    logged("td", "t", "DELETE", "'d' || old.id"),
    "CREATE TABLE w(a TEXT COLLATE NOCASE, b INTEGER, g, PRIMARY KEY(a, b DESC)) WITHOUT ROWID",
    "CREATE INDEX wg ON w(g)",
    "CREATE TABLE u(id TEXT PRIMARY KEY, v) WITHOUT ROWID",
    "CREATE TABLE s(x)",
    "CREATE TABLE r(id INTEGER PRIMARY KEY, v)",
    // A delete trigger that deletes the next row: SQLite skips it.
    "CREATE TRIGGER rd AFTER DELETE ON r BEGIN INSERT INTO log(what) VALUES('r' || old.id); DELETE FROM r WHERE id = old.id + 1; END",
    "CREATE TABLE q(id INTEGER PRIMARY KEY, v)",
    "CREATE TRIGGER qi AFTER INSERT ON q BEGIN UPDATE r SET v = v + 1; DELETE FROM s WHERE x > 3; END",
    logged("ru", "r", "UPDATE", "'r' || new.id"),
    logged("sd", "s", "DELETE", "'s' || old.x"),
  ],
  [
    "INSERT INTO t VALUES(3, 10, 30, 0), (1, 30, 10, 0), (2, 20, 20, 0), (4, 20, 40, 0)",
    "INSERT INTO w VALUES('b', 1, 3), ('A', 2, 1), ('a', 1, 2), ('C', 5, 0), ('B', 7, 4)",
    "INSERT INTO u VALUES('m', 0), ('c', 0), ('x', 0), ('a', 0)",
    "INSERT INTO s VALUES(3), (1), (4), (6), (5)",
    "INSERT INTO r VALUES(5, 0), (2, 0), (4, 0), (1, 0), (3, 0), (7, 0)",
  ],
];

test("UPDATE and DELETE write their targets in scan order, which RETURNING and triggers follow", async () => {
  await compareSixQueries(...targets);
});

const actions: Group = [
  [
    "DELETE FROM p WHERE id < 3 RETURNING id",
    "SELECT what FROM log ORDER BY n",
    "SELECT * FROM a ORDER BY id",
    "UPDATE p SET id = id + 10 RETURNING id",
    "SELECT what FROM log ORDER BY n",
    "DELETE FROM n WHERE id = 1",
    "SELECT what FROM log ORDER BY n",
  ],
  [
    log,
    "CREATE TABLE p(id INTEGER PRIMARY KEY)",
    // Two keys of one table: the last declared runs first.
    "CREATE TABLE a(id INTEGER PRIMARY KEY, x REFERENCES p ON DELETE CASCADE ON UPDATE CASCADE, y REFERENCES p ON DELETE SET NULL ON UPDATE SET NULL)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY, pid REFERENCES p ON DELETE CASCADE ON UPDATE CASCADE)",
    // An index on the key does not change the child order.
    "CREATE TABLE ci(id INTEGER PRIMARY KEY, pid REFERENCES p ON DELETE CASCADE ON UPDATE CASCADE)",
    "CREATE INDEX cip ON ci(pid)",
    "CREATE TABLE w(k TEXT, b INTEGER, pid REFERENCES p ON DELETE CASCADE ON UPDATE CASCADE, PRIMARY KEY(k DESC, b)) WITHOUT ROWID",
    logged("ad", "a", "DELETE", "'a' || old.id"),
    logged("au", "a", "UPDATE", "'a' || old.id || ':' || coalesce(new.x, '-') || coalesce(new.y, '-')"),
    logged("cd", "c", "DELETE", "'c' || old.id"),
    logged("cu", "c", "UPDATE", "'cu' || old.id"),
    logged("cid", "ci", "DELETE", "'ci' || old.id"),
    logged("ciu", "ci", "UPDATE", "'ciu' || old.id"),
    logged("wd", "w", "DELETE", "'w' || old.k || old.b"),
    logged("wu", "w", "UPDATE", "'wu' || old.k || old.b"),
    logged("pd", "p", "DELETE", "'p' || old.id"),
    logged("pu", "p", "UPDATE", "'pu' || old.id"),
    // A tree that deletes itself.
    "CREATE TABLE n(id INTEGER PRIMARY KEY, up REFERENCES n ON DELETE CASCADE)",
    logged("nd", "n", "DELETE", "'n' || old.id"),
  ],
  [
    "INSERT INTO p VALUES(2), (1), (4), (3)",
    "INSERT INTO a VALUES(3, 1, 2), (1, 2, 1), (2, 1, 1), (4, 3, 4)",
    "INSERT INTO c VALUES(5, 1), (3, 2), (4, 1), (1, 2), (6, 3)",
    "INSERT INTO ci VALUES(9, 1), (7, 2), (8, 1), (6, 2), (5, 4)",
    "INSERT INTO w VALUES('a', 2, 1), ('c', 1, 1), ('b', 1, 2), ('a', 1, 1), ('d', 0, 3)",
    "INSERT INTO n VALUES(1, NULL), (5, 1), (3, 1), (4, 3), (2, 5), (6, 3)",
  ],
];

test("foreign key actions run the newest key first and visit the child rows in scan order", async () => {
  await compareSixQueries(...actions);
});

// Statements whose success depends on the order, and schemas that SQLite
// reloads, compared statement by statement with their errors.
const cases: [string, string[]][] = [
  [
    "per-row UNIQUE checks follow rowid order",
    [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, k INTEGER UNIQUE)",
      "INSERT INTO t VALUES(2, 1), (1, 2)",
      "UPDATE t SET k = k + 1",
      "SELECT * FROM t ORDER BY id",
      "INSERT INTO t VALUES(3, 0)",
      "INSERT OR REPLACE INTO t VALUES(1, 4)",
      "UPDATE t SET k = k - 1",
      "SELECT * FROM t ORDER BY id",
      "UPDATE t SET id = id + 1",
      "SELECT changes()",
      "SELECT * FROM t ORDER BY id",
    ],
  ],
  [
    "the first row that fails names the constraint",
    [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a NOT NULL, b NOT NULL)",
      "INSERT INTO t VALUES(2, 0, 0), (1, 0, 0)",
      "UPDATE t SET a = CASE id WHEN 1 THEN NULL ELSE a END, b = CASE id WHEN 2 THEN NULL ELSE b END",
      "CREATE TABLE w(k TEXT PRIMARY KEY, x UNIQUE, y NOT NULL) WITHOUT ROWID",
      "INSERT INTO w VALUES('b', 2, 0), ('a', 1, 0), ('c', 3, 0)",
      "UPDATE w SET x = CASE k WHEN 'c' THEN 2 ELSE x END, y = CASE k WHEN 'b' THEN NULL ELSE y END",
      "SELECT * FROM w",
    ],
  ],
  [
    "the first row that fails when nothing else sees the order",
    [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a NOT NULL, b NOT NULL, c)",
      "INSERT INTO t VALUES(3, 0, 0, 0), (1, 0, 0, 0), (2, 0, 0, 0)",
      "UPDATE t SET a = CASE id WHEN 2 THEN NULL ELSE a END, b = CASE id WHEN 3 THEN NULL ELSE b END",
      "UPDATE t SET a = CASE id WHEN 3 THEN NULL ELSE a END, b = CASE id WHEN 2 THEN NULL ELSE b END",
      "UPDATE t SET c = CASE id WHEN 3 THEN json('x') WHEN 2 THEN abs(-9223372036854775807 - 1) ELSE c END",
      "UPDATE t SET c = CASE id WHEN 1 THEN json('x') WHEN 3 THEN abs(-9223372036854775807 - 1) ELSE c END",
      "UPDATE t SET c = id",
      "SELECT * FROM t",
      "CREATE TABLE w(k TEXT COLLATE NOCASE, n INTEGER, a NOT NULL, b NOT NULL, PRIMARY KEY(k, n DESC)) WITHOUT ROWID",
      "INSERT INTO w VALUES('b', 1, 0, 0), ('A', 1, 0, 0), ('a', 2, 0, 0), ('B', 2, 0, 0)",
      "UPDATE w SET a = CASE k || n WHEN 'A1' THEN NULL ELSE a END, b = CASE k || n WHEN 'a2' THEN NULL ELSE b END",
      "UPDATE w SET a = CASE k || n WHEN 'b1' THEN NULL ELSE a END, b = CASE k || n WHEN 'B2' THEN NULL ELSE b END",
      "UPDATE w SET a = a + 1",
      "SELECT * FROM w",
      "DELETE FROM t WHERE id > 1",
      "DELETE FROM w WHERE n = 1",
      "SELECT * FROM t",
      "SELECT * FROM w",
    ],
  ],
  [
    "a key changed through a generated column, an expression or a partial index",
    [
      "CREATE TABLE g(id INTEGER PRIMARY KEY, a, b AS (a + 1) UNIQUE)",
      "INSERT INTO g(id, a) VALUES(2, 2), (1, 1)",
      "UPDATE g SET a = a + 1",
      "CREATE TABLE e(id INTEGER PRIMARY KEY, a)",
      "CREATE UNIQUE INDEX ea ON e(a + 0)",
      "INSERT INTO e VALUES(2, 2), (1, 1)",
      "UPDATE e SET a = a + 1",
      "CREATE TABLE p(id INTEGER PRIMARY KEY, a, f)",
      "CREATE UNIQUE INDEX pa ON p(a) WHERE f",
      "INSERT INTO p VALUES(2, 1, 0), (1, 1, 1)",
      "UPDATE p SET f = 1 - f",
      "SELECT * FROM p",
      "CREATE TABLE s(id INTEGER PRIMARY KEY, a UNIQUE, v)",
      "INSERT INTO s VALUES(2, 2, 0), (1, 1, 0)",
      "UPDATE s SET a = a + 1",
      "UPDATE s SET id = id + 1",
      "UPDATE s SET v = (SELECT count(*) FROM s AS o WHERE o.v > s.v) + v + 1",
      "SELECT * FROM s",
    ],
  ],
  [
    "foreign key order after ADD COLUMN, DROP and RENAME reload the schema",
    [
      log,
      "CREATE TABLE p(id INTEGER PRIMARY KEY)",
      "CREATE TABLE a(id INTEGER PRIMARY KEY, x REFERENCES p ON DELETE SET NULL)",
      "CREATE TABLE b(id INTEGER PRIMARY KEY, x REFERENCES p ON DELETE CASCADE)",
      "CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p ON DELETE CASCADE)",
      "ALTER TABLE a ADD COLUMN z REFERENCES p ON DELETE SET NULL",
      "DROP TABLE b",
      "CREATE TABLE b(id INTEGER PRIMARY KEY, x REFERENCES p ON DELETE CASCADE)",
      logged("au", "a", "UPDATE", "'a' || old.id || ':' || coalesce(new.x, '-') || coalesce(new.z, '-')"),
      logged("bd", "b", "DELETE", "'b' || old.id"),
      logged("cd", "c", "DELETE", "'c' || old.id"),
      "INSERT INTO p VALUES(1), (2)",
      "INSERT INTO a VALUES(2, 1, 1), (1, 1, 2)",
      "INSERT INTO b VALUES(2, 1), (1, 1)",
      "INSERT INTO c VALUES(1, 1)",
      "DELETE FROM p WHERE id = 1",
      "SELECT what FROM log ORDER BY n",
      "ALTER TABLE p RENAME TO q",
      "DELETE FROM log",
      "INSERT INTO b VALUES(3, 2)",
      "INSERT INTO c VALUES(2, 2)",
      "UPDATE a SET x = 2, z = 2",
      "DELETE FROM log",
      "DELETE FROM q",
      "SELECT what FROM log ORDER BY n",
    ],
  ],
  [
    "a trigger that changes or deletes a later target",
    [
      log,
      "CREATE TABLE t(id INTEGER PRIMARY KEY, v)",
      "CREATE TRIGGER tu AFTER UPDATE ON t BEGIN INSERT INTO log(what) VALUES(new.id || '=' || new.v); DELETE FROM t WHERE id = new.id + 1; UPDATE t SET v = v + 10 WHERE id = new.id + 2; END",
      "INSERT INTO t VALUES(4, 0), (2, 0), (3, 0), (1, 0), (5, 0)",
      "UPDATE t SET v = v + 1 RETURNING id, v",
      "SELECT what FROM log ORDER BY n",
      "SELECT * FROM t",
    ],
  ],
  [
    "RAISE(IGNORE) in a trigger body's SET stops at the first row in scan order",
    [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, v)",
      "INSERT INTO t VALUES(3, 0), (2, 0), (1, 0)",
      "CREATE TABLE o(x, y)",
      "CREATE TRIGGER oi AFTER INSERT ON o BEGIN UPDATE t SET v = CASE id WHEN new.x THEN RAISE(IGNORE) WHEN new.y THEN RAISE(ABORT, 'stop') ELSE v + 1 END; END",
      "INSERT INTO o VALUES(1, 2)",
      "SELECT * FROM t",
      "INSERT INTO o VALUES(2, 0)",
      "SELECT * FROM t",
      "SELECT * FROM o",
    ],
  ],
];

const outcome = (run: () => unknown) => {
  try {
    return { rows: run() };
  } catch (e) {
    // The official SQLite WASM puts the result code in front of the message.
    return { error: (e as Error).message.replace(/^SQLITE_\w+: sqlite3 result code \d+: /, "") };
  }
};

for (const [name, statements] of cases) {
  test(`${name}, as in SQLite`, () => {
    const native = new NodeDatabase(":memory:");
    const expected = statements.map((sql) => outcome(() => nativeValues(native, sql)));
    native.close();
    for (const [label, runtime] of runtimes) {
      const db = new MoonDatabase(undefined, undefined, runtime);
      statements.forEach((sql, i) => {
        assert.deepEqual(outcome(() => db.values(sql)), expected[i], `${label}: ${sql}`);
      });
    }
  });
}

test("SQLite 3.53.4 and 3.54.1 agree on every statement", async () => {
  const sqlite = await sqlite3InitModule();
  const groups = [
    ...[targets, actions].map(([queries, schema, seed]) => [...schema, ...seed, ...queries]),
    ...cases.map(([, statements]) => statements),
  ];
  for (const statements of groups) {
    const native = new NodeDatabase(":memory:"),
      official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
    try {
      official.raw.exec("PRAGMA foreign_keys = ON");
      for (const sql of statements)
        assert.deepEqual(
          outcome(() => official.values(sql)),
          outcome(() => nativeValues(native, sql)),
          sql,
        );
    } finally {
      native.close();
      official.raw.close();
    }
  }
});
