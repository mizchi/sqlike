import { test } from "node:test";
import assert from "node:assert/strict";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";

// The order of GROUP BY groups, and the ORDER BY of FROM subqueries, views and
// CTEs, as SQLite 3.53.4 and 3.54.1 produce them without indexes. SQLite sorts
// the rows by the GROUP BY key, ascending in the key's collation, unless the
// ORDER BY it matches (the select's, the deepest window level's sort, or a
// compound arm's copy) has as many terms: each key then takes the DESC of the
// term at its place. It drops the ORDER BY of a FROM item without LIMIT when
// the select has ORDER BY or a join, and neither a window, an aggregate other
// than count(), min() and max(), nor UPDATE FROM's FROM needs it; a FROM item
// it flattens is judged by the select it joins. Compared on plain SQL (JS /
// Wasm), portable AOT (JS / Wasm) and binary defined (JS / Wasm).
const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY, g TEXT COLLATE NOCASE, v, w)",
  "CREATE TABLE m(id INTEGER PRIMARY KEY, x)",
  "CREATE TABLE u(x)",
  "CREATE VIEW va AS SELECT id, v FROM t ORDER BY id DESC",
  "CREATE VIEW vb AS SELECT * FROM va",
  "CREATE VIEW vc AS SELECT DISTINCT * FROM va",
  "CREATE VIEW vw AS SELECT * FROM (SELECT id, v FROM t ORDER BY id DESC)",
  "CREATE VIEW vu AS SELECT id, v FROM t UNION ALL SELECT 0, 0 ORDER BY 1 DESC",
  "CREATE VIEW vbad AS SELECT id, v FROM t ORDER BY abs(-9223372036854775808)",
];
const seed = [
  "INSERT INTO t VALUES(1,'b',2,NULL),(2,'a',1,30),(3,'B',2,10),(4,'c',NULL,20),(5,'a',1,10),(6,'b',3,NULL),(7,'A',2,20),(8,'c',1,30),(9,NULL,3,10)",
  "INSERT INTO m VALUES(1,'b'),(2,2),(3,x'00'),(4,1.5),(5,NULL),(6,'A'),(7,2.0),(8,'a'),(9,-1)",
];

const groups = [
  // Groups follow the key: NULL, numbers, text in its collation, blobs.
  "SELECT g, count(*) FROM t GROUP BY g",
  "SELECT v, count(*) FROM t GROUP BY v",
  "SELECT g, v, count(*) FROM t GROUP BY g, v",
  "SELECT v, g, count(*) FROM t GROUP BY v, g",
  "SELECT x, count(*) FROM m GROUP BY x",
  "SELECT x COLLATE NOCASE, count(*) FROM m GROUP BY x COLLATE NOCASE",
  "SELECT v + 0, count(*) FROM t GROUP BY v + 0",
  "SELECT lower(g), count(*) FROM t GROUP BY lower(g)",
  "SELECT g, w, count(*) FROM t WHERE id > 2 GROUP BY w, g",
  "SELECT t.g, count(*) FROM t JOIN m ON m.id = t.id GROUP BY t.g",
  "SELECT g, count(*) FROM t GROUP BY g HAVING count(*) > 1",
  "SELECT DISTINCT count(*) FROM t GROUP BY g",
  "SELECT g, count(*) FROM t GROUP BY g LIMIT 2 OFFSET 1",
  "SELECT * FROM (SELECT g, count(*) AS c FROM t GROUP BY g)",
  "SELECT (SELECT g FROM t GROUP BY g)",
  "SELECT id FROM t WHERE g IN (SELECT g FROM t GROUP BY g LIMIT 2)",
  // An ORDER BY of as many terms gives each key its DESC, whatever it sorts
  // by; NULLS FIRST / LAST is not copied. The ORDER BY sorts over the groups.
  "SELECT g, count(*) FROM t GROUP BY g ORDER BY count(*)",
  "SELECT g, count(*) FROM t GROUP BY g ORDER BY count(*) DESC",
  "SELECT g, count(*) FROM t GROUP BY g ORDER BY count(*) DESC NULLS FIRST",
  "SELECT g, count(*) FROM t GROUP BY g ORDER BY g NULLS LAST",
  "SELECT g, v, count(*) FROM t GROUP BY g, v ORDER BY count(*) DESC",
  "SELECT g, v, count(*) FROM t GROUP BY g, v ORDER BY count(*) DESC, sum(id) > 5",
  "SELECT g, v, count(*) FROM t GROUP BY g, v ORDER BY count(*), sum(id) > 5 DESC",
  "SELECT g, v, count(*) FROM t GROUP BY g, v ORDER BY v DESC, g",
  // Rows within a group keep their input order.
  "SELECT g, group_concat(id) FROM t GROUP BY g",
  "SELECT g, group_concat(id) FROM t GROUP BY g ORDER BY count(*) DESC",
  "SELECT v, group_concat(g) FROM t GROUP BY v",
  "SELECT g, json_group_array(id) FROM t GROUP BY g",
  "SELECT id % 3, group_concat(id) FROM t GROUP BY id % 3 ORDER BY 1 DESC",
  // Windows over the groups match the sort of their deepest level.
  "SELECT g, row_number() OVER () FROM t GROUP BY g",
  "SELECT g, row_number() OVER (ORDER BY count(*)) FROM t GROUP BY g",
  "SELECT g, row_number() OVER (ORDER BY count(*) DESC) FROM t GROUP BY g",
  "SELECT g, v, row_number() OVER (ORDER BY count(*) DESC) FROM t GROUP BY g, v",
  "SELECT g, v, row_number() OVER (PARTITION BY count(*) ORDER BY sum(id) > 5 DESC) FROM t GROUP BY g, v",
  "SELECT g, sum(count(*)) OVER (ORDER BY count(*) DESC ROWS UNBOUNDED PRECEDING) FROM t GROUP BY g",
  "SELECT g, row_number() OVER (ORDER BY count(*)), rank() OVER (ORDER BY g DESC) FROM t GROUP BY g",
  "SELECT g, row_number() OVER (ORDER BY count(*)) FROM t GROUP BY g ORDER BY count(*) DESC",
  "SELECT g, row_number() OVER w FROM t GROUP BY g WINDOW w AS (ORDER BY max(v))",
  "SELECT v, row_number() OVER (ORDER BY count(*) DESC) AS r FROM t GROUP BY v ORDER BY r",
  // Compound arms match the copy of the compound's ORDER BY.
  "SELECT g, count(*) FROM t GROUP BY g UNION ALL SELECT v, count(*) FROM t GROUP BY v",
  "SELECT g, count(*) FROM t GROUP BY g UNION ALL SELECT v, count(*) FROM t GROUP BY v ORDER BY 2 DESC",
  "SELECT g, count(*) FROM t GROUP BY g UNION ALL SELECT v, count(*) FROM t GROUP BY v LIMIT 5",
  "SELECT g, count(*) FROM t GROUP BY g UNION SELECT v, count(*) FROM t GROUP BY v",
  "SELECT g, v, count(*) FROM t GROUP BY g, v UNION ALL SELECT 1, 2, 3 ORDER BY 3 DESC",
];

const subqueries = [
  // The outer ORDER BY or a join drops the FROM subquery's ORDER BY.
  "SELECT id, v FROM (SELECT id, v FROM t ORDER BY id DESC) ORDER BY v",
  "SELECT id, v FROM (SELECT id, v FROM t ORDER BY id DESC)",
  "SELECT id, v FROM (SELECT id, v FROM t ORDER BY id DESC LIMIT 20) ORDER BY v",
  "SELECT id, v FROM (SELECT id, v FROM t ORDER BY id DESC) WHERE v > 1 ORDER BY v",
  "SELECT s.id, u.x FROM (SELECT id FROM t ORDER BY id DESC) AS s, (SELECT 1 AS x) AS u",
  "SELECT s.id, u.x FROM (SELECT 1 AS x) AS u, (SELECT id FROM t ORDER BY id DESC) AS s",
  "SELECT s.id FROM (SELECT id FROM t ORDER BY id DESC) AS s JOIN t ON t.id = s.id",
  "SELECT id, v FROM (SELECT DISTINCT id, v FROM t ORDER BY id DESC) ORDER BY v",
  "SELECT id, v FROM (SELECT id, v FROM t UNION ALL SELECT 10, 1 ORDER BY 1 DESC) ORDER BY v",
  "SELECT id, v FROM (SELECT id, v FROM t ORDER BY abs(-9223372036854775808)) ORDER BY v",
  "SELECT id, v FROM (SELECT id, v FROM t ORDER BY id DESC) UNION ALL SELECT 0, 0 ORDER BY 2",
  // Order-sensitive aggregates and windows keep it; count, min, max do not.
  "SELECT group_concat(id) FROM (SELECT id FROM t ORDER BY id DESC)",
  "SELECT group_concat(id) FROM (SELECT id FROM t ORDER BY id DESC) ORDER BY 1",
  "SELECT v, group_concat(id) FROM (SELECT id, v FROM t ORDER BY id DESC) GROUP BY v ORDER BY v",
  "SELECT v, count(*), min(id) FROM (SELECT id, v FROM t ORDER BY id DESC) GROUP BY v ORDER BY v",
  "SELECT v, json_group_array(id) FROM (SELECT id, v FROM t ORDER BY id DESC) GROUP BY v ORDER BY v",
  "SELECT id, v, row_number() OVER (ORDER BY v) FROM (SELECT id, v FROM t ORDER BY id DESC) ORDER BY v",
  "SELECT id, v, row_number() OVER () FROM (SELECT id, v FROM t ORDER BY id DESC) ORDER BY v",
  "SELECT (SELECT group_concat(id) FROM (SELECT id FROM t ORDER BY id DESC))",
  "SELECT (SELECT group_concat(id) FROM (SELECT id FROM t ORDER BY id DESC) ORDER BY 1)",
  "SELECT count(*) FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808)) ORDER BY 1",
  "SELECT count(id), min(id), max(id) FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808)) ORDER BY 1",
  "SELECT count(DISTINCT id) FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808)) ORDER BY 1",
  "SELECT count(*) FILTER (WHERE id > 2) FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808)) ORDER BY 1",
  // SQLite looks past an aggregate subquery: its ORDER BY stays.
  "SELECT * FROM (SELECT v, count(*) AS c FROM t GROUP BY v ORDER BY c DESC) ORDER BY c > 100",
  "SELECT * FROM (SELECT g, count(*) AS c FROM t GROUP BY g ORDER BY c DESC) ORDER BY c",
  "SELECT * FROM (SELECT v, count(*) AS c FROM t GROUP BY v ORDER BY c DESC) AS a, (SELECT 1) AS b",
  // Views and CTEs read as FROM subqueries, a CTE per reference.
  "SELECT id, v FROM va ORDER BY v",
  "SELECT * FROM vw ORDER BY v",
  "SELECT * FROM vw",
  "SELECT * FROM vu ORDER BY v",
  "SELECT * FROM vu",
  "SELECT a.id, b.id FROM va AS a JOIN va AS b ON a.v = b.v AND a.id < b.id",
  "SELECT group_concat(id) FROM vw ORDER BY 1",
  "SELECT * FROM vbad ORDER BY v",
  "SELECT max(id), min(v) FROM vbad ORDER BY 1",
  "WITH c AS (SELECT id, v FROM t ORDER BY id DESC) SELECT id, v FROM c ORDER BY v",
  "WITH c AS (SELECT id, v FROM t ORDER BY id DESC) SELECT id, (SELECT group_concat(id) FROM c) FROM c ORDER BY v",
  "WITH c AS (SELECT id, v FROM t ORDER BY id DESC) SELECT a.id, b.id FROM c AS a, c AS b WHERE a.id = b.id",
  "WITH c AS (SELECT id, v FROM t ORDER BY id DESC) SELECT id FROM c UNION ALL SELECT group_concat(id) FROM c",
  "WITH c AS (SELECT id, v FROM t ORDER BY id DESC) SELECT group_concat(id) FROM c UNION ALL SELECT id FROM (SELECT id FROM c ORDER BY v)",
  "WITH c AS (SELECT id, v FROM t ORDER BY id DESC) SELECT * FROM (SELECT id, v FROM c) ORDER BY v",
  // A CTE form no reference reads is not computed, nor are its errors
  // raised; an inner binding of the name, recursive or not, hides its forms.
  "WITH c AS (SELECT id, v FROM t ORDER BY abs(-9223372036854775808)) SELECT id, v FROM c ORDER BY v",
  "WITH c AS (SELECT id FROM t ORDER BY abs(-9223372036854775808)) SELECT EXISTS (SELECT 1 FROM c)",
  "WITH c AS (SELECT id FROM t ORDER BY abs(-9223372036854775808)) SELECT 0 UNION SELECT id FROM c",
  "WITH c AS (SELECT id FROM t ORDER BY abs(-9223372036854775808)) SELECT (SELECT count(*) FROM c, (SELECT 1)), id FROM c ORDER BY id",
  "WITH c AS (SELECT v FROM (SELECT v FROM t ORDER BY abs(-9223372036854775808)) ORDER BY v) SELECT (SELECT group_concat(v) FROM c)",
  "WITH c AS (SELECT id FROM t ORDER BY id DESC) SELECT id, (WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT c.n + 1 FROM c JOIN t ON t.id = 1 WHERE c.n < 3) SELECT group_concat(n) FROM c) FROM c ORDER BY id",
  "WITH c AS (SELECT id FROM t ORDER BY id DESC) SELECT id, (WITH c AS (SELECT v AS id FROM t WHERE v > 1 ORDER BY id) SELECT group_concat(id) FROM c, (SELECT 1)) FROM c ORDER BY id",
  // 0xffffffffffffffff is -1, but still a LIMIT.
  "SELECT id, v FROM (SELECT id, v FROM t ORDER BY id DESC LIMIT 0xffffffffffffffff) ORDER BY v",
  // A plain FROM subquery or view SQLite flattens hands its FROM item to the
  // select it joins; DISTINCT, an aggregate or an ORDER BY under one stops it.
  "SELECT * FROM (SELECT * FROM (SELECT id, v FROM t ORDER BY id DESC)) ORDER BY v",
  "SELECT * FROM (SELECT * FROM (SELECT id, v FROM t ORDER BY id DESC) ORDER BY v DESC) ORDER BY v > 5",
  "SELECT * FROM vb ORDER BY v",
  "SELECT * FROM vc ORDER BY v",
  "SELECT * FROM (SELECT * FROM va WHERE v > 1) ORDER BY v",
  "SELECT * FROM (SELECT * FROM va, (SELECT 1)) ORDER BY v",
  "SELECT count(*), group_concat(id) FROM (SELECT * FROM va)",
  "SELECT max(id), group_concat(id) FROM (SELECT * FROM va) GROUP BY v ORDER BY v",
  "SELECT id, v, row_number() OVER () FROM (SELECT * FROM va) ORDER BY v",
  "SELECT * FROM (SELECT 1 AS k) AS b LEFT JOIN (SELECT * FROM va) AS a ORDER BY v",
  "SELECT DISTINCT a.id FROM t AS a LEFT JOIN (SELECT * FROM va) AS b ON a.v = b.v",
  "SELECT * FROM (SELECT * FROM va ORDER BY v) ORDER BY v > 5",
  "SELECT DISTINCT * FROM (SELECT * FROM va) ORDER BY v",
  // A compound arm under an ORDER BY, or below UNION, drops it; EXISTS and
  // the arms under it discard the ORDER BY of a FROM item they flatten.
  "SELECT 0 AS a, 0 AS b UNION ALL SELECT id, v FROM (SELECT id, v FROM t ORDER BY id DESC) ORDER BY 2",
  "SELECT 0 UNION SELECT id FROM (SELECT DISTINCT id FROM t ORDER BY abs(-9223372036854775808))",
  "SELECT id FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808)) INTERSECT SELECT 1",
  "SELECT 0 UNION SELECT group_concat(id) FROM (SELECT id FROM t ORDER BY id DESC)",
  "SELECT EXISTS (SELECT 1 FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808)))",
  "SELECT EXISTS (SELECT 1 FROM (SELECT * FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808))))",
  "SELECT EXISTS (SELECT 1 UNION ALL SELECT 1 FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808)))",
  // INSERT SELECT assigns rowids in the order it reads.
  "INSERT INTO u SELECT s.id FROM (SELECT id FROM t ORDER BY id DESC) AS s, (SELECT 1)",
  "SELECT rowid, x FROM u",
  "DELETE FROM u",
  "INSERT INTO u SELECT id FROM (SELECT id FROM t ORDER BY id DESC)",
  "SELECT rowid, x FROM u",
  "DELETE FROM u",
  "INSERT INTO u SELECT id FROM (SELECT id, v FROM t ORDER BY id DESC) ORDER BY v",
  "SELECT rowid, x FROM u",
  "DELETE FROM u",
];

// A FROM item SQLite keeps the ORDER BY of evaluates it, so it fails here.
const kept = [
  "SELECT id, v FROM (SELECT id, v FROM t ORDER BY abs(-9223372036854775808))",
  "SELECT total(id) FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808)) ORDER BY 1",
  "SELECT id, v FROM (SELECT id, v FROM t ORDER BY abs(-9223372036854775808) LIMIT -1) ORDER BY v",
  "SELECT id, v FROM (SELECT id, v FROM t ORDER BY abs(-9223372036854775808) LIMIT 0xffffffffffffffff) ORDER BY v",
  "SELECT * FROM (SELECT v, sum(id) AS c FROM t GROUP BY v ORDER BY abs(-9223372036854775808)) ORDER BY c > 100",
  "SELECT 0 UNION ALL SELECT id FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808))",
  "SELECT EXISTS (SELECT 1 FROM (SELECT DISTINCT id FROM t ORDER BY abs(-9223372036854775808)))",
  "SELECT 1 IN (SELECT 1 FROM (SELECT id FROM t ORDER BY abs(-9223372036854775808)))",
  "SELECT * FROM vbad",
  "WITH c AS (SELECT id FROM t ORDER BY abs(-9223372036854775808)) SELECT (SELECT group_concat(id) FROM c), id FROM c ORDER BY id",
  "UPDATE t SET w = s.id FROM (SELECT id, v FROM t ORDER BY abs(-9223372036854775808)) AS s WHERE s.id = t.id",
];

test("GROUP BY group order matches SQLite on six paths", async () => {
  await compareSixQueries(groups, schema, seed);
});

test("FROM subquery, view and CTE ORDER BY match SQLite on six paths", async () => {
  await compareSixQueries(subqueries, schema, seed);
});

test("an ORDER BY SQLite keeps fails as in SQLite", () => {
  const native = new NodeDatabase(":memory:"),
    moon = new MoonDatabase();
  try {
    for (const q of [...schema, ...seed]) {
      native.raw.exec(q);
      moon.run(q);
    }
    for (const sql of kept) {
      assert.throws(() => nativeValues(native, sql), /integer overflow/, sql);
      assert.throws(() => moon.values(sql), /integer overflow/, sql);
    }
    assert.deepEqual(moon.values("SELECT w FROM t ORDER BY id"), nativeValues(native, "SELECT w FROM t ORDER BY id"));
  } finally {
    native.close();
  }
});

test("GROUP BY and subquery ORDER BY: SQLite 3.53.4 and 3.54.1 agree on every query", async () => {
  const sqlite = await sqlite3InitModule();
  const native = new NodeDatabase(":memory:"),
    official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  try {
    for (const q of [...schema, ...seed]) {
      native.raw.exec(q);
      official.raw.exec(q);
    }
    for (const sql of [...groups, ...subqueries]) assert.deepEqual(official.values(sql), nativeValues(native, sql), sql);
    // exec without a callback steps only the first row; values reads them all.
    for (const sql of kept) assert.throws(() => official.values(sql), /integer overflow/, sql);
  } finally {
    native.close();
    official.raw.close();
  }
});
