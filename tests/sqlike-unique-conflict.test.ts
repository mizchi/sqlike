import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { sixPaths } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";
import { aotBindings, aotValue } from "../src/aot-values.ts";
import type { Value } from "../src/contract.ts";

// UNIQUE and PRIMARY KEY conflicts as SQLite 3.53/3.54 reports and resolves
// them. SQLite checks the rowid (an INTEGER PRIMARY KEY) first and then every
// unique index newest first: a CREATE TABLE's constraints count in order of
// appearance (a repeated key keeps its first place), every CREATE UNIQUE INDEX
// after them; a WITHOUT ROWID table's INTEGER PRIMARY KEY index comes last. An
// ON CONFLICT target is checked before the rowid. The first conflict names the
// failure (`t.a`, `t.a, t.b`, `index 'name'` for an expression key, `t.rowid`),
// chooses the row DO UPDATE changes, and orders REPLACE's deletions. SQLike
// looks a key up in a sorted copy of the index once a table has been probed
// often enough, kept current by every write; the cases with a few hundred rows
// run on such copies. Every statement's result or error and every table are
// compared on plain SQL (JS / Wasm), portable AOT (JS / Wasm) and binary
// defined (JS / Wasm).
type Case = {
  name: string;
  schema: string[];
  steps: string[];
  reads: string[];
  foreignKeys?: boolean;
};

const values = (n: number, row: (i: number) => string) =>
  Array.from({ length: n }, (_, i) => `(${row(i + 1)})`).join(",");

const cases: Case[] = [
  {
    name: "rowid first, then the newest index",
    schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, n)"],
    steps: [
      "INSERT INTO t VALUES(1,1,1,0),(2,2,2,0)",
      "INSERT INTO t VALUES(1,1,1,0)",
      "INSERT INTO t VALUES(3,1,1,0)",
      "INSERT INTO t VALUES(3,1,3,0)",
      "INSERT INTO t(a,b,n) VALUES(5,5,0),(1,6,0)",
      "UPDATE t SET a=2, b=2 WHERE id=1",
      "UPDATE t SET a=2 WHERE id=1",
      "UPDATE t SET id=2 WHERE id=1",
      "UPDATE t SET b=b, n=n+1",
      "INSERT OR IGNORE INTO t VALUES(3,1,2,0)",
      "INSERT INTO t(rowid,a,b,n) VALUES(1,7,7,0)",
    ],
    reads: ["SELECT * FROM t ORDER BY id"],
  },
  {
    name: "a PRIMARY KEY counts where it appears",
    schema: [
      "CREATE TABLE m(a UNIQUE, b PRIMARY KEY, c UNIQUE)",
      "CREATE TABLE m2(a UNIQUE, b, c UNIQUE, PRIMARY KEY(b))",
      "CREATE TABLE q(a, b, UNIQUE(a, b), PRIMARY KEY(b, a))",
      "CREATE TABLE d(a UNIQUE PRIMARY KEY, b UNIQUE)",
      "CREATE TABLE e(a UNIQUE, b UNIQUE, UNIQUE(a))",
      "CREATE TABLE f(a PRIMARY KEY UNIQUE, b UNIQUE, UNIQUE(b, a))",
      // Quoted names, strings and nested parentheses are not constraints.
      `CREATE TABLE s("unique" UNIQUE /* unique */, k CHECK(k <> 'unique') DEFAULT 'primary', -- primary key\n z UNIQUE, CONSTRAINT "primary" UNIQUE(z, k), CONSTRAINT pk PRIMARY KEY(k), UNIQUE(k, "unique"))`,
    ],
    steps: [
      "INSERT INTO m VALUES(1,1,1),(2,2,2)",
      "INSERT INTO m2 VALUES(1,1,1)",
      "INSERT INTO q VALUES(1,1)",
      "INSERT INTO d VALUES(1,1)",
      "INSERT INTO e VALUES(1,1)",
      "INSERT INTO f VALUES(1,1)",
      "INSERT INTO s VALUES(1,1,1)",
      "INSERT INTO m VALUES(1,1,1)",
      "INSERT INTO m VALUES(1,1,3)",
      "INSERT INTO m VALUES(1,3,3)",
      "INSERT INTO m2 VALUES(1,1,1)",
      "INSERT INTO m2 VALUES(1,2,1)",
      "INSERT INTO q VALUES(1,1)",
      "INSERT INTO d VALUES(1,1)",
      "INSERT INTO e VALUES(1,1)",
      "INSERT INTO f VALUES(1,1)",
      "INSERT INTO s VALUES(1,1,1)",
      "INSERT INTO s VALUES(2,1,1)",
      "INSERT INTO s VALUES(2,2,1)",
      "UPDATE m SET a=1, b=1, c=1 WHERE a=2",
      "UPDATE m SET a=1, b=1 WHERE a=2",
      "UPDATE m SET a=1 WHERE a=2",
    ],
    reads: ["SELECT * FROM m ORDER BY rowid", "SELECT * FROM m2 ORDER BY rowid", "SELECT * FROM q ORDER BY rowid", "SELECT * FROM s ORDER BY rowid"],
  },
  {
    name: "WITHOUT ROWID primary keys",
    schema: [
      "CREATE TABLE wr(k PRIMARY KEY, v UNIQUE, z UNIQUE) WITHOUT ROWID",
      "CREATE TABLE wi(k INTEGER PRIMARY KEY, v UNIQUE) WITHOUT ROWID",
      "CREATE TABLE wn(k INT PRIMARY KEY, v UNIQUE) WITHOUT ROWID",
      "CREATE TABLE wd(k INTEGER PRIMARY KEY DESC, v UNIQUE) WITHOUT ROWID",
      "CREATE TABLE wt(v UNIQUE, k INTEGER, PRIMARY KEY(k)) WITHOUT ROWID",
      "CREATE TABLE wc(a, b, v UNIQUE, PRIMARY KEY(a, b)) WITHOUT ROWID",
    ],
    steps: [
      "INSERT INTO wr VALUES(1,1,1)",
      "INSERT INTO wi VALUES(1,1)",
      "INSERT INTO wn VALUES(1,1)",
      "INSERT INTO wd VALUES(1,1)",
      "INSERT INTO wt VALUES(1,1)",
      "INSERT INTO wc VALUES(1,1,1)",
      "INSERT INTO wr VALUES(1,1,1)",
      "INSERT INTO wr VALUES(1,1,2)",
      "INSERT INTO wr VALUES(1,2,2)",
      "INSERT INTO wi VALUES(1,1)",
      "INSERT INTO wn VALUES(1,1)",
      "INSERT INTO wd VALUES(1,1)",
      "INSERT INTO wt VALUES(1,1)",
      "INSERT INTO wc VALUES(1,1,1)",
      "INSERT INTO wc VALUES(1,2,1)",
    ],
    reads: ["SELECT * FROM wr ORDER BY k", "SELECT * FROM wc ORDER BY a, b"],
  },
  {
    name: "explicit rowids and quoted names",
    schema: [
      "CREATE TABLE r(a UNIQUE)",
      'CREATE TABLE "my t"("a b" UNIQUE, c, d)',
      `CREATE UNIQUE INDEX "i'x" ON "my t"(c, lower(c))`,
      'CREATE UNIQUE INDEX ie ON "my t"(abs(d))',
    ],
    steps: [
      "INSERT INTO r(rowid,a) VALUES(1,1),(2,2)",
      'INSERT INTO "my t" VALUES(1,1,1)',
      "INSERT INTO r(rowid,a) VALUES(1,1)",
      "INSERT INTO r(rowid,a) VALUES(3,1)",
      "INSERT INTO r(rowid,a) VALUES(1,3)",
      'INSERT INTO "my t" VALUES(1,2,2)',
      'INSERT INTO "my t" VALUES(2,1,2)',
      'INSERT INTO "my t" VALUES(2,2,-1)',
      'UPDATE "my t" SET d=-d',
    ],
    reads: ["SELECT rowid, * FROM r ORDER BY rowid", 'SELECT * FROM "my t" ORDER BY rowid'],
  },
  {
    name: "CREATE UNIQUE INDEX after the table's constraints",
    schema: [
      "CREATE TABLE x(id INTEGER PRIMARY KEY, a UNIQUE, b, c)",
      "CREATE UNIQUE INDEX xb ON x(b)",
      "CREATE UNIQUE INDEX xa ON x(a)",
      "CREATE UNIQUE INDEX xc ON x(c DESC, b)",
    ],
    steps: [
      "INSERT INTO x VALUES(1,1,1,1),(2,2,2,2)",
      "INSERT INTO x VALUES(3,1,1,1)",
      "INSERT INTO x VALUES(3,1,1,3)",
      "INSERT INTO x VALUES(3,3,1,3)",
      "INSERT INTO x VALUES(3,3,3,3)",
      "UPDATE x SET b=2, c=2 WHERE id=1",
    ],
    reads: ["SELECT * FROM x ORDER BY id"],
  },
  {
    name: "partial indexes, NULLs, collations and numeric keys",
    schema: [
      "CREATE TABLE p(a, b, d, UNIQUE(a, b))",
      "CREATE UNIQUE INDEX pd ON p(d) WHERE d > 10",
      "CREATE TABLE n(a TEXT COLLATE NOCASE UNIQUE, b TEXT COLLATE RTRIM UNIQUE, c TEXT UNIQUE)",
      "CREATE UNIQUE INDEX nc ON n(c COLLATE NOCASE)",
      "CREATE TABLE k(a UNIQUE, t TEXT UNIQUE)",
    ],
    steps: [
      "INSERT INTO p VALUES(1,1,11),(NULL,NULL,5),(1,NULL,5),(1,NULL,NULL)",
      "INSERT INTO n VALUES('Ab','x','Q')",
      "INSERT INTO k VALUES(1,1)",
      "INSERT INTO p VALUES(2,2,11)",
      "INSERT INTO p VALUES(2,2,5)",
      "INSERT INTO p VALUES(1,NULL,NULL),(NULL,1,NULL)",
      "INSERT INTO p VALUES(1,1,12)",
      "UPDATE p SET d=11 WHERE d=5 AND a IS NULL",
      "UPDATE p SET d=d+1",
      "INSERT INTO n VALUES('aB','y','r')",
      "INSERT INTO n VALUES('z','x  ','s')",
      "INSERT INTO n VALUES('z','w','q')",
      "INSERT INTO n VALUES('z','w','Q')",
      "INSERT INTO n VALUES('ab ','X','R')",
      "INSERT INTO k VALUES(1.0,2)",
      "INSERT INTO k VALUES('1',2)",
      "INSERT INTO k VALUES(2,'1')",
      "INSERT INTO k VALUES(3,1.0)",
    ],
    reads: ["SELECT * FROM p ORDER BY rowid", "SELECT * FROM n ORDER BY rowid", "SELECT a, typeof(a), t, typeof(t) FROM k ORDER BY rowid"],
  },
  {
    name: "ON CONFLICT checks its target first",
    schema: [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, n)",
      "CREATE TABLE u(id INTEGER PRIMARY KEY, a, b, n)",
      "CREATE UNIQUE INDEX ua ON u(a)",
      "CREATE UNIQUE INDEX ub ON u(b)",
    ],
    steps: [
      "INSERT INTO t VALUES(1,1,1,0),(2,2,2,0)",
      "INSERT INTO u VALUES(1,1,1,0),(2,2,2,0)",
      "INSERT INTO t VALUES(3,1,2,0) ON CONFLICT DO UPDATE SET n=n+1",
      "INSERT INTO u VALUES(3,1,2,0) ON CONFLICT DO UPDATE SET n=n+1",
      "INSERT INTO t VALUES(3,1,2,0) ON CONFLICT DO NOTHING",
      "INSERT INTO t VALUES(3,1,2,0) ON CONFLICT(b) DO NOTHING",
      "INSERT INTO t VALUES(3,1,2,0) ON CONFLICT(a) DO UPDATE SET n=10",
      "INSERT INTO u VALUES(3,1,2,0) ON CONFLICT(a) DO UPDATE SET n=10",
      "INSERT INTO t VALUES(1,2,5,0) ON CONFLICT(a) DO UPDATE SET n=20",
      "INSERT INTO t VALUES(3,1,5,0) ON CONFLICT(id) DO UPDATE SET n=30",
      "INSERT INTO t VALUES(2,1,5,0) ON CONFLICT(id) DO UPDATE SET n=40",
      "INSERT INTO t VALUES(3,5,2,0) ON CONFLICT(a) DO NOTHING",
      "INSERT INTO t VALUES(3,1,2,0) ON CONFLICT(a) DO UPDATE SET b=2",
      "INSERT INTO t VALUES(3,1,2,0) ON CONFLICT(a) DO UPDATE SET id=2",
      "INSERT INTO t VALUES(3,1,2,0) ON CONFLICT(a) DO UPDATE SET n=50 WHERE excluded.b > 5",
      "INSERT OR IGNORE INTO t VALUES(3,1,2,0) ON CONFLICT(b) DO UPDATE SET n=60",
      "INSERT INTO t(a,b,n) VALUES(7,7,0),(1,8,0) ON CONFLICT(a) DO UPDATE SET n=n+excluded.b",
    ],
    reads: ["SELECT * FROM t ORDER BY id", "SELECT * FROM u ORDER BY id"],
  },
  // REPLACE deletes the conflicting rows in check order: the foreign key
  // cascade fires the child's DELETE trigger once per deleted parent. An outer
  // INSERT OR REPLACE / OR IGNORE resolves a trigger's UPDATE the same way.
  {
    name: "REPLACE deletes in check order",
    foreignKeys: true,
    schema: [
      "CREATE TABLE p(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
      "CREATE TABLE c(cid INTEGER PRIMARY KEY, pid REFERENCES p(id) ON DELETE CASCADE)",
      "CREATE TABLE log(m)",
      "CREATE TRIGGER td AFTER DELETE ON c BEGIN INSERT INTO log VALUES(old.pid); END",
      "CREATE TABLE q(x)",
      "CREATE TRIGGER tq AFTER INSERT ON q BEGIN UPDATE p SET a=1, b=6 WHERE id=new.x; END",
    ],
    steps: [
      "INSERT INTO p VALUES(1,1,1),(2,2,2),(3,3,3),(4,4,4),(5,5,5),(6,6,6)",
      "INSERT INTO c VALUES(1,1),(2,2),(3,3),(4,4),(5,5),(6,6)",
      "INSERT OR REPLACE INTO p VALUES(7,1,2)",
      "INSERT INTO c VALUES(7,7)",
      "INSERT OR REPLACE INTO p VALUES(3,4,5)",
      "INSERT INTO c VALUES(8,3)",
      "INSERT OR IGNORE INTO q VALUES(3)",
      "INSERT INTO q VALUES(3)",
      "INSERT OR REPLACE INTO q VALUES(3)",
      "REPLACE INTO p VALUES(8,8,8),(9,8,7)",
    ],
    reads: [
      "SELECT * FROM p ORDER BY id",
      "SELECT * FROM c ORDER BY cid",
      "SELECT * FROM log ORDER BY rowid",
      "SELECT * FROM q ORDER BY rowid",
    ],
  },
  // A column definition that repeats UNIQUE has one index: the next
  // definition's constraint keeps its place after it.
  {
    name: "a repeated UNIQUE in one column definition counts once",
    schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE UNIQUE, b UNIQUE)"],
    steps: [
      "INSERT INTO t VALUES(1,1,1),(2,2,2)",
      "INSERT INTO t VALUES(3,1,2)",
      "INSERT INTO t VALUES(3,1,9) ON CONFLICT(b) DO UPDATE SET a=50",
      "INSERT INTO t VALUES(3,9,2) ON CONFLICT(b) DO UPDATE SET a=60",
      "INSERT INTO t VALUES(3,1,8) ON CONFLICT(a) DO UPDATE SET b=70",
    ],
    reads: ["SELECT * FROM t ORDER BY id"],
  },
  // A partial index is an ON CONFLICT target only for a WHERE that SQLite
  // compares equal to its own: names fold case and may name the table. The
  // WHEREs that find no target are compared below.
  {
    name: "a partial index target needs the same WHERE",
    schema: [
      "CREATE TABLE t(a, b, c)",
      "CREATE UNIQUE INDEX ti ON t(a) WHERE b > 0",
      "CREATE TABLE u(a, b, c)",
      "CREATE UNIQUE INDEX ui ON u(a) WHERE b > 0 AND c > 0",
    ],
    steps: [
      "INSERT INTO t VALUES(1,1,1)",
      "INSERT INTO u VALUES(1,1,1)",
      "INSERT INTO t VALUES(1,2,2) ON CONFLICT(a) WHERE b > 0 DO UPDATE SET c=10",
      "INSERT INTO t VALUES(1,2,2) ON CONFLICT(a) WHERE B > 0 DO UPDATE SET c=11",
      "INSERT INTO t VALUES(1,2,2) ON CONFLICT(a) WHERE t.b > 0 DO UPDATE SET c=12",
      'INSERT INTO t VALUES(1,2,2) ON CONFLICT(a) WHERE "b" > 0 DO UPDATE SET c=13',
      "INSERT INTO t VALUES(1,2,2) ON CONFLICT(a) WHERE (b > 0) DO UPDATE SET c=14",
      "INSERT INTO u VALUES(1,2,2) ON CONFLICT(a) WHERE b > 0 AND c > 0 DO UPDATE SET c=20",
    ],
    reads: ["SELECT * FROM t ORDER BY rowid", "SELECT * FROM u ORDER BY rowid"],
  },
  // A few hundred rows: the checks run on sorted copies that every write keeps.
  {
    name: "sorted copies follow inserts, updates, deletes and failures",
    schema: [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, b INTEGER)",
      "CREATE TABLE q(x)",
      "CREATE TRIGGER tq AFTER INSERT ON q BEGIN UPDATE t SET a='k299' WHERE a='k297'; END",
    ],
    steps: [
      `INSERT INTO t(a,b) VALUES${values(300, (i) => `'k${i}',${i}`)}`,
      "INSERT INTO t(a,b) VALUES('k150',0)",
      "INSERT INTO t(a,b) VALUES('k300',0)",
      "INSERT INTO t(a,b) VALUES('n1',0)",
      "DELETE FROM t WHERE b % 2 = 0",
      "INSERT INTO t(a,b) VALUES('k2',0)",
      "INSERT INTO t(a,b) VALUES('k3',0)",
      "UPDATE t SET a = a || 'x' WHERE b < 100",
      "INSERT INTO t(a,b) VALUES('k1',0)",
      "INSERT INTO t(a,b) VALUES('k5x',0)",
      "INSERT INTO t(a,b) VALUES('k101',0)",
      "INSERT INTO t(a,b) VALUES('z1',0),('z2',0),('k101',0)",
      "INSERT INTO t(a,b) VALUES('z1',0),('z2',0)",
      "UPDATE t SET a='z1' WHERE a='z2'",
      "INSERT OR REPLACE INTO t(a,b) VALUES('k103',-1),('k105',-1),('k1',-1)",
      "INSERT OR IGNORE INTO t(a,b) VALUES('k107',-2),('w1',-2)",
      "UPDATE t SET b = b + 1",
      "INSERT OR IGNORE INTO q VALUES(1)",
      "INSERT INTO q VALUES(2)",
      "INSERT OR REPLACE INTO q VALUES(3)",
      "INSERT INTO t(a,b) VALUES('k297',0)",
    ],
    reads: ["SELECT * FROM t ORDER BY id"],
  },
  {
    name: "sorted copies of NOCASE, DESC, composite and partial indexes",
    schema: [
      "CREATE TABLE z(a TEXT, b INTEGER, c INTEGER, d INTEGER)",
      "CREATE UNIQUE INDEX za ON z(a COLLATE NOCASE)",
      "CREATE UNIQUE INDEX zb ON z(b DESC, c)",
      "CREATE UNIQUE INDEX zd ON z(d) WHERE d > 0",
    ],
    steps: [
      `INSERT INTO z VALUES${values(300, (i) => `'Key${i}',${i % 10},${Math.floor(i / 10)},${i % 3 === 0 ? i : -i}`)}`,
      "INSERT INTO z VALUES('KEY5',99,99,1000)",
      "INSERT INTO z VALUES('new1',5,0,1001)",
      "INSERT INTO z VALUES('new2',99,99,9)",
      "INSERT INTO z VALUES('new3',99,98,-4)",
      "UPDATE z SET d=4 WHERE a='Key4'",
      "INSERT INTO z VALUES('new4',97,97,4)",
      "UPDATE z SET d=-d WHERE d > 0 AND d < 50",
      "INSERT INTO z VALUES('new5',96,96,3)",
      "INSERT INTO z VALUES('KEY6',6,0,6)",
      "UPDATE z SET a=lower(a) WHERE rowid < 20",
      "UPDATE z SET a=upper(a) WHERE rowid = 30",
      "UPDATE z SET a='KEY31' WHERE rowid = 30",
      "UPDATE z SET b=b+1 WHERE c = 7",
      "UPDATE z SET b=b-1 WHERE c = 8 AND b > 0",
      "INSERT INTO z VALUES(NULL,NULL,NULL,NULL),(NULL,NULL,NULL,NULL)",
    ],
    reads: ["SELECT * FROM z ORDER BY rowid"],
  },
  {
    name: "nine UNIQUE columns of one table",
    schema: [
      `CREATE TABLE y(${Array.from({ length: 9 }, (_, i) => `c${i + 1} UNIQUE`).join(", ")})`,
    ],
    steps: [
      `INSERT INTO y VALUES${values(200, (i) => Array.from({ length: 9 }, (_, j) => i * 10 + j).join(","))}`,
      `INSERT INTO y VALUES(${Array.from({ length: 9 }, (_, j) => (j === 0 ? 20 : 5000 + j)).join(",")})`,
      `INSERT INTO y VALUES(${Array.from({ length: 9 }, (_, j) => (j === 4 ? 104 : 6000 + j)).join(",")})`,
      `INSERT INTO y VALUES(${Array.from({ length: 9 }, (_, j) => (j === 0 || j === 8 ? 10 + j : 7000 + j)).join(",")})`,
      `INSERT INTO y VALUES${values(50, (i) => Array.from({ length: 9 }, (_, j) => 10000 + i * 10 + j).join(","))}`,
      `UPDATE y SET c3 = c3 + 1 WHERE c1 < 100`,
      `UPDATE y SET c9 = c9 - 1000 WHERE c1 >= 10000`,
      `UPDATE y SET c9 = 18 WHERE c1 = 20`,
    ],
    reads: ["SELECT * FROM y ORDER BY rowid"],
  },
  {
    name: "two tables written alternately through a trigger",
    schema: [
      "CREATE TABLE a(x UNIQUE)",
      "CREATE TABLE b(y UNIQUE)",
      "CREATE TRIGGER ta AFTER INSERT ON a BEGIN INSERT INTO b VALUES(new.x || 'b'); END",
    ],
    steps: [
      `INSERT INTO a VALUES${values(200, (i) => `'${i}'`)}`,
      "INSERT INTO a VALUES('17')",
      "INSERT INTO b VALUES('18b')",
      "INSERT INTO a VALUES('201'),('202')",
      "INSERT INTO b VALUES('203b')",
      "INSERT INTO a VALUES('203')",
    ],
    reads: ["SELECT * FROM a ORDER BY rowid", "SELECT * FROM b ORDER BY rowid"],
  },
];

const queries = (c: Case) => [
  ...c.steps.map((sql, i) => ({ name: `step${i}`, sql, write: true })),
  ...c.reads.map((sql, i) => ({ name: `read${i}`, sql })),
];
// The official Wasm build prefixes the result code.
const outcome = async (run: () => Value[][] | Promise<Value[][]>) => {
  try {
    return { rows: await run() };
  } catch (error) {
    return { error: (error as Error).message.replace(/^SQLITE_\w+: sqlite3 result code \d+: /, "") };
  }
};

for (const c of cases)
  test(`UNIQUE conflicts: ${c.name} match SQLite on six paths`, async () => {
    const paths = await sixPaths(c.schema, queries(c)),
      native = new NodeDatabase(":memory:");
    try {
      if (c.foreignKeys) native.raw.exec("PRAGMA foreign_keys=ON");
      c.schema.forEach((s) => native.raw.exec(s));
      for (const [i, sql] of c.steps.entries()) {
        const expected = await outcome(() => nativeValues(native, sql));
        for (const [j, p] of paths.entries())
          assert.deepEqual(await outcome(() => p.execute(`step${i}`)), expected, `${j}: ${sql}`);
      }
      for (const [i, sql] of c.reads.entries()) {
        const expected = nativeValues(native, sql);
        for (const [j, p] of paths.entries()) assert.deepEqual(await p.execute(`read${i}`), expected, `${j}: ${sql}`);
      }
    } finally {
      native.close();
      await Promise.all(paths.map((p) => p.close()));
    }
  });

test("UNIQUE conflicts: SQLite 3.53.4 and 3.54.1 agree on every case", async () => {
  const sqlite = await sqlite3InitModule();
  for (const c of cases) {
    const native = new NodeDatabase(":memory:"),
      official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
    try {
      if (c.foreignKeys) for (const db of [native.raw, official.raw]) db.exec("PRAGMA foreign_keys=ON");
      for (const s of c.schema) {
        native.raw.exec(s);
        official.raw.exec(s);
      }
      for (const sql of c.steps)
        assert.deepEqual(await outcome(() => official.values(sql)), await outcome(() => nativeValues(native, sql)), sql);
      for (const sql of c.reads) assert.deepEqual(official.values(sql), nativeValues(native, sql), sql);
    } finally {
      native.close();
      official.raw.close();
    }
  }
});

// Schema changes, transactions and images, compared on plain SQL (JS / Wasm).
const runtimes = async () => {
  const wasm = (
    await WebAssembly.instantiate(
      readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"),
      {},
      { builtins: ["js-string"], importedStringConstants: "_" },
    )
  ).instance.exports as unknown as typeof js;
  return [js, wasm];
};
const connect = (runtime: typeof js, image?: Uint8Array) => {
  const handle = runtime.database_open();
  const checked = (text: string) => {
    const r = JSON.parse(text);
    if (r.error) throw Error(r.error);
    return r;
  };
  if (image) checked(runtime.database_import_sqlite_base64(handle, Buffer.from(image).toString("base64")));
  return (sql: string): Value[][] =>
    checked(
      /^\s*(SELECT|WITH)\b/i.test(sql)
        ? runtime.database_query_values(handle, sql, "[]")
        : runtime.database_exec(handle, sql, aotBindings([]), false),
    ).rows.map((row: unknown[]) => row.map((cell) => aotValue(cell as never)));
};
async function compareScript(setup: string[], steps: string[], reads: string[], image = false) {
  for (const runtime of await runtimes()) {
    const native = new NodeDatabase(":memory:");
    try {
      setup.forEach((s) => native.raw.exec(s));
      const run = connect(runtime, image ? native.raw.serialize() : undefined);
      if (!image) setup.forEach((s) => run(s));
      for (const sql of steps) {
        const expected = await outcome(() => nativeValues(native, sql));
        assert.deepEqual(await outcome(() => run(sql)), expected, sql);
      }
      for (const sql of reads) assert.deepEqual(run(sql), nativeValues(native, sql), sql);
    } finally {
      native.close();
    }
  }
}

test("UNIQUE conflicts: CREATE UNIQUE INDEX names the new index on JS/Wasm", () =>
  compareScript(
    [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b, c, d)",
      `INSERT INTO t(a,b,c,d) VALUES${values(300, (i) => `${i},${i % 150},${i},${i % 2 ? i : 0}`)}`,
    ],
    [
      "CREATE UNIQUE INDEX tb ON t(b)",
      "CREATE UNIQUE INDEX tbc ON t(b, c)",
      "CREATE UNIQUE INDEX te ON t(b % 7, c / 1000)",
      "CREATE UNIQUE INDEX tp ON t(b) WHERE c <= 150",
      "CREATE UNIQUE INDEX tq ON t(b) WHERE c <= 151",
      "CREATE UNIQUE INDEX td ON t(d)",
      "CREATE UNIQUE INDEX tdp ON t(d) WHERE d != 0",
      "INSERT INTO t(a,b,c,d) VALUES(1000,1,1000,1)",
      "INSERT INTO t(a,b,c,d) VALUES(1000,1,10,2)",
      "INSERT INTO t(a,b,c,d) VALUES(1000,1,1000,0)",
      "DROP INDEX tbc",
      "INSERT INTO t(a,b,c,d) VALUES(1000,1,10,2)",
      "UPDATE t SET b = b + 1000 WHERE c > 150",
      "CREATE UNIQUE INDEX tb ON t(b)",
      "INSERT INTO t(a,b,c,d) VALUES(1001,1001,0,0)",
    ],
    ["SELECT * FROM t ORDER BY id"],
  ));

// An added, reordered or rewritten term finds no partial index target, a
// prepare-time error.
// `==` is `=` and `!=` is `<>` to SQLite, so either spelling names the index.
test("UNIQUE conflicts: a different partial index WHERE finds no target on JS/Wasm", () =>
  compareScript(
    [
      "CREATE TABLE t(a, b, c)",
      "CREATE UNIQUE INDEX ti ON t(a) WHERE b > 0",
      "CREATE TABLE u(a, b, c)",
      "CREATE UNIQUE INDEX ui ON u(a) WHERE b > 0 AND c > 0",
      "CREATE TABLE v(a, b, c)",
      "CREATE UNIQUE INDEX vi ON v(a) WHERE b == 1 AND c != 0",
      "INSERT INTO t VALUES(1,1,1)",
      "INSERT INTO u VALUES(1,1,1)",
      "INSERT INTO v VALUES(1,1,1)",
    ],
    [
      "INSERT INTO t VALUES(1,2,2) ON CONFLICT(a) WHERE b > 0 AND c > 0 DO UPDATE SET c=15",
      "INSERT INTO t VALUES(1,2,2) ON CONFLICT(a) WHERE 0 < b DO UPDATE SET c=16",
      "INSERT INTO t VALUES(1,2,2) ON CONFLICT(a) WHERE b > 0.0 DO UPDATE SET c=17",
      "INSERT INTO t VALUES(1,2,2) ON CONFLICT(a) WHERE b >= 1 DO UPDATE SET c=18",
      "INSERT INTO t VALUES(1,2,2) ON CONFLICT(a) WHERE b > (SELECT 0) DO UPDATE SET c=19",
      "INSERT INTO u VALUES(1,2,2) ON CONFLICT(a) WHERE c > 0 AND b > 0 DO UPDATE SET c=21",
      "INSERT INTO u VALUES(1,2,2) ON CONFLICT(a) WHERE b > 0 DO UPDATE SET c=22",
      "INSERT INTO v VALUES(1,1,2) ON CONFLICT(a) WHERE b = 1 AND c <> 0 DO UPDATE SET c=23",
      "INSERT INTO v VALUES(1,1,2) ON CONFLICT(a) WHERE b == 1 AND c != 0 DO UPDATE SET c=24",
      "INSERT INTO v VALUES(1,1,2) ON CONFLICT(a) WHERE b = 1 AND c > 0 DO UPDATE SET c=25",
    ],
    ["SELECT * FROM t ORDER BY rowid", "SELECT * FROM u ORDER BY rowid", "SELECT * FROM v ORDER BY rowid"],
  ));

// With recursive_triggers, REPLACE fires DELETE triggers. A BEFORE DELETE
// RAISE(IGNORE) keeps the conflicting row and an AFTER DELETE trigger can write
// the key back: SQLite deletes once per conflict in check order, then checks
// the keys again and fails instead of deleting a second time. A trigger's
// UPDATE under an outer INSERT OR REPLACE resolves its conflicts the same way.
test("UNIQUE conflicts: REPLACE checks again after its DELETE triggers on JS/Wasm", () =>
  compareScript(
    [
      "PRAGMA recursive_triggers=ON",
      "CREATE TABLE w(id INTEGER PRIMARY KEY, a UNIQUE, b)",
      "CREATE TRIGGER tw AFTER DELETE ON w WHEN old.id < 100 BEGIN INSERT INTO w VALUES(old.id + 100, old.a, old.b); END",
      "CREATE TABLE g(a UNIQUE, b)",
      "CREATE TRIGGER tg BEFORE DELETE ON g BEGIN SELECT RAISE(IGNORE); END",
      "CREATE TABLE p(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, c)",
      "CREATE TRIGGER tp BEFORE DELETE ON p WHEN old.c = 'keep' BEGIN SELECT RAISE(IGNORE); END",
      "CREATE TABLE q(x)",
      "CREATE TRIGGER tq AFTER INSERT ON q BEGIN UPDATE p SET a=1, b=2 WHERE id=new.x; END",
      "CREATE TABLE r(id INTEGER PRIMARY KEY, a)",
      "CREATE TRIGGER tr AFTER DELETE ON r WHEN old.a < 100 BEGIN INSERT INTO r VALUES(old.id, old.a + 100); END",
      "CREATE TABLE rq(x)",
      "CREATE TRIGGER trq AFTER INSERT ON rq BEGIN UPDATE r SET id=1 WHERE id=new.x; END",
      "CREATE TABLE log(m)",
      "CREATE TABLE l(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, c)",
      "CREATE UNIQUE INDEX lc ON l(c)",
      "CREATE TRIGGER tl AFTER DELETE ON l BEGIN INSERT INTO log VALUES(old.id); END",
    ],
    [
      "INSERT INTO w VALUES(1,1,'a')",
      "INSERT OR REPLACE INTO w VALUES(2,1,'c')",
      "INSERT INTO g(rowid,a,b) VALUES(1,1,1)",
      "INSERT OR REPLACE INTO g(rowid,a,b) VALUES(1,5,5)",
      "INSERT OR REPLACE INTO g(rowid,a,b) VALUES(2,1,5)",
      "INSERT INTO p VALUES(1,1,10,'x'),(2,20,2,'keep'),(3,3,3,'z')",
      "INSERT OR REPLACE INTO q VALUES(3)",
      "UPDATE p SET c='y' WHERE id=2",
      "INSERT OR REPLACE INTO q VALUES(3)",
      "INSERT INTO r VALUES(1,1),(2,2)",
      "INSERT OR REPLACE INTO rq VALUES(2)",
      "INSERT INTO l VALUES(1,1,1,1),(2,2,2,2),(3,3,3,3)",
      "INSERT OR REPLACE INTO l VALUES(4,1,2,3)",
      "REPLACE INTO l VALUES(4,9,9,9)",
    ],
    [
      "SELECT * FROM w ORDER BY id",
      "SELECT rowid, * FROM g ORDER BY rowid",
      "SELECT * FROM p ORDER BY id",
      "SELECT * FROM q ORDER BY rowid",
      "SELECT * FROM r ORDER BY id",
      "SELECT * FROM rq ORDER BY rowid",
      "SELECT * FROM l ORDER BY id",
      "SELECT * FROM log ORDER BY rowid",
    ],
  ));

test("UNIQUE conflicts: rolled back writes leave no keys behind on JS/Wasm", () =>
  compareScript(
    ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE)", "CREATE TABLE u(b UNIQUE)", "CREATE UNIQUE INDEX ua ON u(b || 'x')"],
    [
      `INSERT INTO t(a) VALUES${values(200, (i) => `${i}`)}`,
      "BEGIN",
      `INSERT INTO t(a) VALUES${values(200, (i) => `${i + 1000}`)}`,
      "DELETE FROM t WHERE a <= 100",
      "INSERT INTO t(a) VALUES(1050)",
      "ROLLBACK",
      "INSERT INTO t(a) VALUES(1050)",
      "INSERT INTO t(a) VALUES(50)",
      "BEGIN",
      "SAVEPOINT s",
      `INSERT INTO t(a) VALUES${values(100, (i) => `${i + 2000}`)}`,
      "UPDATE t SET a = a + 10000 WHERE a < 150",
      "ROLLBACK TO s",
      "INSERT INTO t(a) VALUES(2050)",
      "INSERT INTO t(a) VALUES(10140)",
      "INSERT INTO t(a) VALUES(140)",
      "RELEASE s",
      "COMMIT",
      `INSERT INTO u VALUES${values(100, (i) => `'${i}'`)}`,
      "INSERT INTO u VALUES('5')",
      "INSERT INTO u VALUES(5)",
      "SELECT count(*) FROM u",
    ],
    ["SELECT * FROM t ORDER BY id", "SELECT * FROM u ORDER BY rowid"],
  ));

test("UNIQUE conflicts: an imported SQLite image is checked by its indexes on JS/Wasm", () =>
  compareScript(
    [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, b INTEGER, c TEXT COLLATE NOCASE)",
      "CREATE UNIQUE INDEX tc ON t(c)",
      "CREATE UNIQUE INDEX tb ON t(b) WHERE b > 0",
      "CREATE TABLE w(k TEXT PRIMARY KEY, v UNIQUE) WITHOUT ROWID",
      `INSERT INTO t(a,b,c) VALUES${values(2000, (i) => `'k${i}',${i % 2 ? i : -i},'C${i}'`)}`,
      `INSERT INTO w VALUES${values(500, (i) => `'w${i}',${i}`)}`,
    ],
    [
      "INSERT INTO t(a,b,c) VALUES('k7',0,'x')",
      "INSERT INTO t(a,b,c) VALUES('n',7,'x')",
      "INSERT INTO t(a,b,c) VALUES('n',8,'c9')",
      "INSERT INTO t(a,b,c) VALUES('n',-8,'x')",
      "INSERT INTO w VALUES('w5',0)",
      "INSERT INTO w VALUES('n',5)",
      "INSERT INTO w VALUES('w5',5)",
      "UPDATE t SET b = -b WHERE id <= 10",
      "INSERT INTO t(a,b,c) VALUES('n2',2,'x2')",
      "INSERT INTO t(a,b,c) VALUES('n3',3,'x3')",
    ],
    ["SELECT * FROM t ORDER BY id", "SELECT * FROM w ORDER BY k"],
    true,
  ));
