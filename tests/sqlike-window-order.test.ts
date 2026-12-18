import { test } from "node:test";
import assert from "node:assert/strict";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";

// The order of the rows a SELECT with windows returns, as SQLite 3.53.4 and
// 3.54.1 produce it. SQLite computes the windows that compare equal to the
// first one (PARTITION BY, ORDER BY and frame, after its fixed frames for the
// ranking functions) over a subquery that holds the other windows and is
// sorted by that window's PARTITION BY and ORDER BY, so the rows come out as a
// stable sort by the first window over a stable sort by the next ones, and
// row_number() ties, ROWS frames and LIMIT follow that order. An ORDER BY term
// that names a result column (an AS name, a column number or an equal
// expression) sorts by a copy of the column whose windows are computed in the
// subquery, and without DISTINCT the column shows that copy. Compared on plain
// SQL (JS / Wasm), portable AOT (JS / Wasm) and binary defined (JS / Wasm).
const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY, g TEXT COLLATE NOCASE, v, w)",
  "CREATE TABLE o(id, v)",
  "CREATE TABLE a(k, x)",
  "CREATE TABLE b(k, y)",
  "CREATE VIEW ranked AS SELECT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) AS n FROM t",
];
const seed = [
  "INSERT INTO t VALUES(1,'b',2,NULL),(2,'a',1,30),(3,'B',2,10),(4,'c',NULL,20),(5,'a',1,10),(6,'b',3,NULL),(7,'A',2,20),(8,'c',1,30),(9,NULL,3,10)",
  "INSERT INTO a VALUES(1,'p'),(2,'q'),(NULL,'r'),(3,'s')",
  "INSERT INTO b VALUES(2,'u'),(4,'v'),(1,'w'),(NULL,'x')",
];

const queries = [
  // Without ORDER BY the rows follow the first window.
  "SELECT id, row_number() OVER (ORDER BY v) FROM t",
  "SELECT id, rank() OVER (PARTITION BY g ORDER BY v), sum(id) OVER (ORDER BY w DESC) FROM t",
  "SELECT id, row_number() OVER (ORDER BY v), count(*) OVER (PARTITION BY g), lag(id) OVER (ORDER BY w, id) FROM t",
  "SELECT id, count(*) OVER (PARTITION BY g), row_number() OVER (ORDER BY v), lag(id) OVER (ORDER BY w DESC NULLS FIRST) FROM t",
  // Windows that compare equal share a level, whatever function or spelling.
  "SELECT id, rank() OVER (ORDER BY v), count(*) OVER (PARTITION BY g), dense_rank() OVER (ORDER BY v), sum(id) OVER (ORDER BY t.v) FROM t",
  "SELECT id, row_number() OVER (ORDER BY t.v), count(*) OVER (PARTITION BY g), sum(id) OVER (ORDER BY v ROWS UNBOUNDED PRECEDING) FROM t",
  "SELECT id, row_number() OVER (ORDER BY v), count(*) OVER (PARTITION BY g), count(*) FILTER (WHERE w > 10) OVER (ORDER BY v ROWS UNBOUNDED PRECEDING) FROM t",
  "SELECT id, ntile(2) OVER (ORDER BY v), cume_dist() OVER (ORDER BY v), percent_rank() OVER (PARTITION BY g ORDER BY w), lead(id) OVER (ORDER BY v) FROM t",
  // Frames and ties read the order the deeper levels left.
  "SELECT id, sum(id) OVER (ORDER BY v ROWS 1 PRECEDING), row_number() OVER (PARTITION BY g) FROM t",
  "SELECT id, group_concat(id, '.') OVER (PARTITION BY g ROWS UNBOUNDED PRECEDING), first_value(id) OVER (ORDER BY w), last_value(id) OVER (ORDER BY v ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING) FROM t",
  "SELECT id, g, count(*) OVER (PARTITION BY g COLLATE BINARY), row_number() OVER (PARTITION BY g ORDER BY id DESC) FROM t",
  "SELECT id, row_number() OVER w, count(*) OVER (PARTITION BY g) FROM t WINDOW w AS (ORDER BY v DESC)",
  "SELECT id, sum(id) OVER (ORDER BY v RANGE BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE TIES), row_number() OVER (ORDER BY w) FROM t",
  // An explicit EXCLUDE NO OTHERS is a different window from no EXCLUDE.
  "SELECT id, row_number() OVER (ORDER BY v), count(*) OVER (PARTITION BY g), sum(id) OVER (ORDER BY v ROWS UNBOUNDED PRECEDING EXCLUDE NO OTHERS) FROM t",
  "SELECT id, sum(id) OVER (ORDER BY v ROWS UNBOUNDED PRECEDING EXCLUDE NO OTHERS), count(*) OVER (PARTITION BY g), row_number() OVER (ORDER BY v) FROM t",
  "SELECT id, row_number() OVER (PARTITION BY g ORDER BY v) FROM t LIMIT 3 OFFSET 2",
  "SELECT id, row_number() OVER (ORDER BY v) FROM t WHERE w IS NOT NULL",
  "SELECT DISTINCT g, count(*) OVER (PARTITION BY g) FROM t",
  "SELECT group_concat(id, ',') FROM (SELECT id, rank() OVER (ORDER BY v DESC), count(*) OVER (PARTITION BY g) FROM t)",
  "SELECT (SELECT id FROM (SELECT id, row_number() OVER (ORDER BY w), count(*) OVER (PARTITION BY v) FROM t))",
  "SELECT * FROM ranked",
  "SELECT id, r FROM ranked WHERE n > 1",
  // ORDER BY ties keep the window order; a window only in ORDER BY counts.
  "SELECT id, row_number() OVER (ORDER BY v) FROM t ORDER BY g",
  "SELECT id FROM t ORDER BY g, rank() OVER (ORDER BY v)",
  "SELECT id, count(*) OVER (PARTITION BY g) FROM t ORDER BY row_number() OVER (ORDER BY w), id",
  // A term naming a result column sorts by its copy, which the column shows.
  "SELECT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY r",
  "SELECT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY 2 DESC",
  "SELECT id, row_number() OVER (ORDER BY v), count(*) OVER (PARTITION BY g) FROM t ORDER BY row_number() OVER (ORDER BY v)",
  "SELECT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY +2, r",
  "SELECT id, sum(id) OVER (ORDER BY v ROWS 1 PRECEDING) AS s, rank() OVER (PARTITION BY g) FROM t ORDER BY s, s",
  "SELECT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY r LIMIT 4",
  "SELECT *, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY 5, 1",
  // As in SQLite, the column names `*` expands to are names a term can match.
  "SELECT *, row_number() OVER (ORDER BY v) AS id FROM t ORDER BY id",
  "SELECT *, row_number() OVER (ORDER BY v DESC) AS g FROM t ORDER BY g, 5",
  // The bare name of a FULL JOIN USING column is neither side's column.
  "SELECT k, a.k, row_number() OVER (ORDER BY k), count(*) OVER (PARTITION BY a.k), row_number() OVER (ORDER BY b.k) FROM a FULL JOIN b USING(k)",
  "SELECT k, a.k, row_number() OVER (ORDER BY y) AS r, count(*) OVER (PARTITION BY x IS NULL) FROM a FULL JOIN b USING(k) ORDER BY k",
  "SELECT group_concat(id || ':' || r, ',') FROM (SELECT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY r)",
  // An alias inside an expression is a copy too, but not shown.
  "SELECT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY -r",
  // With DISTINCT, a term naming a result column sorts by the column itself.
  "SELECT DISTINCT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY r",
  "SELECT DISTINCT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY -r",
  // Inside an expression a column of the FROM clause wins over an AS name.
  "SELECT id, row_number() OVER (ORDER BY w) AS v FROM t ORDER BY v + 0, id",
  "SELECT id, w AS v, v AS w FROM t ORDER BY v, w + 0, id",
  "SELECT id, v FROM t ORDER BY 2 COLLATE NOCASE, -1 * id",
  // A subquery compares equal to nothing, not even the same text: a window
  // with one is a level of its own, and an ORDER BY term with one names no
  // result column.
  "SELECT id, row_number() OVER (PARTITION BY (SELECT 0) ORDER BY id DESC), row_number() OVER (PARTITION BY (SELECT t.v)) FROM t",
  "SELECT id, row_number() OVER (ORDER BY (SELECT t.w)), row_number() OVER (ORDER BY (SELECT 0), id DESC) FROM t",
  "SELECT id, row_number() OVER (PARTITION BY (SELECT t.v) ORDER BY id DESC), sum(id) OVER (PARTITION BY (SELECT t.v) ORDER BY id DESC) FROM t",
  "SELECT id, row_number() OVER (ORDER BY (SELECT t.w)) AS r FROM t ORDER BY r",
  "SELECT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY (SELECT 1) + r",
  "SELECT id, row_number() OVER (ORDER BY (SELECT t.v)) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY (SELECT t.v)",
  "SELECT id, row_number() OVER (ORDER BY v), count(*) OVER (PARTITION BY (SELECT t.g)) FROM t ORDER BY row_number() OVER (ORDER BY v)",
  "SELECT id, (SELECT t.w) AS c, row_number() OVER (ORDER BY v) FROM t ORDER BY (SELECT t.w)",
  // Resolved alike against the outer row, a qualified and an unqualified
  // column still make different subqueries: the term sorts by its own value.
  "SELECT id, (SELECT v FROM (SELECT 0 AS v)) AS c FROM t ORDER BY (SELECT t.v FROM (SELECT 0 AS v)), id LIMIT 4",
  "SELECT id, (SELECT v FROM (SELECT 0 AS v)) AS c FROM t ORDER BY (SELECT t.v FROM (SELECT 0 AS v)), id",
  "SELECT id, (SELECT w FROM (SELECT 0 AS w)) AS c, row_number() OVER (ORDER BY id DESC) FROM t ORDER BY (SELECT t.w FROM (SELECT 0 AS w)) LIMIT 3",
  // Windows with a subquery written alike are still windows of their own:
  // each result column, ORDER BY term and copy reads its own, computed at its
  // own level.
  "SELECT id, row_number() OVER (ORDER BY (SELECT 1)) AS a, row_number() OVER (ORDER BY id DESC) AS b, row_number() OVER (ORDER BY (SELECT 1)) AS c FROM t",
  "SELECT id, row_number() OVER (ORDER BY id) AS b, row_number() OVER (ORDER BY (SELECT 1)) AS a, row_number() OVER (ORDER BY id DESC) AS d, row_number() OVER (ORDER BY (SELECT 1)) AS c FROM t",
  "SELECT id, row_number() OVER (ORDER BY id) AS b, row_number() OVER (ORDER BY (SELECT 1)) + row_number() OVER (ORDER BY id DESC) + row_number() OVER (ORDER BY (SELECT 1)) * 10 AS a FROM t",
  "SELECT id, sum(id) OVER (ORDER BY (SELECT 1) ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS a, row_number() OVER (ORDER BY id DESC) AS b, sum(id) OVER (ORDER BY (SELECT 1) ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS c FROM t",
  "SELECT id, row_number() OVER (ORDER BY (SELECT 1)) AS a, row_number() OVER (ORDER BY id DESC) AS b FROM t ORDER BY row_number() OVER (ORDER BY (SELECT 1))",
  "SELECT id, row_number() OVER (ORDER BY id) AS b, row_number() OVER (ORDER BY (SELECT 1)) AS a, row_number() OVER (ORDER BY id DESC) AS d FROM t ORDER BY 3",
  "SELECT id, row_number() OVER (ORDER BY (SELECT 1)) AS a, row_number() OVER (ORDER BY id DESC) AS b, row_number() OVER (ORDER BY (SELECT 1)) AS c FROM t ORDER BY a, c",
  "SELECT DISTINCT id, row_number() OVER (ORDER BY (SELECT 1)) AS a, row_number() OVER (ORDER BY id DESC) AS b, row_number() OVER (ORDER BY (SELECT 1)) AS c FROM t ORDER BY c",
  // A table may be called "$using"; its column is not the merged USING one.
  'SELECT k, row_number() OVER (ORDER BY k), count(*) OVER (PARTITION BY "$using".k) FROM a AS "$using" FULL JOIN b USING(k)',
  // INSERT SELECT writes the rows, and assigns rowids, in the same order.
  "INSERT INTO o SELECT id, row_number() OVER (ORDER BY v) FROM t",
  "SELECT rowid, id, v FROM o",
  "DELETE FROM o",
  "INSERT INTO o SELECT id, rank() OVER (PARTITION BY g ORDER BY w) FROM t WHERE id > 2",
  "SELECT rowid, id, v FROM o",
  "DELETE FROM o",
  "INSERT INTO o SELECT id, r FROM (SELECT id, row_number() OVER (ORDER BY v) AS r, count(*) OVER (PARTITION BY g) FROM t ORDER BY r) RETURNING rowid, id, v",
  "DELETE FROM o",
];

test("window SELECT output order matches SQLite on six paths", async () => {
  await compareSixQueries(queries, schema, seed);
});

test("an ORDER BY subquery is not matched to a projected subquery on six paths", async () => {
  // The review's reproduction: t.x and s.x would give both subqueries one key.
  await compareSixQueries(
    [
      "SELECT id, (SELECT x FROM s) AS a FROM t ORDER BY (SELECT t.x FROM s) LIMIT 1",
      "SELECT id, (SELECT x FROM s) AS a FROM t ORDER BY (SELECT t.x FROM s)",
      "SELECT id, (SELECT t.x FROM s) AS a FROM t ORDER BY (SELECT t.x FROM s) LIMIT 1",
      "SELECT id, (SELECT x FROM s) AS a FROM t ORDER BY (SELECT x FROM s), id DESC LIMIT 1",
      "SELECT id, row_number() OVER (ORDER BY id) AS r, (SELECT x FROM s) AS a FROM t ORDER BY (SELECT t.x FROM s) LIMIT 1",
    ],
    ["CREATE TABLE t(id INTEGER PRIMARY KEY, x)", "CREATE TABLE s(x)"],
    ["INSERT INTO t VALUES(1,20),(2,10)", "INSERT INTO s VALUES(0)"],
  );
});

const message = (pattern: RegExp) => (error: unknown) => error instanceof Error && pattern.test(error.message);

// SQLite checks ORDER BY column numbers while preparing, so even a SELECT that
// yields no row fails; any unary signs count, and a number beyond 32 bits is a
// constant.
const outOfRange: [string, RegExp][] = [
  ["SELECT id, row_number() OVER () FROM t ORDER BY 3", /^1st ORDER BY term out of range - should be between 1 and 2$/],
  ["SELECT id FROM t ORDER BY 1, 0", /^2nd ORDER BY term out of range - should be between 1 and 1$/],
  ["SELECT id FROM t ORDER BY 1, 1, -1", /^3rd ORDER BY term out of range - should be between 1 and 1$/],
  ["SELECT id FROM t ORDER BY 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2", /^11th ORDER BY term out of range - should be between 1 and 1$/],
  ["SELECT id FROM t ORDER BY 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2", /^22nd ORDER BY term out of range - should be between 1 and 1$/],
  ["SELECT * FROM t WHERE 0 ORDER BY 5", /^1st ORDER BY term out of range - should be between 1 and 4$/],
  ["SELECT id FROM t ORDER BY 70000", /^1st ORDER BY term out of range - should be between 1 and 1$/],
  ["SELECT id FROM t ORDER BY +0 COLLATE NOCASE", /^1st ORDER BY term out of range - should be between 1 and 1$/],
];

test("ORDER BY column numbers out of range fail as in SQLite", () => {
  for (const [sql, expected] of outOfRange) {
    const native = new NodeDatabase(":memory:"),
      moon = new MoonDatabase();
    try {
      for (const q of [...schema, ...seed]) {
        native.raw.exec(q);
        moon.run(q);
      }
      assert.throws(() => native.run(sql), message(expected), sql);
      assert.throws(() => moon.all(sql), message(expected), sql);
    } finally {
      native.close();
    }
  }
  const native = new NodeDatabase(":memory:"),
    moon = new MoonDatabase();
  try {
    for (const q of [...schema, ...seed]) {
      native.raw.exec(q);
      moon.run(q);
    }
    const sql = "SELECT id FROM t ORDER BY 9999999999, id";
    assert.deepEqual(moon.values(sql), nativeValues(native, sql), sql);
  } finally {
    native.close();
  }
});

test("window SELECT output order: SQLite 3.53.4 and 3.54.1 agree on every query", async () => {
  const sqlite = await sqlite3InitModule();
  const native = new NodeDatabase(":memory:"),
    official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  try {
    for (const q of [...schema, ...seed]) {
      native.raw.exec(q);
      official.raw.exec(q);
    }
    for (const sql of queries) assert.deepEqual(official.values(sql), nativeValues(native, sql), sql);
    // sqlite-wasm prefixes the result code to SQLite's message.
    for (const [sql, expected] of outOfRange)
      assert.throws(
        () => official.values(sql),
        message(new RegExp(`^SQLITE_ERROR: sqlite3 result code 1: ${expected.source.slice(1)}`)),
        sql,
      );
  } finally {
    native.close();
    official.raw.close();
  }
});
