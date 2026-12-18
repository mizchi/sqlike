import { test } from "node:test";
import assert from "node:assert/strict";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { sixPaths } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";
import type { Value } from "../src/contract.ts";

// When SQLite 3.53/3.54 inserts an INSERT SELECT's rows one by one. Without
// INSERT triggers or RETURNING, and when the SELECT does not read the target,
// each row is written before the next one is computed: the SELECT's
// last_insert_rowid() sees the rows before it, and a later row's failure keeps
// the earlier rows' last_insert_rowid(). changes() keeps the value from before
// the statement. SQLike streams a one-arm SELECT without grouping,
// aggregates, windows or ORDER BY row by row and a UNION ALL chain arm by
// arm, and rejects shapes that read last_insert_rowid() at a time it does not
// follow, and a REPLACE or DO UPDATE whose triggers or foreign key actions may
// change a table the SELECT reads. Results, changes(), last_insert_rowid() and
// every table are compared on plain SQL (JS / Wasm), portable AOT (JS / Wasm)
// and binary defined (JS / Wasm).
type Case = {
  name: string;
  schema: string[];
  seed: string[];
  tables: string[];
  sql: string;
  foreignKeys?: boolean;
};

const base = [
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b)",
    "CREATE TABLE u(x)",
    "CREATE TABLE w(k INTEGER PRIMARY KEY)",
    "CREATE TABLE w2(k INTEGER PRIMARY KEY)",
    "CREATE TABLE v(id INTEGER PRIMARY KEY, p, q)",
  ],
  baseSeed = [
    "INSERT INTO u VALUES(1),(2),(3)",
    "INSERT INTO w VALUES(1),(3),(5)",
    "INSERT INTO w2 VALUES(2),(4)",
    "INSERT INTO v VALUES(7,0,0)",
    "INSERT INTO t VALUES(7,0)",
  ],
  baseTables = ["t", "v"],
  // An INSERT trigger makes SQLite compute the SELECT first.
  triggered = [
    ...base,
    "CREATE TABLE log(m)",
    "CREATE TRIGGER ti AFTER INSERT ON t BEGIN INSERT INTO log VALUES(new.b); END",
  ],
  viewed = [...base, "CREATE VIEW vl AS SELECT last_insert_rowid() AS l FROM u"],
  keyed = [
    "CREATE TABLE p(id INTEGER PRIMARY KEY, v)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY, pid REFERENCES p(id) ON DELETE CASCADE ON UPDATE CASCADE, v)",
    "CREATE TABLE s(x)",
    "CREATE TABLE log(m)",
    "CREATE TRIGGER tc AFTER DELETE ON c BEGIN INSERT INTO log VALUES(old.id); END",
    "CREATE TABLE p2(id INTEGER PRIMARY KEY, v)",
    "CREATE TRIGGER tu AFTER UPDATE OF id ON p2 BEGIN INSERT INTO log VALUES(new.id); END",
  ],
  keyedSeed = [
    "INSERT INTO p VALUES(1,10),(2,20),(3,30)",
    "INSERT INTO c VALUES(1,1,100),(2,2,200),(3,3,300)",
    "INSERT INTO s VALUES(1),(2)",
    "INSERT INTO p2 VALUES(1,0),(2,0)",
  ],
  keyedTables = ["p", "c", "log", "p2"];

const plain = (name: string, sqls: string[], schema = base): Case[] =>
  sqls.map((sql, i) => ({
    name: `${name} ${i + 1}`,
    schema,
    seed: baseSeed,
    tables: schema === triggered ? [...baseTables, "log"] : baseTables,
    sql,
  }));
const keyedCases = (name: string, sqls: string[]): Case[] =>
  sqls.map((sql, i) => ({
    name: `${name} ${i + 1}`,
    schema: keyed,
    seed: keyedSeed,
    tables: keyedTables,
    sql,
    foreignKeys: true,
  }));

const lir = "last_insert_rowid()";
const cases: Case[] = [
  // One arm without grouping, aggregates, windows or ORDER BY: each row is
  // computed after the rows before it are written. OFFSET skips rows before
  // they are computed; DISTINCT compares the values computed so far.
  ...plain("streamed", [
    `INSERT INTO t(b) SELECT ${lir} FROM u`,
    `INSERT INTO t(b) SELECT x FROM u WHERE ${lir} < 9`,
    `INSERT INTO t(b) SELECT DISTINCT ${lir} FROM u`,
    `INSERT INTO t(b) SELECT ${lir} FROM u LIMIT 2`,
    `INSERT INTO t(b) SELECT ${lir} FROM u LIMIT 2 OFFSET 1`,
    `INSERT INTO t(b) SELECT DISTINCT ${lir} FROM u LIMIT 2 OFFSET 1`,
    `INSERT INTO t(b) SELECT DISTINCT ${lir}/100 FROM u LIMIT 5`,
    `INSERT INTO t(b) SELECT ${lir} FROM u AS p, u AS q WHERE p.x<=q.x`,
    `INSERT INTO t(b) SELECT ${lir}+w.k FROM u JOIN w ON w.k=u.x`,
    `INSERT INTO t(b) SELECT (SELECT ${lir}) FROM u`,
    `INSERT INTO t(b) SELECT (SELECT ${lir}+u.x) FROM u`,
    `INSERT INTO t(b) SELECT changes()*10+${lir} FROM u`,
    `INSERT INTO t(b) SELECT x FROM u WHERE changes() < 2`,
    `INSERT INTO t(b) SELECT x FROM u LIMIT ${lir}-5`,
    `INSERT INTO t(b) WITH c AS (SELECT x FROM u) SELECT ${lir}+c.x FROM c`,
  ]),
  // A UNION ALL chain runs arm by arm under one LIMIT and OFFSET; an
  // aggregate arm is computed after the arms before it are written.
  ...plain("chain", [
    `INSERT INTO t(b) SELECT ${lir} FROM u UNION ALL SELECT ${lir}`,
    `INSERT INTO t(b) SELECT ${lir} FROM u UNION ALL SELECT count(*)+${lir} FROM u`,
    `INSERT INTO t(b) SELECT ${lir} FROM u UNION ALL SELECT ${lir} FROM u LIMIT 4`,
    `INSERT INTO t(b) SELECT ${lir} FROM u UNION ALL SELECT ${lir} FROM u LIMIT 2 OFFSET 2`,
    `INSERT INTO t(b) SELECT DISTINCT 5 FROM u UNION ALL SELECT DISTINCT ${lir} FROM u LIMIT 3 OFFSET 1`,
    `INSERT INTO t(b) SELECT x FROM u UNION ALL SELECT max(x) FROM u GROUP BY x UNION ALL SELECT ${lir}`,
    `INSERT INTO t(b) SELECT x FROM u UNION ALL SELECT 9 LIMIT ${lir}-2`,
    `INSERT INTO t(b) SELECT (SELECT ${lir}) FROM u UNION ALL SELECT (SELECT ${lir}) FROM u`,
    `INSERT INTO t(b) WITH c AS (SELECT x FROM u) SELECT ${lir}+c.x FROM c UNION ALL SELECT x FROM c`,
    "INSERT INTO t(b) SELECT changes() FROM u UNION ALL SELECT changes()",
  ]),
  // SQLite computes these in full before the first write.
  ...plain("computed first", [
    `INSERT INTO t(b) SELECT count(*)+${lir} FROM u`,
    `INSERT INTO t(b) SELECT ${lir} FROM u RETURNING b`,
    `INSERT INTO t(b) SELECT ${lir}+(SELECT count(*) FROM t) FROM u`,
  ]),
  ...plain(
    "trigger",
    [
      `INSERT INTO t(b) SELECT ${lir} FROM u`,
      `INSERT INTO t(b) SELECT ${lir} FROM u ORDER BY x DESC`,
      `INSERT INTO t(b) SELECT k FROM w WHERE ${lir} < 9 UNION SELECT k FROM w2`,
    ],
    triggered,
  ),
  // Shapes that read neither last_insert_rowid() nor a changed table keep
  // their results.
  ...plain("other", [
    "INSERT INTO t(b) SELECT k FROM w UNION SELECT k FROM w2",
    "INSERT INTO t(b) SELECT k FROM w EXCEPT SELECT k FROM w2 ORDER BY 1 DESC",
    "INSERT INTO v(p,q) SELECT k, k*2 FROM w ORDER BY k DESC",
    "INSERT INTO v(p,q) SELECT x, count(*) FROM u GROUP BY x",
    "INSERT INTO v(p,q) SELECT k, row_number() OVER (ORDER BY k) FROM w",
    "INSERT INTO v(p,q) SELECT k, 1 FROM w UNION ALL SELECT k, 2 FROM w2 ORDER BY 1",
    "INSERT INTO t(b) SELECT x FROM u WHERE 0",
    `INSERT INTO t(b) VALUES (${lir}), (${lir}), (changes())`,
    `INSERT INTO t(b) VALUES ((SELECT ${lir})), ((SELECT ${lir}))`,
  ]),
  // A CTE named like the view that reads last_insert_rowid() hides it.
  ...plain(
    "cte",
    [
      "INSERT INTO t(b) WITH vl AS (SELECT 1 AS l) SELECT l FROM vl",
      "INSERT INTO t(b) SELECT l FROM (WITH vl AS (SELECT x AS l FROM u) SELECT l FROM vl)",
      `INSERT INTO t(b) WITH vl AS (SELECT 2 AS l) SELECT l + ${lir} FROM vl`,
    ],
    viewed,
  ),
  // REPLACE and DO UPDATE whose triggers and foreign key actions change no
  // table the SELECT reads, or a SELECT SQLite computes first.
  ...keyedCases("keys", [
    "INSERT OR REPLACE INTO p SELECT x+1, x FROM s",
    "INSERT OR REPLACE INTO p SELECT max(pid), sum(v) FROM c",
    "INSERT OR IGNORE INTO p SELECT pid+1, v FROM c",
    "INSERT INTO p(v) SELECT v FROM c",
    "INSERT INTO p SELECT pid+1, v FROM c WHERE true ON CONFLICT(id) DO UPDATE SET v=excluded.v",
    "INSERT INTO p SELECT x+1, x FROM s WHERE true ON CONFLICT(id) DO UPDATE SET id=excluded.id+10",
    "INSERT INTO p2 SELECT x, (SELECT count(*) FROM log WHERE m > s.x) FROM s WHERE true ON CONFLICT(id) DO UPDATE SET v=excluded.v",
    "INSERT INTO p2 SELECT x, (SELECT count(*) FROM log WHERE m > s.x) FROM s WHERE true ON CONFLICT(id) DO NOTHING",
  ]),
];

// A later row's failure in SQLite comes after the earlier rows' writes: a
// constraint failure on an earlier row is reported first, and the earlier
// rows' last_insert_rowid() is kept.
const overflow = "abs(-9223372036854775808)";
const failures: Case[] = plain("failure", [
  `INSERT INTO t(a,b) SELECT CASE x WHEN 1 THEN 7 ELSE x+100 END, CASE WHEN x=2 THEN ${overflow} END FROM u`,
  `INSERT INTO t(a,b) SELECT CASE x WHEN 1 THEN 7 ELSE x+100 END, x FROM u WHERE CASE WHEN x=2 THEN ${overflow} ELSE 1 END`,
  `INSERT OR IGNORE INTO t(a,b) SELECT CASE x WHEN 1 THEN 7 ELSE x+100 END, CASE WHEN x=3 THEN ${overflow} END FROM u`,
  `INSERT INTO t(a,b) SELECT DISTINCT CASE x WHEN 1 THEN 7 ELSE x+100 END, CASE WHEN x=2 THEN ${overflow} END FROM u`,
  `INSERT INTO t(a,b) SELECT CASE x WHEN 1 THEN 7 ELSE x+100 END, CASE WHEN x=2 THEN ${overflow} END FROM u LIMIT 1`,
  `INSERT INTO t(a,b) SELECT CASE p.x WHEN 1 THEN 7 ELSE p.x+100 END, CASE WHEN p.x=2 THEN ${overflow} END FROM u p JOIN u q ON p.x=q.x`,
  `INSERT INTO t(a,b) SELECT x+100, x FROM u UNION ALL SELECT 7, ${overflow}`,
  `INSERT INTO t(a,b) SELECT x+100, x FROM u UNION ALL SELECT 7, 1 UNION ALL SELECT 8, ${overflow}`,
  `INSERT OR IGNORE INTO t(a,b) SELECT x+100, x FROM u UNION ALL SELECT 7, 1 UNION ALL SELECT x+200, ${overflow} FROM u`,
  "INSERT INTO t(a,b) SELECT CASE x WHEN 1 THEN 7 ELSE x+100 END, max(x) FROM u GROUP BY x",
  `INSERT INTO t(a,b) SELECT CASE x WHEN 1 THEN 7 ELSE x+100 END, CASE WHEN x=2 THEN ${overflow} END FROM u ORDER BY x`,
  `INSERT INTO t(a,b) SELECT x+100, x FROM u LIMIT ${overflow}`,
]);

// SQLite accepts these; SQLike rejects them before any write: last_insert_rowid()
// read where SQLite's plan decides when rows are computed (ORDER BY, GROUP BY,
// windows, UNION / INTERSECT / EXCEPT, a compound ORDER BY) or inside a FROM
// item (FROM subquery, CTE, view, ON clause), and a SELECT reading a table a
// REPLACE or DO UPDATE may change through triggers and foreign key actions.
const rowidRejection = /^unsupported INSERT SELECT: last_insert_rowid\(\) is read while rows are inserted$/;
const changeRejection = /^unsupported INSERT SELECT: the SELECT reads a table that (REPLACE|DO UPDATE) may change while rows are inserted$/;
const rejected: (Case & { error: RegExp })[] = [
  ...plain("rowid", [
    `INSERT INTO t(b) SELECT ${lir} FROM u ORDER BY x DESC`,
    `INSERT INTO v(p,q) SELECT k, ${lir} FROM w ORDER BY k`,
    `INSERT INTO t(b) SELECT l FROM (SELECT ${lir} AS l FROM u)`,
    `INSERT INTO t(b) WITH c AS (SELECT ${lir} AS l FROM u) SELECT l FROM c`,
    `INSERT INTO t(b) SELECT x FROM u JOIN w ON w.k = ${lir} - 6`,
    `INSERT INTO v(p,q) SELECT x, ${lir} FROM u GROUP BY x`,
    `INSERT INTO v(p,q) SELECT k, row_number() OVER () + ${lir} FROM w`,
    `INSERT INTO t(b) SELECT ${lir} FROM u UNION ALL SELECT 99 UNION SELECT 98`,
    `INSERT INTO t(b) SELECT 99 UNION SELECT 98 UNION ALL SELECT ${lir} FROM u`,
    `INSERT INTO t(b) SELECT k FROM w WHERE ${lir} < 9 UNION SELECT k FROM w2`,
    `INSERT INTO v(p,q) SELECT k, ${lir} FROM w UNION ALL SELECT k, 0 FROM w2 ORDER BY 1`,
    `INSERT INTO t(b) SELECT ${lir} FROM u UNION ALL SELECT max(x) FROM u GROUP BY ${lir}`,
  ]).map((c) => ({ ...c, error: rowidRejection })),
  ...plain("view", ["INSERT INTO t(b) SELECT l FROM vl"], viewed).map((c) => ({
    ...c,
    error: rowidRejection,
  })),
  ...keyedCases("change", [
    "INSERT OR REPLACE INTO p SELECT pid+1, v FROM c",
    "INSERT OR REPLACE INTO p SELECT pid+1, v FROM c ORDER BY id",
    "INSERT INTO p SELECT pid+1, v FROM c WHERE true ON CONFLICT(id) DO UPDATE SET id=excluded.id+10",
    "INSERT OR REPLACE INTO p SELECT x+1, (SELECT count(*) FROM log WHERE m >= s.x) FROM s",
    "INSERT INTO p2 SELECT x, (SELECT count(*) FROM log WHERE m > s.x) FROM s WHERE true ON CONFLICT(id) DO UPDATE SET id=excluded.id+10, v=excluded.v",
  ]).map((c) => ({ ...c, error: changeRejection })),
];

const reads = (c: Case) => [
  "SELECT changes()",
  "SELECT last_insert_rowid()",
  ...c.tables.map((name) => `SELECT * FROM ${name} ORDER BY rowid`),
];
const queries = (c: Case) => [
  ...c.seed.map((sql, i) => ({ name: `seed${i}`, sql, write: true })),
  { name: "statement", sql: c.sql, write: true },
  ...reads(c).map((sql, i) => ({ name: `read${i}`, sql })),
];
// The official Wasm build prefixes the result code.
const outcome = async (run: () => Value[][] | Promise<Value[][]>) => {
  try {
    return { rows: await run() };
  } catch (error) {
    return { error: (error as Error).message.replace(/^SQLITE_\w+: sqlite3 result code \d+: /, "") };
  }
};
const message = (pattern: RegExp) => (error: unknown) =>
  error instanceof Error && pattern.test(error.message);

async function compare(c: Case, rejection?: RegExp) {
  const paths = await sixPaths(c.schema, queries(c)),
    native = new NodeDatabase(":memory:");
  try {
    if (c.foreignKeys) native.raw.exec("PRAGMA foreign_keys=ON");
    c.schema.forEach((s) => native.raw.exec(s));
    for (const [i, s] of c.seed.entries()) {
      native.raw.exec(s);
      for (const p of paths) await p.execute(`seed${i}`);
    }
    const before = await Promise.all(
      paths.map((p) => Promise.all(reads(c).map((_, i) => p.execute(`read${i}`)))),
    );
    const expected = await outcome(() => nativeValues(native, c.sql));
    if (rejection) assert.ok("rows" in expected, c.sql);
    for (const [i, p] of paths.entries()) {
      if (rejection) {
        await assert.rejects(() => p.execute("statement"), message(rejection), `${i}: ${c.sql}`);
        // A failed statement zeroes SQLike's changes(); the rest is unchanged.
        for (const [j, sql] of reads(c).entries())
          if (j > 0) assert.deepEqual(await p.execute(`read${j}`), before[i]?.[j], `${i}: ${sql}`);
      } else {
        assert.deepEqual(await outcome(() => p.execute("statement")), expected, `${i}`);
      }
    }
    if (rejection) return;
    for (const [j, sql] of reads(c).entries()) {
      const rows = nativeValues(native, sql);
      for (const [i, p] of paths.entries())
        assert.deepEqual(await p.execute(`read${j}`), rows, `${i}: ${sql}`);
    }
  } finally {
    native.close();
    await Promise.all(paths.map((p) => p.close()));
  }
}

for (const c of cases)
  test(`INSERT SELECT streaming: ${c.name} matches SQLite on six paths: ${c.sql}`, () => compare(c));

for (const c of failures)
  test(`INSERT SELECT streaming: ${c.name} fails as SQLite on six paths: ${c.sql}`, () => compare(c));

for (const c of rejected)
  test(`INSERT SELECT streaming: ${c.name} is rejected before any write on six paths: ${c.sql}`, () =>
    compare(c, c.error));

// DELETE triggers fire on REPLACE only with recursive_triggers.
test("INSERT SELECT streaming: REPLACE with recursive DELETE triggers is rejected", () => {
  const schema = [
    "CREATE TABLE q(a INTEGER PRIMARY KEY, b)",
    "CREATE TABLE s(x)",
    "CREATE TABLE log(m)",
    "CREATE TRIGGER td AFTER DELETE ON q BEGIN INSERT INTO log VALUES(old.a); END",
    "INSERT INTO q VALUES(1,0),(2,0)",
    "INSERT INTO s VALUES(1),(2)",
  ];
  const sql = "INSERT OR REPLACE INTO q SELECT x, (SELECT count(*) FROM log WHERE m < s.x) FROM s";
  const tables = ["SELECT * FROM q ORDER BY a", "SELECT * FROM log ORDER BY rowid"];
  for (const recursive of [false, true]) {
    const native = new NodeDatabase(":memory:"),
      moon = new MoonDatabase();
    try {
      for (const q of [...schema, `PRAGMA recursive_triggers=${recursive ? "ON" : "OFF"}`]) {
        native.raw.exec(q);
        moon.run(q);
      }
      if (recursive) {
        const before = tables.map((q) => moon.values(q));
        assert.doesNotThrow(() => native.run(sql));
        assert.throws(() => moon.run(sql), message(changeRejection));
        assert.deepEqual(tables.map((q) => moon.values(q)), before);
      } else {
        assert.deepEqual(moon.values(sql), nativeValues(native, sql));
        for (const q of tables) assert.deepEqual(moon.values(q), nativeValues(native, q), q);
      }
    } finally {
      native.close();
      moon.close();
    }
  }
});

// SQLite checks the value count when it prepares the statement, before the
// SELECT runs and whether or not it yields a row.
test("INSERT SELECT streaming: value counts are checked before the SELECT runs", () => {
  for (const sql of [
    "INSERT INTO t(b) SELECT x, x FROM u WHERE 0",
    "INSERT INTO t SELECT x FROM u WHERE 0",
    `INSERT INTO t(b) SELECT ${overflow}, 1 FROM u`,
    "INSERT INTO t(b) VALUES (1, 2)",
    "INSERT INTO t VALUES (1)",
    "INSERT INTO t VALUES (1,2),(3)",
    "INSERT INTO t(b) SELECT x FROM u UNION SELECT 1, 2",
    "INSERT INTO t(b) SELECT x FROM u UNION ALL SELECT 1, 2",
    "INSERT INTO t(b) SELECT x FROM u INTERSECT SELECT 1, 2",
    "INSERT INTO t(b) SELECT x FROM u EXCEPT SELECT 1, 2",
  ]) {
    const native = new NodeDatabase(":memory:"),
      moon = new MoonDatabase();
    try {
      for (const q of [...base, ...baseSeed]) {
        native.raw.exec(q);
        moon.run(q);
      }
      let expected = "";
      assert.throws(
        () => native.run(sql),
        (error: unknown) => ((expected = (error as Error).message), true),
      );
      assert.throws(() => moon.run(sql), { message: expected }, sql);
      assert.deepEqual(moon.values("SELECT * FROM t ORDER BY a"), [[7n, 0n]], sql);
    } finally {
      native.close();
      moon.close();
    }
  }
});

test("INSERT SELECT streaming: SQLite 3.53.4 and 3.54.1 agree on every shape", async () => {
  const sqlite = await sqlite3InitModule();
  for (const c of [...cases, ...failures, ...rejected]) {
    const native = new NodeDatabase(":memory:"),
      official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
    try {
      if (c.foreignKeys)
        for (const db of [native.raw, official.raw]) db.exec("PRAGMA foreign_keys=ON");
      for (const q of [...c.schema, ...c.seed]) {
        native.raw.exec(q);
        official.raw.exec(q);
      }
      assert.deepEqual(
        await outcome(() => official.values(c.sql)),
        await outcome(() => nativeValues(native, c.sql)),
        c.sql,
      );
      for (const q of reads(c))
        assert.deepEqual(official.values(q), nativeValues(native, q), `${c.sql}: ${q}`);
    } finally {
      native.close();
      official.raw.close();
    }
  }
});
