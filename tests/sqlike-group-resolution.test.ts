import { test } from "node:test";
import assert from "node:assert/strict";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";
import * as full from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { openSql } from "../src/sqlike-runtime.ts";

// Result names as SQLite 3.53.4 and 3.54.1 resolve them (resolveSelectStep):
// a GROUP BY term that is an integer names a result column, under COLLATE,
// with the term's outermost COLLATE kept; an unqualified name in WHERE, ON,
// GROUP BY or HAVING that no FROM column has is the result column of that AS
// name. Aggregate output compares GROUP BY terms without their COLLATE and
// with columns resolved, and a subquery of it reads the group's first row,
// accepted here when it reads only GROUP BY columns of the aggregate SELECT.
// An aggregate in a subquery whose arguments read columns of an enclosing
// SELECT and of no SELECT between is an aggregate of that SELECT
// (sqlite3ReferencesSrcList), and a name in a subquery of WHERE, ON, GROUP BY
// or HAVING that no FROM clause between has reads the enclosing SELECT's AS
// name (lookupName).
// Compared on plain SQL (JS / Wasm), portable AOT (JS / Wasm) and binary
// defined (JS / Wasm).
const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY, g TEXT COLLATE NOCASE, v, w)",
  "CREATE TABLE m(id INTEGER PRIMARY KEY, x)",
  "CREATE TABLE r(id INTEGER PRIMARY KEY, s TEXT COLLATE RTRIM, n INTEGER)",
  "CREATE TABLE u(x)",
  "CREATE VIEW gv AS SELECT g AS k, count(*) AS c FROM t GROUP BY 1",
  "CREATE VIEW av AS SELECT v * 10 AS k, id FROM t WHERE k > 15",
  "CREATE VIEW vv AS SELECT id, v FROM t",
  'CREATE TABLE f("true", n)',
  "CREATE TABLE l(k, a)",
  "CREATE TABLE q(k, b)",
  // Each view reads the one before by an AS name in WHERE.
  "CREATE VIEW c1 AS SELECT v AS v, id FROM t WHERE v > 0",
  "CREATE VIEW c2 AS SELECT v AS v, id FROM c1 WHERE v > 0",
  "CREATE VIEW c3 AS SELECT v AS v, id FROM c2 WHERE v > 0",
  "CREATE VIEW c4 AS SELECT v AS v, count(*) AS n FROM c3 GROUP BY 1",
  "CREATE VIEW ov AS SELECT (SELECT sum(t.w)) AS s, count(*) AS n FROM t",
  "CREATE VIEW kv AS SELECT v AS k, id FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k)",
  "CREATE TABLE log(x)",
  "CREATE TRIGGER tr AFTER INSERT ON log BEGIN INSERT INTO u SELECT (SELECT sum(t.w) + NEW.x) FROM t; INSERT INTO u SELECT v AS k FROM t WHERE (SELECT k) = NEW.x; END",
];
const seed = [
  "INSERT INTO t VALUES(1,'b',2,NULL),(2,'a',1,30),(3,'B',2,10),(4,'c',NULL,20),(5,'a',1,10),(6,'b',3,NULL),(7,'A',2,20),(8,'c',1,30),(9,NULL,3,10)",
  "INSERT INTO m VALUES(1,'b'),(2,2),(3,x'00'),(4,1.5),(5,NULL),(6,'A'),(7,2.0),(8,'a'),(9,-1)",
  "INSERT INTO r VALUES(1,'x ',2),(2,'x',1),(3,'y',2),(4,'x  ',NULL),(5,NULL,1),(6,'y ',3)",
  "INSERT INTO f VALUES(1,1),(2,2),(1,3)",
  "INSERT INTO l VALUES(1,'x'),(2,'y'),(NULL,'z'),(1,'w')",
  "INSERT INTO q VALUES(1,'p'),(3,'q'),(NULL,'r')",
];

const numbers = [
  "SELECT g, count(*) FROM t GROUP BY 1",
  "SELECT count(*), g FROM t GROUP BY 2",
  "SELECT g, v, count(*) FROM t GROUP BY 2, 1",
  "SELECT g, count(*) FROM t GROUP BY 1, 1",
  "SELECT g, count(*) FROM t GROUP BY +1",
  "SELECT g, count(*) FROM t GROUP BY (1)",
  "SELECT g, count(*) FROM t GROUP BY 0x1",
  "SELECT lower(g), count(*) FROM t GROUP BY 1",
  "SELECT v + 1, count(*) FROM t GROUP BY 1",
  "SELECT g COLLATE BINARY, count(*) FROM t GROUP BY 1",
  "SELECT g, count(*) FROM t GROUP BY 1 COLLATE BINARY",
  "SELECT g, count(*) FROM t GROUP BY 1 COLLATE NOCASE COLLATE BINARY",
  "SELECT s, count(*) FROM r GROUP BY 1",
  "SELECT s, count(*) FROM r GROUP BY 1 COLLATE BINARY",
  // A copied integer is a constant, not a column number again.
  "SELECT 5, count(*) FROM t GROUP BY 1",
  "SELECT 2 AS k, count(*) FROM t GROUP BY k",
  "SELECT (SELECT 1), count(*) FROM t GROUP BY 1",
  // Not column numbers: one group of every row.
  "SELECT 1.0, count(*) FROM t GROUP BY 1.0",
  "SELECT count(*) FROM t GROUP BY '1'",
  "SELECT count(*) FROM t GROUP BY 1 + 0",
  "SELECT count(*) FROM t GROUP BY 4294967297",
  // With the rest of the SELECT.
  "SELECT g, count(*) FROM t GROUP BY 1 HAVING count(*) > 1",
  "SELECT g, count(*) FROM t GROUP BY 1 HAVING g > 'a'",
  "SELECT g, count(*) FROM t GROUP BY 1 ORDER BY 1 DESC",
  "SELECT g, count(*) AS c FROM t GROUP BY 1 ORDER BY c DESC",
  "SELECT g, v, count(*) FROM t GROUP BY 1, 2 ORDER BY 2 DESC, 1",
  "SELECT g, group_concat(id) FROM t GROUP BY 1",
  "SELECT DISTINCT g, count(*) FROM t GROUP BY 1",
  "SELECT g, count(*) FROM t GROUP BY 1 LIMIT 2 OFFSET 1",
  "SELECT g, row_number() OVER (ORDER BY count(*)), count(*) FROM t GROUP BY 1",
  "SELECT v, max(id) FROM t GROUP BY 1",
  "SELECT t.g, m.x, count(*) FROM t JOIN m ON m.id = t.id GROUP BY 1, 2",
  "SELECT g, count(*) FROM t GROUP BY 1 UNION ALL SELECT x, 1 FROM m GROUP BY 1",
  "SELECT * FROM (SELECT g, count(*) AS n FROM t GROUP BY 1) WHERE n > 1",
  "WITH c AS (SELECT g, count(*) AS n FROM t GROUP BY 1) SELECT * FROM c ORDER BY n, g",
  "SELECT * FROM gv",
  "SELECT k, c FROM gv WHERE c > 1",
  "SELECT v, count(*) FROM t WHERE v IN (SELECT id FROM m GROUP BY 1) GROUP BY 1",
  "SELECT (SELECT g FROM t GROUP BY 1 ORDER BY 1 LIMIT 1)",
  "INSERT INTO u SELECT g FROM t GROUP BY 1",
  "SELECT rowid, x FROM u",
  "DELETE FROM u",
];

const aliases = [
  "SELECT g AS k, count(*) FROM t GROUP BY k",
  "SELECT g AS k, count(*) FROM t GROUP BY K",
  'SELECT g AS "my k", count(*) FROM t GROUP BY "my k"',
  "SELECT g AS k, count(*) FROM t GROUP BY [k]",
  "SELECT g AS k, count(*) FROM t GROUP BY `k`",
  "SELECT lower(g) AS k, count(*) FROM t GROUP BY k",
  "SELECT v + 1 AS k, sum(w) FROM t GROUP BY k HAVING sum(w) > 30",
  "SELECT g AS k, count(*) FROM t GROUP BY k COLLATE BINARY",
  "SELECT g AS k, count(*) FROM t GROUP BY k ORDER BY k DESC",
  "SELECT g, v AS k, count(*) FROM t GROUP BY k, 1 ORDER BY 1, 2",
  "SELECT g AS k, count(*) AS n FROM t GROUP BY k HAVING n > 1 ORDER BY n DESC, k",
  "SELECT g AS k, count(*) FROM t WHERE k <> 'c' GROUP BY k",
  // A FROM column of the name comes first.
  "SELECT count(*) AS id FROM t GROUP BY id",
  "SELECT 1 AS v, count(*) FROM t GROUP BY v",
  "SELECT v AS id FROM t WHERE id > 5",
  "SELECT v AS rowid FROM t WHERE rowid = 2",
  "SELECT v AS oid FROM vv WHERE oid = 2",
  // WHERE, ON and HAVING read AS names too.
  "SELECT v AS k FROM t WHERE k > 1",
  "SELECT v AS K FROM t WHERE k > 1",
  "SELECT v * 10 AS k FROM t WHERE k > 15 ORDER BY id",
  "SELECT v AS k FROM t WHERE k IN (1, 2) ORDER BY id",
  "SELECT v AS k FROM t WHERE k BETWEEN 1 AND 2 ORDER BY id",
  "SELECT v AS k FROM t WHERE CASE WHEN k > 1 THEN 1 ELSE 0 END ORDER BY id",
  "SELECT v AS k FROM t WHERE k IN (SELECT id FROM m) ORDER BY id",
  "SELECT v AS k FROM t WHERE k = (SELECT max(v) FROM t)",
  "SELECT (SELECT max(x) FROM m) AS k FROM t WHERE k = 'b' LIMIT 1",
  "SELECT id AS k FROM t WHERE k = 3",
  "SELECT id AS k, v FROM t WHERE k IN (2, 3, 5) ORDER BY id",
  "SELECT v AS k, id FROM t WHERE k > 1 AND k < 3 ORDER BY id",
  "SELECT DISTINCT v AS k FROM t WHERE k > 1",
  "SELECT v AS k, count(*) FROM t WHERE k > 1 GROUP BY k HAVING k < 3",
  "SELECT v AS k FROM t WHERE k > 1 UNION SELECT 9",
  "SELECT 9 UNION SELECT v AS k FROM t WHERE k > 1",
  "SELECT v AS k FROM t JOIN m ON m.id = k ORDER BY t.id",
  "SELECT v AS k FROM t LEFT JOIN m ON m.id = k ORDER BY t.id",
  "SELECT m.x AS k FROM t JOIN m ON t.id = k",
  "SELECT t.id AS k, m.x FROM t LEFT JOIN m ON m.id = k + 5 ORDER BY k",
  "SELECT count(*) AS c FROM t GROUP BY v HAVING c > 1",
  "SELECT v, count(*) AS c FROM t GROUP BY v HAVING c > 1 AND v > 1",
  // A correlated subquery's own AS name comes before an outer column.
  "SELECT (SELECT m.x AS v FROM m WHERE v = m.id) FROM t",
  "SELECT (SELECT m.x AS zz FROM m WHERE zz = 'b') FROM t LIMIT 2",
  "WITH c AS (SELECT v AS k FROM t WHERE k > 1) SELECT count(*) FROM c",
  "SELECT * FROM av ORDER BY id",
  "INSERT INTO u SELECT v AS k FROM t WHERE k = 3",
  "SELECT rowid, x FROM u",
  "DELETE FROM u WHERE x IN (SELECT v AS k FROM t WHERE k = 3)",
  "SELECT count(*) FROM u",
  // TRUE and FALSE name a FROM column first, then an AS name, and are literals
  // only when neither exists; a bare ORDER BY term reads the AS name first.
  'SELECT 0 AS "true" WHERE true',
  'SELECT v AS "true", w FROM t WHERE true > 1 ORDER BY id',
  'SELECT v AS "true" FROM t ORDER BY true DESC, id',
  'SELECT v AS "false", count(*) FROM t GROUP BY false',
  'SELECT v FROM t WHERE EXISTS (SELECT 1 WHERE true) ORDER BY id',
  'SELECT n AS "true" FROM f ORDER BY true DESC',
  'SELECT n AS "true", count(*) FROM f GROUP BY n ORDER BY true COLLATE BINARY DESC',
  // An ORDER BY AS name under COLLATE is still the AS name.
  "SELECT count(*) AS c FROM t ORDER BY c COLLATE BINARY",
  "SELECT g AS k, count(*) AS c FROM t GROUP BY g ORDER BY c COLLATE BINARY, k",
  // LIMIT and OFFSET see no AS name of an enclosing query.
  'SELECT 1 AS "true" WHERE EXISTS (SELECT 1 LIMIT (SELECT true))',
  'SELECT n FROM f WHERE EXISTS (SELECT 1 LIMIT 1 OFFSET (SELECT true))',
  "SELECT * FROM c4",
  "SELECT v, id FROM c3 WHERE v > 1 ORDER BY id",
];

const keys = [
  "SELECT g, count(*) FROM t GROUP BY g COLLATE BINARY",
  "SELECT g, count(*) FROM t GROUP BY g COLLATE NOCASE",
  "SELECT g COLLATE NOCASE, count(*) FROM t GROUP BY g COLLATE BINARY",
  "SELECT g, count(*) FROM t GROUP BY (g COLLATE BINARY)",
  "SELECT x, count(*) FROM m GROUP BY x COLLATE NOCASE",
  "SELECT s, count(*) FROM r GROUP BY s COLLATE BINARY",
  "SELECT g, count(*) FROM t GROUP BY g COLLATE RTRIM HAVING g > 'a'",
  "SELECT t.g, count(*) FROM t GROUP BY g",
  "SELECT g, count(*) FROM t GROUP BY t.g",
  "SELECT a.g, count(*) FROM t AS a GROUP BY g",
  "SELECT g, count(*) FROM t GROUP BY g COLLATE BINARY ORDER BY g DESC",
];

const subqueries = [
  "SELECT g, (SELECT count(*) FROM m WHERE m.x = t.g) FROM t GROUP BY g",
  "SELECT g, (SELECT count(*) FROM m WHERE t.g = m.x) FROM t GROUP BY g",
  "SELECT g, (SELECT t.g = 'A') FROM t GROUP BY g",
  "SELECT g, (SELECT t.g) FROM t GROUP BY g",
  "SELECT g, (SELECT count(*) FROM m WHERE m.x = g) FROM t GROUP BY g",
  "SELECT g, (SELECT count(*) FROM m WHERE m.x = t.g) FROM t GROUP BY g COLLATE BINARY",
  "SELECT g, (SELECT count(*) FROM m WHERE m.x = t.g) FROM t GROUP BY 1",
  "SELECT g AS k, (SELECT count(*) FROM m WHERE m.x = t.g) AS n FROM t GROUP BY k HAVING n > 0",
  "SELECT s, (SELECT count(*) FROM r AS q WHERE q.s = r.s) FROM r GROUP BY s",
  "SELECT n, (SELECT typeof(r.n)) FROM r GROUP BY n",
  "SELECT v, (SELECT m.x FROM m WHERE m.id = t.v) FROM t GROUP BY v",
  "SELECT v, (SELECT count(*) FROM m WHERE m.id < t.v) FROM t GROUP BY v",
  "SELECT v, EXISTS (SELECT 1 FROM m WHERE m.id = v) FROM t GROUP BY v",
  "SELECT v, v IN (SELECT id FROM m) FROM t GROUP BY v",
  "SELECT v, (SELECT 1) FROM t GROUP BY v",
  "SELECT count(*), (SELECT max(x) FROM m) FROM t",
  "SELECT v, count(*) FROM t GROUP BY v HAVING (SELECT m.x FROM m WHERE m.id = v) IS NOT NULL",
  "SELECT v, count(*) FROM t GROUP BY v ORDER BY (SELECT m.x FROM m WHERE m.id = v)",
  "SELECT v, (SELECT count(*) FROM m WHERE m.id = t.v) AS c FROM t GROUP BY v ORDER BY c, v",
  "SELECT v, (SELECT (SELECT t.v + m.id) FROM m WHERE m.id = 1) FROM t GROUP BY v",
  "SELECT v, (SELECT count(*) FROM (SELECT t.v AS z) WHERE z > 1) FROM t GROUP BY v",
  "SELECT v, (SELECT count(*) FROM m WHERE m.id = t.v AND m.id IN (SELECT t.v)) FROM t GROUP BY v",
  // A column of an enclosing query is one value for every group.
  "SELECT v, (SELECT count(*) + t.v FROM m) FROM t GROUP BY v",
  "SELECT (SELECT count(*) + t.v FROM m) FROM t",
  "SELECT g, (SELECT group_concat(x) FROM m WHERE m.x > t.g) FROM t GROUP BY g",
  "SELECT g, count(*), (SELECT count(*) FROM m WHERE m.x = t.g) FROM t WHERE id > 2 GROUP BY g",
  "SELECT g, (SELECT count(*) FROM m WHERE m.x = t.g) FROM t JOIN m AS q ON q.id = t.id GROUP BY g",
  "SELECT g, (SELECT count(*) FROM m WHERE m.x = t.g) FROM (SELECT * FROM t) AS t GROUP BY g",
  "SELECT g, max(v), (SELECT count(*) FROM m) FROM t GROUP BY g COLLATE BINARY",
  // ORDER BY reads AS names after the FROM columns, in its subqueries too.
  "SELECT v AS k FROM t GROUP BY v ORDER BY (SELECT k) DESC",
  "SELECT v AS k FROM t GROUP BY v ORDER BY k + 1 DESC",
  "SELECT v AS k FROM t GROUP BY v ORDER BY -k",
  "SELECT v + 1 AS k FROM t GROUP BY v ORDER BY (SELECT k) DESC",
  "SELECT v AS k FROM t GROUP BY v ORDER BY (SELECT (SELECT k)) DESC",
  "SELECT v AS k, count(*) FROM t GROUP BY v ORDER BY (SELECT m.x FROM m WHERE m.id = k), v",
  "SELECT v AS k, count(*) AS c FROM t GROUP BY v ORDER BY c + k DESC, v",
  "SELECT v + 1 AS v FROM t GROUP BY v ORDER BY (SELECT v) DESC",
  // A column named TRUE, and USING columns, as GROUP BY keys.
  "SELECT true, (SELECT true), count(*) FROM f GROUP BY true",
  'SELECT true, count(*) FROM f GROUP BY f."true"',
  'SELECT f."true", count(*) FROM f GROUP BY true',
  "SELECT (SELECT count(*) + true FROM m) FROM f",
  "SELECT k, (SELECT k), (SELECT l.k), count(*) FROM l JOIN q USING(k) GROUP BY k",
  "SELECT k, (SELECT l.k), count(*) FROM l LEFT JOIN q USING(k) GROUP BY k",
  "SELECT (SELECT k), (SELECT l.k), count(*) FROM l FULL JOIN q USING(k) GROUP BY k, l.k",
  "INSERT INTO u SELECT (SELECT count(*) FROM m WHERE m.x = t.g) FROM t GROUP BY g",
  "SELECT rowid, x FROM u",
  "DELETE FROM u",
];

// An aggregate in a subquery that reads columns of an enclosing SELECT and
// none of a SELECT between is that SELECT's: one in a result column makes it
// aggregate; one in HAVING or ORDER BY counts when it aggregates.
const outerAggregates = [
  "SELECT (SELECT sum(t.w)) FROM t",
  "SELECT (SELECT max(t.v) FROM m) FROM t",
  "SELECT (SELECT max(t.v) FROM u) FROM t",
  "SELECT (SELECT sum(t.w) FROM m WHERE m.id > 100) FROM t",
  "SELECT v, (SELECT sum(t.v) FROM m) FROM t GROUP BY v",
  "SELECT v, (SELECT (SELECT sum(t.v))) FROM t GROUP BY v",
  // A subquery of the argument reads no column of the subquery's own FROM.
  "SELECT (SELECT sum(t.w + (SELECT 0))) FROM t",
  "SELECT (SELECT sum(true)) FROM f",
  "SELECT (SELECT count(*) + sum(t.w) FROM m) FROM t",
  "SELECT (SELECT count(t.id)) FROM t WHERE v > 1",
  "SELECT (SELECT sum(t.w)) FROM t WHERE 0",
  "SELECT (SELECT sum(t.w)) FROM t WHERE v = 2",
  "SELECT (SELECT sum(t.w)) FROM t GROUP BY g",
  "SELECT (SELECT sum(t.w) + t.id) FROM t GROUP BY id HAVING id < 3",
  "SELECT g, (SELECT sum(t.w)) FROM t GROUP BY g HAVING (SELECT count(t.id)) > 1",
  "SELECT v, (SELECT sum(t.w)) FROM t GROUP BY v HAVING (SELECT sum(t.w)) > 20",
  "SELECT g, (SELECT sum(t.w) FROM m WHERE m.id = 1) AS s FROM t GROUP BY g HAVING s > 10 ORDER BY s DESC, g",
  "SELECT (SELECT sum(t.w)) AS s, count(*) FROM t GROUP BY v ORDER BY s, 2",
  "SELECT v, (SELECT count(*) FROM m WHERE m.id < (SELECT count(t.id))) FROM t GROUP BY v",
  "SELECT count(*), (SELECT sum(t.w)) FROM t",
  "SELECT (SELECT avg(t.v) FROM m) + count(*) FROM t",
  "SELECT (SELECT total(t.v)), (SELECT count(*) FROM m) FROM t",
  "SELECT (SELECT min(t.v) + max(t.w)) FROM t",
  // Arguments that read the subquery's own FROM, and windows, stay there.
  "SELECT (SELECT sum(m.x + t.v) FROM m) FROM t",
  "SELECT (SELECT sum(x) FROM m) FROM t",
  "SELECT (SELECT sum(t.w) OVER ()) FROM t",
  // The innermost SELECT whose FROM the arguments read gets it.
  "SELECT (SELECT sum(a.v) FROM t AS b) FROM t AS a",
  "SELECT (SELECT (SELECT sum(a.v) FROM t AS c) FROM t AS b) FROM t AS a",
  "SELECT (SELECT (SELECT sum(b.v)) FROM t AS b) FROM t AS a",
  "SELECT (SELECT (SELECT sum(b.v) + count(*)) FROM t AS b WHERE b.id < a.id) FROM t AS a",
  "SELECT (SELECT sum(t.v) FROM t AS z) FROM t",
  "SELECT (SELECT sum(v)) FROM t",
  "SELECT (SELECT sum(v) FROM m) FROM t",
  // FILTER, DISTINCT, ORDER BY and other aggregate functions.
  "SELECT (SELECT sum(t.w) FILTER (WHERE t.v > 1)) FROM t",
  "SELECT (SELECT count(DISTINCT t.v)) FROM t",
  "SELECT (SELECT group_concat(t.g) FROM m) FROM t",
  "SELECT (SELECT json_group_array(t.id)) FROM t",
  "SELECT (SELECT string_agg(t.g, ',')) FROM t",
  "SELECT (SELECT group_concat(t.id ORDER BY t.id DESC)) FROM t",
  // EXISTS, IN, compound arms, CTEs, FROM subqueries and views.
  "SELECT EXISTS (SELECT sum(t.w)) FROM t",
  "SELECT 2 IN (SELECT max(t.v)) FROM t",
  "SELECT (SELECT sum(t.w) UNION ALL SELECT 1) FROM t",
  "SELECT (SELECT 1 UNION ALL SELECT sum(t.w)) FROM t",
  "SELECT (WITH c AS (SELECT 1) SELECT sum(t.w) FROM c) FROM t",
  "SELECT (SELECT sum(t.w) FROM (SELECT 1)) FROM t",
  "SELECT (SELECT sum(t.w) FROM m GROUP BY m.x) FROM t",
  "WITH c AS (SELECT (SELECT sum(t.w)) AS s FROM t) SELECT * FROM c",
  "SELECT * FROM (SELECT (SELECT sum(t.w)) AS s FROM t)",
  "SELECT * FROM ov",
  "SELECT s + n FROM ov WHERE (SELECT n) > 1",
  "SELECT v AS k FROM t WHERE (SELECT k) = 2 UNION ALL SELECT (SELECT sum(t.w)) FROM t",
  // WHERE, LIMIT, DISTINCT and ORDER BY of the subquery and of the SELECT.
  "SELECT (SELECT m.x FROM m WHERE m.id = (SELECT max(t.v))) FROM t",
  "SELECT (SELECT max(t.v) WHERE 0) FROM t",
  "SELECT (SELECT max(t.v) LIMIT 0) FROM t",
  "SELECT (SELECT 1 ORDER BY sum(t.w)) FROM t",
  "SELECT DISTINCT (SELECT max(t.v)) FROM t",
  "SELECT (SELECT sum(t.w)) AS s FROM t ORDER BY s",
  "SELECT (SELECT sum(t.w)) FROM t LIMIT 0",
  "SELECT (SELECT sum(t.w)) FROM t LIMIT 1 OFFSET 1",
  "SELECT (SELECT max(t.v)) FROM t, m",
  "SELECT (SELECT max(t.v) + max(m.id)) FROM t, m",
  "SELECT (SELECT max(t.v)) FROM t LEFT JOIN m ON m.id = t.id + 100",
  // A single MIN / MAX given to the SELECT picks its representative row.
  "SELECT g, (SELECT max(t.v)) FROM t GROUP BY g ORDER BY 2, 1",
  "SELECT v FROM t GROUP BY v HAVING (SELECT max(t.w)) > 20",
  "SELECT v FROM t GROUP BY v ORDER BY (SELECT max(t.w))",
  // A subquery's own MIN / MAX picks its row; an enclosing one read by AS
  // name is a value of that SELECT.
  "SELECT max(t.v) AS s FROM t HAVING (SELECT m.x || s || max(m.id) FROM m WHERE m.id < 3) = '232'",
  "SELECT max(t.v) AS s FROM t HAVING (SELECT m.x || s || min(m.id) FROM m WHERE m.id < 3) = 'b31'",
  // An aggregate of a CTE body stays there, however deep.
  "SELECT (WITH c AS (SELECT (WITH c AS (SELECT (WITH c AS (SELECT sum(t.w) AS a FROM t) SELECT a FROM c) AS a) SELECT a FROM c) AS a) SELECT a FROM c) AS a",
  "INSERT INTO u SELECT (SELECT sum(t.w)) FROM t",
  "SELECT rowid, x FROM u",
  "INSERT INTO log VALUES (3)",
  "SELECT rowid, x FROM u",
  "UPDATE u SET x = (SELECT (SELECT sum(t.w)) FROM t) WHERE x = 3",
  "SELECT rowid, x FROM u",
  "DELETE FROM u",
];

// A name in a subquery of WHERE, ON, GROUP BY or HAVING that no FROM clause
// between has is the enclosing SELECT's AS name: a copy of that result
// column, resolved where the result column stands.
const subqueryNames = [
  "SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k)",
  "SELECT v AS k FROM t WHERE (SELECT k) = 1",
  "SELECT v AS k FROM t WHERE id IN (SELECT k)",
  "SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k) ORDER BY k DESC, id",
  "SELECT v AS k FROM t WHERE (SELECT count(*) FROM m WHERE m.id <= k) > 2",
  "SELECT v AS k FROM t WHERE (SELECT k FROM m WHERE m.id = 1) = 2",
  "SELECT v AS k FROM t WHERE (SELECT k + 1 FROM m LIMIT 1) > 2",
  "SELECT v AS k FROM t WHERE (SELECT 1 FROM m WHERE m.id = k LIMIT 1) IS NULL",
  "SELECT v AS k FROM t WHERE (SELECT max(m.id) FROM m WHERE m.id < k) > 1",
  "SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k AND m.id = t.v)",
  "SELECT v AS k FROM t AS a WHERE EXISTS (SELECT 1 FROM t AS b WHERE b.id = k + a.id)",
  "SELECT a.v AS k FROM t AS a, t AS b WHERE b.id = a.id AND EXISTS (SELECT 1 FROM m WHERE m.id = k)",
  "SELECT v + 1 AS k FROM t WHERE EXISTS (SELECT 1 FROM vv WHERE vv.id = k)",
  "SELECT v + 1 AS k, id FROM t WHERE EXISTS (SELECT 1 FROM vv WHERE vv.v = k - 1 AND vv.id = 2)",
  'SELECT v AS "true" FROM t WHERE EXISTS (SELECT 1 WHERE true = 2)',
  // Two levels deep, through a FROM between that lacks the name.
  "SELECT v AS k, w FROM t WHERE (SELECT (SELECT k)) = 1",
  "SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = (SELECT k))",
  "SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE EXISTS (SELECT 1 FROM u WHERE u.x = k) OR m.id = k)",
  // A FROM column between, or the subquery's own, comes first.
  "SELECT v AS x FROM t WHERE EXISTS (SELECT 1 FROM m WHERE x = 'b')",
  "SELECT v AS v FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = v)",
  "SELECT w AS v FROM t WHERE EXISTS (SELECT 1 WHERE v = 2)",
  "SELECT v AS id FROM t WHERE EXISTS (SELECT 1 WHERE id = 2)",
  // The AS name hides a FROM column further out.
  "SELECT (SELECT m.x AS v FROM m WHERE EXISTS (SELECT 1 FROM u WHERE u.x = v)) FROM t",
  // ORDER BY, GROUP BY and compound arms of the subquery.
  "SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m ORDER BY k)",
  "SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m GROUP BY k)",
  "SELECT v AS k FROM t WHERE EXISTS (SELECT 1 UNION ALL SELECT k WHERE k = 2)",
  "SELECT v AS k FROM t WHERE 2 = (SELECT k UNION ALL SELECT 7)",
  // ON and HAVING, aggregate result columns included.
  "SELECT t.v AS k, m.x FROM t JOIN m ON m.id = (SELECT k)",
  "SELECT t.v AS k, m.x FROM t LEFT JOIN m ON m.id = (SELECT k + 6)",
  "SELECT g AS k, count(*) FROM t GROUP BY g HAVING EXISTS (SELECT 1 FROM m WHERE m.x = k)",
  "SELECT g AS k, count(*) FROM t GROUP BY g HAVING (SELECT count(*) FROM m WHERE m.x = k) > 0",
  "SELECT v AS k, sum(w) FROM t GROUP BY v HAVING (SELECT k) > 1",
  "SELECT v AS k, count(*) FROM t GROUP BY v HAVING (SELECT count(*) FROM m WHERE m.id < k) > 1",
  "SELECT v + 0 AS k, count(*) FROM t GROUP BY v HAVING EXISTS (SELECT 1 FROM m WHERE m.id = k)",
  "SELECT g, count(*) AS c FROM t GROUP BY g HAVING EXISTS (SELECT 1 FROM m WHERE m.id = c)",
  "SELECT g, count(*) AS c FROM t GROUP BY g HAVING (SELECT c) > 1",
  "SELECT g, sum(w) AS s FROM t GROUP BY g HAVING EXISTS (SELECT 1 FROM m WHERE m.id < s / 10)",
  "SELECT max(v) AS k, g FROM t GROUP BY g HAVING (SELECT k) > 2",
  "SELECT g, max(v) + w AS c FROM t GROUP BY g HAVING (SELECT c) > 1",
  // ORDER BY subqueries read the result row's value of the column.
  "SELECT count(*) AS c, g FROM t GROUP BY g ORDER BY (SELECT c), g",
  "SELECT v AS k, max(w) FROM t GROUP BY v ORDER BY (SELECT k)",
  "SELECT w AS v FROM t ORDER BY (SELECT v), id",
  "SELECT w AS k, v FROM t ORDER BY (SELECT k + v), id",
  // A copy that holds a subquery resolves it where the result column stands.
  "SELECT (SELECT max(x) FROM m) AS k FROM t WHERE (SELECT k) IS NOT NULL",
  "SELECT (SELECT x FROM m WHERE m.id = t.id) AS k, id FROM t WHERE EXISTS (SELECT 1 FROM m AS z WHERE z.x = k)",
  "SELECT (SELECT (SELECT v) AS v WHERE v = 2) FROM t",
  // A copy keeps its collation, affinity and JSON subtype.
  "SELECT g AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.x = k)",
  "SELECT g AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE k = m.x)",
  "SELECT g COLLATE BINARY AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.x = k)",
  "SELECT g AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.x = k COLLATE BINARY)",
  "SELECT t.v AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k COLLATE NOCASE)",
  "SELECT g AS k FROM t WHERE (SELECT k) = 'a'",
  "SELECT g AS k FROM t WHERE (SELECT k) IN (SELECT x FROM m)",
  "SELECT g AS k FROM t WHERE (SELECT 1 FROM m WHERE m.x IN (k))",
  "SELECT upper(g) AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.x = k)",
  "SELECT CAST(v AS TEXT) AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.x = k)",
  "SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.x = k)",
  "SELECT v AS k FROM t WHERE (SELECT 1 WHERE (k, 1) = (2, 1))",
  "SELECT json_array(v) AS k FROM t WHERE (SELECT json_array(k)) LIKE '%[[%'",
  // NULLIF compares under its first operand's collation, read through a copy,
  // CAST or unary +.
  "SELECT g AS k FROM t WHERE (SELECT nullif(k, 'A')) IS NULL",
  "SELECT g AS k FROM t WHERE (SELECT nullif('A', k)) IS NULL",
  "SELECT g AS k, count(*) FROM t GROUP BY g HAVING (SELECT nullif(k, 'A')) IS NULL",
  "SELECT nullif(CAST(g AS TEXT), 'A'), nullif(+g, 'A'), nullif(g || '', 'A') FROM t",
  // A row value field that copies a column compares under its collation.
  "SELECT g AS k FROM t WHERE (SELECT (k, 1) = ('A', 1))",
  "SELECT g AS k FROM t WHERE (SELECT (k, 1) IN (SELECT 'A', 1))",
  "SELECT g AS k FROM t WHERE (SELECT (k, 1) = ('A' COLLATE BINARY, 1))",
  // A copy is computed only where it is read.
  "SELECT abs(-9223372036854775807 - v) AS k FROM t WHERE EXISTS (SELECT 1 FROM u WHERE u.x = k)",
  "SELECT * FROM kv ORDER BY id",
  "SELECT (SELECT sum(kv.k) FROM m WHERE m.id = 1) FROM kv",
  "INSERT INTO u SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k)",
  "SELECT rowid, x FROM u",
  "SELECT v AS id FROM t WHERE EXISTS (SELECT 1 FROM u WHERE u.x = id)",
  "DELETE FROM u WHERE x IN (SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k AND k > 1))",
  "SELECT rowid, x FROM u",
  "DELETE FROM u",
];

// SQLite rejects these too; SQLike rejects them with the same message.
const failures: [string, RegExp][] = [
  ["SELECT g, count(*) FROM t GROUP BY 3", /^1st GROUP BY term out of range - should be between 1 and 2$/],
  ["SELECT g, count(*) FROM t GROUP BY 0", /^1st GROUP BY term out of range - should be between 1 and 2$/],
  ["SELECT g, count(*) FROM t GROUP BY -1", /^1st GROUP BY term out of range - should be between 1 and 2$/],
  ["SELECT g, count(*) FROM t GROUP BY g, 65536", /^2nd GROUP BY term out of range - should be between 1 and 2$/],
  ["SELECT g, count(*) FROM t GROUP BY 5, 0", /^2nd GROUP BY term out of range - should be between 1 and 2$/],
  ["SELECT * FROM t GROUP BY 5", /^1st GROUP BY term out of range - should be between 1 and 4$/],
  ["SELECT g, count(*) FROM t GROUP BY 2", /^aggregate functions are not allowed in the GROUP BY clause$/],
  ["SELECT count(*) AS c FROM t GROUP BY c", /^aggregate functions are not allowed in the GROUP BY clause$/],
  ["SELECT count(*) FROM t GROUP BY count(*)", /^aggregate functions are not allowed in the GROUP BY clause$/],
  ["SELECT g, row_number() OVER () FROM t GROUP BY 2", /^misuse of window function row_number\(\)$/],
  ["SELECT count(*) FROM t GROUP BY row_number() OVER ()", /^misuse of window function row_number\(\)$/],
  ["SELECT row_number() OVER () AS r FROM t WHERE r > 1", /^misuse of aliased window function r$/],
  ["SELECT row_number() OVER () AS r, count(*) FROM t GROUP BY v HAVING r > 0", /^misuse of aliased window function r$/],
  ["SELECT row_number() OVER () AS r, count(*) FROM t GROUP BY r", /^misuse of aliased window function r$/],
  // GROUP BY terms resolve in turn, aggregates allowed until the last; one
  // out of 1..65535 stops them.
  ["SELECT row_number() OVER () AS r FROM t GROUP BY 0, r", /^1st GROUP BY term out of range - should be between 1 and 1$/],
  // Errors come in SQLite's order of terms and clauses.
  ["SELECT row_number() OVER () AS r FROM t GROUP BY nosuch, r", /^no such column: nosuch$/],
  ["SELECT row_number() OVER () AS r FROM t GROUP BY r, nosuch", /^misuse of aliased window function r$/],
  ["SELECT row_number() OVER () AS r, count(*) FROM t WHERE nosuch GROUP BY v HAVING r > 0", /^misuse of aliased window function r$/],
  ["SELECT row_number() OVER () AS r, count(*) FROM t WHERE nosuch GROUP BY r", /^no such column: nosuch$/],
  ["SELECT row_number() OVER () AS r, count(*) FROM t JOIN t AS b ON r GROUP BY nosuch", /^misuse of aliased window function r$/],
  ["SELECT 1 AS k WHERE EXISTS (SELECT 1 LIMIT (SELECT k))", /^no such column: k$/],
  // ON is resolved as a WHERE term, after WHERE's own.
  ["SELECT nosuch0 FROM t JOIN m ON nosuch1", /^no such column: nosuch0$/],
  ["SELECT count(*) FROM t JOIN m ON nosuch1 WHERE nosuch2", /^no such column: nosuch2$/],
  ["SELECT count(*) FROM t JOIN m ON nosuch1 GROUP BY v HAVING nosuch2", /^no such column: nosuch2$/],
  ["SELECT count(*) FROM t JOIN m ON nosuch1 ORDER BY nosuch2", /^no such column: nosuch1$/],
  ["SELECT row_number() OVER () AS r FROM t JOIN m ON r WHERE nosuch", /^no such column: nosuch$/],
  ["SELECT row_number() OVER () AS r FROM t JOIN m ON nosuch WHERE r", /^misuse of aliased window function r$/],
  ["SELECT row_number() OVER () AS r FROM t JOIN m ON nosuch JOIN u ON r", /^no such column: nosuch$/],
  ["SELECT row_number() OVER () AS r FROM t JOIN m ON r JOIN u ON nosuch", /^misuse of aliased window function r$/],
  ["SELECT count(*) FROM t GROUP BY row_number() OVER (), 0", /^misuse of window function row_number\(\)$/],
  ["SELECT v FROM t GROUP BY count(*), 0", /^2nd GROUP BY term out of range - should be between 1 and 1$/],
  ["SELECT v FROM t GROUP BY count(*), 5", /^2nd GROUP BY term out of range - should be between 1 and 1$/],
  ["SELECT v FROM t GROUP BY count(*), row_number() OVER ()", /^misuse of window function row_number\(\)$/],
  ["SELECT v FROM t GROUP BY count(nosuch)", /^no such column: nosuch$/],
  ["SELECT v FROM t GROUP BY count(*), nosuch", /^no such column: nosuch$/],
  // Names SQLite resolves before the GROUP BY number fail first.
  ["SELECT nosuch, count(*) FROM t GROUP BY 5", /^no such column: nosuch$/],
  ["SELECT g, count(*) FROM t WHERE nosuch GROUP BY 5", /^no such column: nosuch$/],
  ["SELECT g, count(*) FROM t GROUP BY 5 HAVING nosuch", /^no such column: nosuch$/],
  ["SELECT g, count(*) FROM t GROUP BY 5 ORDER BY nosuch", /^no such column: nosuch$/],
  ["SELECT g, count(*) FROM t GROUP BY nosuch, 5", /^no such column: nosuch$/],
  ["SELECT g, count(*) FROM t GROUP BY 5, nosuch", /^no such column: nosuch$/],
  ["SELECT g, count(*) FROM t GROUP BY 5 ORDER BY 7", /^1st ORDER BY term out of range - should be between 1 and 2$/],
  // AS names are not qualified, nor read by result columns.
  ["SELECT v AS k FROM t WHERE t.k > 1", /^no such column: t\.k$/],
  ["SELECT g AS k, count(*) FROM t GROUP BY t.k", /^no such column: t\.k$/],
  ["SELECT v AS k, k + 1 FROM t", /^no such column: k$/],
  ["SELECT v AS k, (SELECT count(*) FROM m WHERE m.id = k) FROM t GROUP BY v", /^no such column: k$/],
  ["SELECT v AS k FROM t WHERE EXISTS (SELECT k FROM m LIMIT k)", /^no such column: k$/],
  // An aggregate given to a SELECT where none may stand fails as SQLite codes
  // it; HAVING on a SELECT that does not aggregate fails first.
  ["SELECT v FROM t WHERE (SELECT sum(t.w)) > 0", /^misuse of aggregate: sum\(\)$/],
  ["SELECT * FROM t WHERE id = (SELECT max(t.id))", /^misuse of aggregate: max\(\)$/],
  ["SELECT v FROM t JOIN m ON (SELECT count(t.id)) > 0", /^misuse of aggregate: count\(\)$/],
  ["SELECT v FROM t ORDER BY (SELECT sum(t.w))", /^misuse of aggregate: sum\(\)$/],
  ["SELECT count(*) FROM t GROUP BY (SELECT sum(t.w))", /^aggregate functions are not allowed in the GROUP BY clause$/],
  ["SELECT sum((SELECT max(t.v))) FROM t", /^misuse of aggregate: max\(\)$/],
  ["SELECT (SELECT sum(t.w)), row_number() OVER () FROM t", /^misuse of aggregate: sum\(\)$/],
  ["SELECT g, count(*) AS c FROM t WHERE (SELECT c) > 1 GROUP BY g", /^misuse of aggregate: count\(\)$/],
  ["SELECT g, count(*) AS c FROM t WHERE (SELECT c + 1) > 1 GROUP BY g", /^misuse of aggregate: count\(\)$/],
  ["SELECT g, count(*) AS c FROM t WHERE (SELECT 1 FROM m WHERE m.id = c) GROUP BY g", /^misuse of aggregate: count\(\)$/],
  ["SELECT g, count(*) AS c FROM t JOIN m ON (SELECT c) GROUP BY g", /^misuse of aggregate: count\(\)$/],
  ["SELECT count(*) AS c FROM t GROUP BY (SELECT c)", /^misuse of aggregate: count\(\)$/],
  ["SELECT count(*) AS c, g FROM t GROUP BY g, (SELECT c)", /^misuse of aggregate: count\(\)$/],
  ["SELECT row_number() OVER () AS r FROM t WHERE (SELECT r) > 1", /^misuse of aliased window function r$/],
  ["SELECT row_number() OVER () AS r, count(*) FROM t GROUP BY v HAVING EXISTS (SELECT r)", /^misuse of aliased window function r$/],
  // A copy is computed where it is read, with its errors.
  ["SELECT abs(-9223372036854775807 - v) AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k)", /^integer overflow$/],
];

// SQLite accepts these; SQLike rejects them before running and leaves the
// database as it was.
const rejected: [string, RegExp][] = [
  // An EXISTS never computes its result columns, so SQLite does not report
  // the aggregate or AS name copy it gives to a SELECT where none may stand.
  ["SELECT 1 FROM t WHERE EXISTS (SELECT sum(t.w))", /^unsupported SQL: outer aggregate in subquery$/],
  ["SELECT g, count(*) AS c FROM t WHERE EXISTS (SELECT c) GROUP BY g", /^unsupported SQL: result alias in subquery: c$/],
  // FROM subqueries and CTEs that read an AS name further out.
  ["SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM (SELECT k AS z))", /^unsupported SQL: result alias in subquery: k$/],
  ["SELECT v AS k FROM t WHERE EXISTS (WITH c AS (SELECT k AS z) SELECT 1 FROM c WHERE z = 2)", /^unsupported SQL: result alias in subquery: k$/],
  // An aggregate whose argument reads an AS name.
  ["SELECT g AS k, count(*) FROM t GROUP BY g HAVING (SELECT sum(k) FROM m) > 1", /^unsupported SQL: outer aggregate in subquery$/],
  // An aggregate whose argument holds a CTE, a compound or a table function.
  ["SELECT (SELECT sum(t.w + (WITH c AS (SELECT 1) SELECT 0 FROM c))) FROM t", /^unsupported SQL: outer aggregate in subquery$/],
  ["SELECT (SELECT sum(t.w + (SELECT 0 UNION ALL SELECT 1))) FROM t", /^unsupported SQL: outer aggregate in subquery$/],
  ["SELECT (SELECT sum(t.w + (SELECT count(*) FROM json_each('[1]')))) FROM t", /^unsupported SQL: outer aggregate in subquery$/],
  // An aggregate of a CTE body or FROM subquery that reads an enclosing row.
  ["SELECT (WITH c AS (SELECT sum(t.w) AS s) SELECT s FROM c) FROM t", /^unsupported SQL: outer aggregate in subquery$/],
  ["SELECT (SELECT s FROM (SELECT sum(t.w) AS s)) FROM t", /^unsupported SQL: outer aggregate in subquery$/],
  // An aggregate in a subquery's GROUP BY that SQLite gives an enclosing SELECT.
  ["SELECT (SELECT count(*) FROM m GROUP BY max(t.w)) FROM t", /^aggregate functions are not allowed in the GROUP BY clause$/],
  // Bare columns and subqueries that read them, as before.
  ["SELECT v, (SELECT sum(t.w)) FROM t", /^unsupported SQL: bare column in aggregate output$/],
  ["SELECT v, max(w) FROM t GROUP BY v ORDER BY (SELECT max(t.id))", /^unsupported SQL: bare column in aggregate output$/],
  ["SELECT v AS k, count(*) FROM t GROUP BY (SELECT k)", /^unsupported SQL: bare column in aggregate output$/],
  ["SELECT g, count(*) + v AS c FROM t GROUP BY g HAVING (SELECT c) > 1", /^unsupported SQL: bare column in aggregate output$/],
  ["SELECT g, (SELECT max(t.v) FROM m WHERE m.x = t.g) FROM t GROUP BY g", /^unsupported SQL: subquery in aggregate output$/],
  ["SELECT g, sum(w) AS s FROM t GROUP BY g HAVING (SELECT s + v) > 0", /^unsupported SQL: subquery in aggregate output$/],
  ["SELECT v, (SELECT m.x FROM m WHERE m.id = t.w) FROM t GROUP BY v", /^unsupported SQL: subquery in aggregate output$/],
  ["SELECT count(*), (SELECT t.v) FROM t", /^unsupported SQL: subquery in aggregate output$/],
  ["SELECT g, max(v), (SELECT m.x FROM m WHERE m.id = t.v) FROM t GROUP BY g", /^unsupported SQL: subquery in aggregate output$/],
  ["SELECT g, min(v), (SELECT t.g) FROM t GROUP BY g", /^unsupported SQL: subquery in aggregate output$/],
  ["SELECT lower(g), (SELECT count(*) FROM m WHERE m.x = lower(t.g)) FROM t GROUP BY lower(g)", /^unsupported SQL: subquery in aggregate output$/],
  ["SELECT * FROM t GROUP BY 3", /^unsupported SQL: bare column in aggregate output$/],
  // After a FULL JOIN a USING column's bare and qualified names differ.
  ["SELECT (SELECT k), count(*) FROM l FULL JOIN q USING(k) GROUP BY l.k", /^unsupported SQL: subquery in aggregate output$/],
  ["SELECT (SELECT l.k), count(*) FROM l FULL JOIN q USING(k) GROUP BY k", /^unsupported SQL: subquery in aggregate output$/],
  ["SELECT g AS k, count(*) FROM t GROUP BY 'k'", /^unsupported SQL: bare column in aggregate output$/],
  ["SELECT g, count(*) FROM t GROUP BY lower(g)", /^unsupported SQL: bare column in aggregate output$/],
  ["SELECT g, count(*) FROM t GROUP BY 1 + 0", /^unsupported SQL: bare column in aggregate output$/],
  ["INSERT INTO u SELECT (SELECT t.w) FROM t GROUP BY v", /^unsupported SQL: subquery in aggregate output$/],
  ["INSERT INTO u SELECT v, (SELECT sum(t.w)) FROM t", /^unsupported SQL: bare column in aggregate output$/],
];

function open() {
  const native = new NodeDatabase(":memory:"),
    moon = new MoonDatabase();
  for (const q of [...schema, ...seed]) {
    native.raw.exec(q);
    moon.run(q);
  }
  return { native, moon };
}

test("GROUP BY column numbers match SQLite on six paths", async () => {
  await compareSixQueries(numbers, schema, seed);
});

test("AS names in WHERE, ON, GROUP BY and HAVING match SQLite on six paths", async () => {
  await compareSixQueries(aliases, schema, seed);
});

test("GROUP BY keys under COLLATE and qualified names match SQLite on six paths", async () => {
  await compareSixQueries(keys, schema, seed);
});

test("subqueries of aggregate output match SQLite on six paths", async () => {
  await compareSixQueries(subqueries, schema, seed);
});

test("aggregates SQLite gives an enclosing SELECT match SQLite on six paths", async () => {
  await compareSixQueries(outerAggregates, schema, seed);
});

test("AS names read by subqueries match SQLite on six paths", async () => {
  await compareSixQueries(subqueryNames, schema, seed);
});

test("a cached statement resolves its result names once and reads them again", () => {
  // A prepared plan keeps the resolved SELECT for its next runs; resolving a
  // resolved one would read a copied integer as a column number.
  const native = new NodeDatabase(":memory:");
  const db = openSql(full, undefined, { statementCache: { capacity: 64 } });
  try {
    for (const q of [...schema, ...seed]) {
      native.raw.exec(q);
      db.run(q);
    }
    const queries = [...numbers, ...aliases, ...keys, ...subqueries, ...outerAggregates, ...subqueryNames];
    assert.ok(queries.length > 64, "the list outgrows the cache");
    for (let round = 0; round < 2; round++) {
      // The list evicts each entry before its next round, so each statement
      // runs twice in a row: the second run reads the plan the first cached.
      for (const sql of queries)
        for (const run of [1, 2])
          assert.deepEqual(db.values(sql), nativeValues(native, sql), `${sql} (round ${round + 1}, run ${run})`);
      // A schema change makes every cached statement prepare again. An index
      // on t would change the order of some rows (an index order SQLike does
      // not follow), so the change is a new table.
      if (round === 0) {
        native.raw.exec("CREATE TABLE z(a)");
        db.run("CREATE TABLE z(a)");
      }
    }
  } finally {
    db.close();
    native.close();
  }
});
test("GROUP BY and AS name errors fail as in SQLite", () => {
  const { native, moon } = open();
  try {
    for (const [sql, message] of failures) {
      assert.throws(() => nativeValues(native, sql), (e: Error) => message.test(e.message.replace(/^SQLITE_ERROR: sqlite3 result code \d+: /, "")), sql);
      assert.throws(() => moon.values(sql), (e: Error) => message.test(e.message), sql);
    }
  } finally {
    native.close();
  }
});

test("forms SQLike does not resolve are rejected before any change", () => {
  const { native, moon } = open();
  try {
    for (const [sql, message] of rejected) {
      const write = /^\s*INSERT\b/i.test(sql);
      if (!write) assert.doesNotThrow(() => nativeValues(native, sql), sql);
      assert.throws(() => moon.values(sql), (e: Error) => message.test(e.message), sql);
    }
    const state = "SELECT (SELECT count(*) FROM u), (SELECT group_concat(w) FROM t), (SELECT count(*) FROM m)";
    assert.deepEqual(moon.values(state), nativeValues(native, state));
  } finally {
    native.close();
  }
});

test("GROUP BY resolution: SQLite 3.53.4 and 3.54.1 agree on every query", async () => {
  const sqlite = await sqlite3InitModule();
  const native = new NodeDatabase(":memory:"),
    official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  try {
    for (const q of [...schema, ...seed]) {
      native.raw.exec(q);
      official.raw.exec(q);
    }
    for (const sql of [...numbers, ...aliases, ...keys, ...subqueries, ...outerAggregates, ...subqueryNames]) assert.deepEqual(official.values(sql), nativeValues(native, sql), sql);
    for (const [sql, message] of failures) assert.throws(() => official.values(sql), (e: Error) => message.test(e.message.replace(/^SQLITE_ERROR: sqlite3 result code \d+: /, "")), sql);
    for (const [sql] of rejected.filter(([sql]) => !/^\s*INSERT\b/i.test(sql))) assert.deepEqual(official.values(sql), nativeValues(native, sql), sql);
  } finally {
    native.close();
    official.raw.close();
  }
});
