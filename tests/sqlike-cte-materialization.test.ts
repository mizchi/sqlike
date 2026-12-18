import { test } from "node:test";
import assert from "node:assert/strict";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { sixPaths } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";
import { buildCatalog } from "../scripts/aot-compiler.ts";
import { buildDefinedCatalog } from "../scripts/defined-compiler.ts";

// When SQLite 3.53/3.54 computes a CTE, FROM subquery or view once for the
// statement while INSERT / UPDATE / DELETE changes the tables it reads. A FROM
// item SQLite keeps whole (aggregate, DISTINCT, LIMIT, a compound other than
// UNION ALL, recursion, no FROM) that does not depend on the outer row is
// computed once when it cannot be a co-routine: a CTE expanded twice or reached
// from RETURNING, or an item after an outer join or another kept item. The
// SELECT that names it twice fills it as it starts; a lone reference fills it
// when its loop first opens. SQLike follows the first and the per-row
// co-routine, and rejects before any write the shapes whose fill time it does
// not follow. Results, changes() and every table are compared on plain SQL
// (JS / Wasm), portable AOT (JS / Wasm) and binary defined (JS / Wasm).
type Case = { name: string; schema: string[]; sql: string };

const t = "CREATE TABLE t(a INTEGER PRIMARY KEY, b INTEGER)",
  u = "CREATE TABLE u(x INTEGER)",
  views = [
    "CREATE VIEW vw AS SELECT sum(b) AS s FROM t",
    "CREATE VIEW vp AS SELECT b AS s FROM t WHERE a=2",
  ],
  seed = ["INSERT INTO t VALUES(1,10),(2,20),(3,30)", "INSERT INTO u VALUES(1),(2)"],
  plain = [t, u, ...views],
  // Triggers change u, which the target does not hold.
  triggered = [
    t,
    u,
    "CREATE TRIGGER tu AFTER UPDATE ON t BEGIN UPDATE u SET x=x+1; END",
    "CREATE TRIGGER ti AFTER INSERT ON t BEGIN UPDATE u SET x=x+10; END",
  ];

const sum = "c AS (SELECT sum(b) AS s FROM t)";
const cases: Case[] = [
  ...[
    // Named twice in one FROM: computed once as the SELECT first starts, even
    // where that SELECT's WHERE is false for the row or a CASE skips it.
    `UPDATE t SET b=(WITH ${sum} SELECT x.s+y.s+t.a FROM c AS x, c AS y)`,
    `UPDATE t SET b=(WITH ${sum} SELECT x.s+y.s+t.a FROM c AS x, c AS y WHERE t.a>1)`,
    `UPDATE t SET b=CASE WHEN a>1 THEN (WITH ${sum} SELECT x.s+y.s+t.a FROM c AS x, c AS y) END`,
    `UPDATE t SET b=(WITH ${sum} SELECT x.s+t.a FROM u, c AS x, c AS y WHERE u.x=1)`,
    "UPDATE t SET b=(WITH c AS (SELECT b AS s FROM t WHERE a=2 UNION SELECT b FROM t WHERE a=99) SELECT x.s+y.s+t.a FROM c AS x, c AS y)",
    "UPDATE t SET b=(WITH RECURSIVE c(n) AS (SELECT sum(b) FROM t UNION ALL SELECT n+1 FROM c WHERE n<0) SELECT x.n+t.a FROM c AS x, c AS y)",
    // A flattened body, or a lone kept one, is evaluated again for each row.
    "UPDATE t SET b=(WITH c AS (SELECT b AS s FROM t WHERE a=2) SELECT x.s+y.s+t.a FROM c AS x, c AS y)",
    `UPDATE t SET b=(WITH ${sum} SELECT s+t.a FROM c)`,
    // RETURNING resolves its subquery twice, so the CTE is computed once.
    `UPDATE t SET b=b+1 RETURNING (WITH ${sum} SELECT s+t.a FROM c)`,
    `UPDATE t SET b=b+1 RETURNING (WITH ${sum} SELECT s+t.a FROM c WHERE s>0)`,
    "DELETE FROM t WHERE a<3 RETURNING (WITH c AS (SELECT count(*) AS s FROM t) SELECT s+t.a FROM c)",
    "DELETE FROM t WHERE a<3 RETURNING (WITH c AS (SELECT count(*) AS s FROM t) SELECT x.s+y.s+t.a FROM c x, c y)",
    // FROM subqueries and views at a co-routine position.
    "UPDATE t SET b=(SELECT d.s+t.a FROM u, (SELECT sum(b) AS s FROM t) AS d WHERE u.x=1)",
    "UPDATE t SET b=(SELECT d.s+t.a FROM (SELECT x FROM u) AS z, (SELECT sum(b) AS s FROM t) AS d WHERE z.x=1)",
    "UPDATE t SET b=(SELECT x.s+t.a FROM vw AS x)",
    // A CROSS JOIN keeps the item after it from being a co-routine; a
    // flattened item and the first item are unaffected.
    "UPDATE t SET b=(SELECT d.s+t.a FROM u CROSS JOIN (SELECT b AS s FROM t WHERE a=2) AS d WHERE u.x=1)",
    "UPDATE t SET b=(SELECT d.s+t.a FROM (SELECT sum(b) AS s FROM t) AS d CROSS JOIN u WHERE u.x=1)",
    `UPDATE t SET b=(WITH ${sum} SELECT x.s+t.a FROM u CROSS JOIN c AS x CROSS JOIN c AS y WHERE u.x=1)`,
    "UPDATE t SET b=(SELECT x.s+y.s+t.a FROM vp AS x, vp AS y)",
    // Statement CTEs: each subquery that names one is a receiver.
    `WITH ${sum} UPDATE t SET b=(SELECT s+t.a FROM c)`,
    `WITH ${sum} UPDATE t SET b=(SELECT x.s+t.a FROM c AS x, c AS y)`,
    `WITH ${sum} UPDATE t SET b=(SELECT s+t.a FROM c), a=a+(SELECT s FROM c)*0`,
    `WITH ${sum} UPDATE t SET b=b+1 RETURNING (SELECT s+t.a FROM c)`,
    "WITH RECURSIVE c(n) AS (SELECT sum(b) FROM t UNION ALL SELECT n+1 FROM c WHERE n<0) UPDATE t SET b=(SELECT n+t.a FROM c)",
    "WITH RECURSIVE c(n) AS (SELECT sum(b) FROM t UNION ALL SELECT n+1 FROM c WHERE n<0) UPDATE t SET b=(SELECT x.n+t.a FROM c AS x, c AS y)",
    "WITH c AS (SELECT b AS s FROM t WHERE a=2) UPDATE t SET b=(SELECT x.s+y.s+t.a FROM c AS x, c AS y)",
    `WITH ${sum} UPDATE t SET b=CASE WHEN a=1 THEN (SELECT x.s FROM c AS x, c AS y LIMIT 0) ELSE (SELECT x.s+t.a FROM c AS x) END`,
    `WITH ${sum} UPDATE t SET b=CASE WHEN a=1 THEN (SELECT x.s FROM c AS x WHERE x.s<0) ELSE (SELECT x.s+t.a FROM c AS x) END`,
    `WITH ${sum} UPDATE t SET b=a+1 WHERE a IN (SELECT a FROM t, c WHERE b<c.s)`,
    `WITH ${sum} UPDATE t SET b=(SELECT s FROM c)+a WHERE (SELECT s FROM c)>0`,
    // INSERT and UPSERT.
    `INSERT INTO t VALUES(4,40),(5,50) RETURNING (WITH ${sum} SELECT x.s+y.s FROM c x, c y)`,
    `INSERT INTO t VALUES(4,40),(5,50) RETURNING (WITH ${sum} SELECT x.s FROM c x)`,
    `INSERT INTO t VALUES(4,(WITH ${sum} SELECT x.s+y.s FROM c x, c y)),(5,(WITH ${sum} SELECT x.s FROM c x))`,
    `INSERT INTO t SELECT x+10,(WITH ${sum} SELECT x.s+y.s FROM c x, c y) FROM u`,
    `INSERT INTO t SELECT x+10,(WITH ${sum} SELECT c.s+u.x FROM c) FROM u`,
    `INSERT INTO t VALUES(1,0),(2,0) ON CONFLICT(a) DO UPDATE SET b=(WITH ${sum} SELECT x.s+y.s+excluded.a FROM c x, c y)`,
    `INSERT INTO t VALUES(1,0),(2,0) ON CONFLICT(a) DO UPDATE SET b=(WITH ${sum} SELECT x.s+excluded.a FROM c x)`,
    `INSERT INTO t VALUES(1,0),(2,0) ON CONFLICT(a) DO UPDATE SET b=(WITH ${sum} SELECT x.s FROM c x WHERE excluded.a>1)`,
    `INSERT INTO t VALUES(1,0),(2,0) ON CONFLICT(a) DO UPDATE SET b=b+1 RETURNING (WITH ${sum} SELECT x.s+t.a FROM c x)`,
  ].map((sql, i) => ({ name: `target ${i + 1}`, schema: plain, sql })),
  ...[
    // A trigger changes the table the CTE reads between rows.
    "UPDATE t SET b=(WITH c AS (SELECT sum(x) AS s FROM u) SELECT x.s+y.s+t.a FROM c x, c y)",
    "UPDATE t SET b=(WITH c AS (SELECT sum(x) AS s FROM u) SELECT x.s+t.a FROM c x)",
    "UPDATE t SET b=(WITH c AS (SELECT sum(x) AS s FROM u) SELECT x.s+t.a FROM c x WHERE t.a>1)",
    "UPDATE t SET b=b+1 RETURNING (WITH c AS (SELECT sum(x) AS s FROM u) SELECT x.s+t.a FROM c x)",
    "INSERT INTO t VALUES(4,40),(5,50) RETURNING (WITH c AS (SELECT sum(x) AS s FROM u) SELECT x.s+y.s FROM c x, c y)",
    "WITH c AS (SELECT sum(x) AS s FROM u) UPDATE t SET b=(SELECT x.s+t.a FROM c x, c y)",
  ].map((sql, i) => ({ name: `trigger ${i + 1}`, schema: triggered, sql })),
];

// SQLite accepts these; SQLike rejects them before any write. A lone
// reference that a WHERE term reading none of its FROM may skip, a CTE named
// twice only through another CTE or through EXISTS, a kept item after an outer
// or CROSS join or another kept item, and a view joined to itself.
const rejected: Case[] = [
  ...[
    `UPDATE t SET b=b+1 RETURNING (WITH ${sum} SELECT s+t.a FROM c WHERE t.a>1)`,
    `UPDATE t SET b=(WITH ${sum} SELECT x.s+t.a FROM c AS x WHERE t.a>1 AND EXISTS (SELECT 1 FROM c))`,
    `UPDATE t SET b=(WITH ${sum} SELECT x.s+t.a FROM c AS x WHERE EXISTS (SELECT 1 FROM c))`,
    `UPDATE t SET b=(WITH ${sum}, e AS (SELECT s FROM c) SELECT x.s+y.s+t.a FROM e AS x, e AS y)`,
    "UPDATE t SET b=(SELECT d.s+t.a FROM u LEFT JOIN (SELECT sum(b) AS s FROM t) AS d ON 1 WHERE u.x=1)",
    "UPDATE t SET b=(SELECT d.s+t.a FROM u LEFT JOIN (SELECT sum(b) AS s FROM t) AS d ON 1 WHERE d.s>0)",
    "UPDATE t SET b=(SELECT d.s+t.a FROM (SELECT sum(b) AS s FROM t) AS d RIGHT JOIN u ON 1 WHERE u.x=1)",
    "UPDATE t SET b=(SELECT d.s+t.a FROM u CROSS JOIN (SELECT sum(b) AS s FROM t) AS d WHERE u.x=1)",
    `UPDATE t SET b=(WITH ${sum} SELECT c.s+t.a FROM u CROSS JOIN c WHERE u.x=1)`,
    "UPDATE t SET b=(SELECT d.s+t.a FROM (SELECT 1 AS k) AS z, (SELECT sum(b) AS s FROM t) AS d)",
    "UPDATE t SET b=(SELECT x.s+y.s+t.a FROM vw AS x, vw AS y)",
    "UPDATE t SET b=(SELECT x.s+t.a FROM u LEFT JOIN vw AS x ON 1 WHERE u.x=1)",
    `WITH ${sum} UPDATE t SET b=(SELECT s FROM c WHERE t.a>0)+(SELECT count(*) FROM c, c AS d WHERE t.a>0)+a`,
    `WITH ${sum}, e AS (SELECT s FROM c) UPDATE t SET b=(SELECT x.s+y.s+t.a FROM e AS x, e AS y)`,
    `WITH ${sum} UPDATE t SET b=CASE WHEN a=1 THEN (SELECT x.s FROM c AS x WHERE t.a>1) ELSE (SELECT x.s+t.a FROM c AS x) END`,
    `WITH ${sum} UPDATE t SET b=(SELECT c.s+t.a FROM u LEFT JOIN c ON 1 WHERE u.x=1)`,
    `INSERT INTO t VALUES(4,40),(5,50) RETURNING (WITH ${sum} SELECT x.s FROM c x WHERE t.a>4)`,
    "INSERT INTO t VALUES(1,0),(2,0) ON CONFLICT(a) DO UPDATE SET b=(SELECT d.s+excluded.a FROM u LEFT JOIN (SELECT sum(b) AS s FROM t) AS d ON 1 WHERE u.x=1)",
    `INSERT INTO t VALUES(1,0),(2,0) ON CONFLICT(a) DO UPDATE SET b=b+1 RETURNING (WITH ${sum} SELECT x.s+t.a FROM c x WHERE t.a>1)`,
    "DELETE FROM t WHERE a<3 RETURNING (WITH c AS (SELECT count(*) AS s FROM t) SELECT x.s+t.a FROM c x WHERE t.a>1)",
  ].map((sql, i) => ({ name: `target ${i + 1}`, schema: plain, sql })),
  ...[
    "UPDATE t SET b=(SELECT d.s+t.a FROM t AS z LEFT JOIN (SELECT sum(x) AS s FROM u) AS d ON 1 WHERE z.a=1)",
  ].map((sql, i) => ({ name: `trigger ${i + 1}`, schema: triggered, sql })),
];

const message = (pattern: RegExp) => (error: unknown) =>
  error instanceof Error && pattern.test(error.message);
const reads = ["SELECT * FROM t ORDER BY a", "SELECT * FROM u ORDER BY rowid"];

for (const c of cases)
  test(`CTE materialization: ${c.name} matches SQLite on six paths: ${c.sql}`, async () => {
    const queries = [
      ...seed.map((sql, i) => ({ name: `seed${i}`, sql, write: true })),
      { name: "statement", sql: c.sql, write: true },
      { name: "changes", sql: "SELECT changes()" },
      ...reads.map((sql, i) => ({ name: `read${i}`, sql })),
    ];
    const paths = await sixPaths(c.schema, queries),
      native = new NodeDatabase(":memory:");
    try {
      c.schema.forEach((s) => native.raw.exec(s));
      for (const [i, s] of seed.entries()) {
        native.raw.exec(s);
        for (const p of paths) await p.execute(`seed${i}`);
      }
      const expected = nativeValues(native, c.sql);
      for (const [i, p] of paths.entries())
        assert.deepEqual(await p.execute("statement"), expected, `${i}`);
      for (const q of queries.slice(seed.length + 1)) {
        const rows = nativeValues(native, q.sql);
        for (const [i, p] of paths.entries())
          assert.deepEqual(await p.execute(q.name), rows, `${i}: ${q.sql}`);
      }
    } finally {
      native.close();
      await Promise.all(paths.map((p) => p.close()));
    }
  });

test("CTE materialization: unsupported fill times are rejected before any write", () => {
  for (const c of rejected) {
    const native = new NodeDatabase(":memory:"),
      moon = new MoonDatabase();
    try {
      for (const q of [...c.schema, ...seed]) {
        native.raw.exec(q);
        moon.run(q);
      }
      const before = reads.map((q) => moon.values(q));
      assert.doesNotThrow(() => native.run(c.sql), c.sql);
      assert.throws(
        () => moon.run(c.sql),
        message(/^unsupported subquery: .+ may read a changed table and be computed once$/),
        c.sql,
      );
      assert.deepEqual(reads.map((q) => moon.values(q)), before, c.sql);
      assert.throws(() => buildCatalog({ schema: c.schema, queries: [{ name: "q", sql: c.sql }] }), c.sql);
      assert.throws(() => buildDefinedCatalog({ schema: c.schema, queries: [{ name: "q", sql: c.sql }] }), c.sql);
    } finally {
      native.close();
      moon.close();
    }
  }
});

test("CTE materialization: MATERIALIZED and NOT MATERIALIZED stay unsupported", () => {
  for (const hint of ["MATERIALIZED", "NOT MATERIALIZED"]) {
    const sql = `UPDATE t SET b=(WITH c AS ${hint} (SELECT sum(b) AS s FROM t) SELECT s+t.a FROM c)`;
    const native = new NodeDatabase(":memory:"),
      moon = new MoonDatabase();
    try {
      for (const q of [...plain, ...seed]) {
        native.raw.exec(q);
        moon.run(q);
      }
      const before = reads.map((q) => moon.values(q));
      assert.doesNotThrow(() => native.run(sql), sql);
      assert.throws(() => moon.run(sql), message(/^SQL syntax: /), sql);
      assert.deepEqual(reads.map((q) => moon.values(q)), before, sql);
    } finally {
      native.close();
      moon.close();
    }
  }
});

test("CTE materialization: SQLite 3.53.4 and 3.54.1 agree on every shape", async (t) => {
  const sqlite = await sqlite3InitModule();
  // Another Node release embeds another SQLite: the shapes are still compared,
  // but that run does not cover the pinned pair.
  const probe = new NodeDatabase(":memory:"),
    wasm = new sqlite.oo1.DB(":memory:");
  const versions = [
    String(probe.raw.prepare("SELECT sqlite_version() v").get()!.v),
    String(wasm.selectValue("SELECT sqlite_version()")),
  ];
  probe.close();
  wasm.close();
  if (versions.join("/") !== "3.53.4/3.54.1")
    t.diagnostic(`compared SQLite ${versions.join(" and ")}, not the pinned 3.53.4 and 3.54.1`);
  for (const c of [...cases, ...rejected]) {
    const native = new NodeDatabase(":memory:"),
      official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
    try {
      for (const q of [...c.schema, ...seed]) {
        native.raw.exec(q);
        official.raw.exec(q);
      }
      assert.deepEqual(official.values(c.sql), nativeValues(native, c.sql), c.sql);
      for (const q of reads)
        assert.deepEqual(official.values(q), nativeValues(native, q), `${c.sql}: ${q}`);
    } finally {
      native.close();
      official.raw.close();
    }
  }
});
