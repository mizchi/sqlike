import { test } from "node:test";
import assert from "node:assert/strict";
import { NodeDatabase } from "../adapters/node-database.ts";
import { describeCatalog } from "../scripts/describe-catalog.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { sixPaths } from "./compatibility/six-paths.ts";
import type { Value } from "../src/contract.ts";
import type {
  CatalogDescription,
  DescribeTypes,
  DescribedQuery,
  StorageClass,
} from "../src/describe-contract.ts";

// describeCatalog infers each query's parameter and result column types from
// the DDL. `declared` trusts declared column types; `sound` assumes only what
// SQLite enforces. Each mode is checked for precision (golden types), for the
// column origins sqlite3_column_table_name / column_name / decltype report,
// and for soundness: every value native SQLite (and, for `declared`, the six
// SQLike paths) returns has a described storage class, or is null where the
// column is described nullable, on empty and seeded tables.
const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY, n INT NOT NULL, s TEXT, d DATETIME, b BOOLEAN, x, r REAL, z BLOB, m NUMERIC)",
  "CREATE TABLE u(id INTEGER PRIMARY KEY, t_id INTEGER, v REAL NOT NULL, w TEXT NOT NULL DEFAULT '')",
  "CREATE TABLE st(a INTEGER PRIMARY KEY, b TEXT NOT NULL, c ANY, k TEXT, f REAL) STRICT",
  "CREATE TABLE wr(k TEXT PRIMARY KEY, v INTEGER) WITHOUT ROWID",
  "CREATE TABLE g(a INTEGER, b INTEGER GENERATED ALWAYS AS (a * 2) VIRTUAL, c TEXT AS (a || 'x'))",
  "CREATE VIEW v AS SELECT id, s AS label, n + 1 AS m FROM t",
  'CREATE TABLE tf("true" TEXT, "false" INT NOT NULL)',
];

// Rows whose values conform to the declared types.
const conforming = [
  "INSERT INTO t VALUES(1,3,'a','2024-01-02 03:04:05',1,'x',1.5,x'00ff',10),(2,-2,NULL,1700000000,0,7,2,NULL,2.5),(3,0,'b',2460000.5,NULL,NULL,NULL,x'',NULL),(4,5,'',NULL,1,x'01',-0.5,x'61',0)",
  "INSERT INTO u VALUES(1,1,1.0,'p'),(2,1,2.5,''),(3,3,-1,'q'),(4,NULL,0,'r'),(5,9,4,'a')",
  "INSERT INTO st VALUES(1,'x',1,'k',1.0),(2,'y','t',NULL,NULL),(3,'',x'00',NULL,2.5),(4,'z',NULL,'m',-3),(5,'w',1.5,'n',0)",
  "INSERT INTO wr VALUES('a',1),('b',NULL),('c',-7)",
  "INSERT INTO g(a) VALUES(1),(NULL),(-4)",
  "INSERT INTO tf VALUES('a',1),(NULL,0)",
];

// Every storage class, extreme integers and numeric-looking text in every
// column that is not STRICT, for `sound`.
const adversarialValues = [
  "9223372036854775807",
  "-9223372036854775808",
  "0",
  "1",
  "-1",
  "1.5",
  "-0.0",
  "1e308",
  "'abc'",
  "'12'",
  "'1.5'",
  "''",
  "' 7'",
  "x'00'",
  "x''",
  "'2024-01-01'",
  // Infinities make NaN, which SQLite reads as NULL: inf - inf, inf * 0.
  "1e999",
  "-1e999",
  "'1e999'",
];
const rotate = (i: number, j: number) =>
  adversarialValues[(i + j * 3) % adversarialValues.length];
const adversarial = [
  `INSERT INTO t VALUES${adversarialValues.map((_, i) => `(${i + 1},${Array.from({ length: 8 }, (_, j) => rotate(i, j)).join(",")})`).join(",")}`,
  "INSERT INTO t VALUES(100,0,NULL,NULL,NULL,NULL,NULL,NULL,NULL)",
  `INSERT INTO u VALUES${adversarialValues.map((_, i) => `(${i + 1},${rotate(i, 1)},${rotate(i, 2)},${rotate(i, 3)})`).join(",")}`,
  "INSERT INTO u VALUES(100,NULL,0,'')",
  "INSERT INTO st VALUES(1,'x',9223372036854775807,'k',1e308),(2,'y','t',NULL,NULL),(3,'',x'00',NULL,-0.0),(4,'z',NULL,'m',-9223372036854775808),(5,'w',1.5,'',0)",
  `INSERT INTO wr VALUES${adversarialValues.map((_, i) => `('k${i}',${rotate(i, 0)})`).join(",")},('n',NULL)`,
  `INSERT INTO g(a) VALUES${adversarialValues.map((_, i) => `(${rotate(i, 0)})`).join(",")},(NULL)`,
  `INSERT INTO tf VALUES${adversarialValues.map((_, i) => `(${rotate(i, 1)},${rotate(i, 2)})`).join(",")},(NULL,0)`,
];

const reads = [
  "SELECT id, n, s, d, b, x, r, z, m, rowid, _rowid_, oid FROM t",
  "SELECT * FROM v",
  "SELECT t.*, u.* FROM t LEFT JOIN u ON u.t_id = t.id",
  "SELECT t.id, t.s, u.v FROM u RIGHT JOIN t ON u.t_id = t.id",
  "SELECT t.id, t.n, u.id, u.w FROM t FULL JOIN u ON u.t_id = t.id",
  "SELECT id, n, v FROM t JOIN u USING (id)",
  "SELECT id, n, v FROM t LEFT JOIN u USING (id)",
  "SELECT id, n, v FROM t RIGHT JOIN u USING (id)",
  "SELECT id, n, v FROM t FULL JOIN u USING (id)",
  "SELECT * FROM t NATURAL JOIN u",
  "SELECT a.id, b.s FROM t AS a CROSS JOIN t AS b",
  "SELECT count(*), count(s), sum(n), total(n), avg(n), min(s), max(r), group_concat(s), sum(r), sum(x), sum(m), avg(x), min(x), max(z), string_agg(s, ',') FROM t",
  "SELECT n, sum(n), max(s), count(*) FROM t GROUP BY n",
  "SELECT b, sum(r), avg(r), sum(DISTINCT n) FROM t GROUP BY b HAVING count(*) > 0",
  "SELECT json_group_array(s), json_group_object(coalesce(s, ''), n) FROM t",
  "SELECT max(n) FROM t WHERE 0",
  "SELECT count(*) FROM t GROUP BY n",
  "SELECT id, max(n) FROM t",
  "SELECT row_number() OVER w, rank() OVER w, dense_rank() OVER w, ntile(2) OVER w, percent_rank() OVER w, cume_dist() OVER w, lag(s) OVER w, lead(s, 1, 'z') OVER w, first_value(s) OVER w, last_value(r) OVER w, nth_value(n, 2) OVER w, sum(n) OVER w, count(*) OVER w, avg(r) OVER w FROM t WINDOW w AS (ORDER BY id)",
  "SELECT sum(n) OVER (ORDER BY id ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING), max(s) OVER (ORDER BY id ROWS BETWEEN 2 PRECEDING AND 1 PRECEDING), count(*) OVER (ORDER BY id ROWS 1 PRECEDING EXCLUDE CURRENT ROW), min(n) OVER (ORDER BY id ROWS 1 PRECEDING EXCLUDE CURRENT ROW) FROM t",
  "SELECT n + 1, n - r, n * 2, n / 2, n % 3, r / 0, n / 0, -n, +s, ~n, n << 1, n >> 1, n & 3, n | 4 FROM t",
  "SELECT s || 'x', s || n, n = 1, s IS NULL, s IS NOT NULL, n BETWEEN 0 AND 2, s LIKE 'a%', s GLOB 'a*', n IN (1, 2), s IN (SELECT w FROM u), EXISTS (SELECT 1 FROM u), NOT b, b AND n, b OR n, s IS 'a' FROM t",
  "SELECT CASE WHEN n > 0 THEN 'p' WHEN n < 0 THEN 1 END, CASE n WHEN 3 THEN r ELSE 0 END, CASE WHEN b THEN z ELSE s END FROM t",
  "SELECT CAST(n AS TEXT), CAST(s AS INTEGER), CAST(r AS REAL), CAST(x AS BLOB), CAST(m AS NUMERIC), CAST(s AS NUMERIC), CAST(d AS INT) FROM t",
  "SELECT abs(n), abs(x) FROM t",
  "SELECT abs(r) FROM t",
  "SELECT length(s), length(z), lower(s), upper(s), trim(s), ltrim(s, 'a'), rtrim(s), substr(s, 2), substr(z, 1, 1), substring(s, 1, 2), replace(s, 'a', 'b'), instr(s, 'a'), hex(z), quote(s), typeof(x), unicode(s), char(65, 66) FROM t",
  "SELECT coalesce(s, n), ifnull(s, 'x'), nullif(n, 3), iif(b, s, n), round(r), round(r, 1), sign(n), printf('%d', n), format('%s', s), concat(s, n), concat_ws('-', s, n), likely(n), unlikely(s), octet_length(s), unhex(hex(s)), changes(), last_insert_rowid() FROM t",
  "SELECT ceil(r), floor(r), trunc(r), ceil(n), floor(x), trunc(m), ceil(s), floor(z), max(n, r), min(s, n), max(x, z), sign(r), round(n), round(x, 2) FROM t",
  "SELECT date(d), time(d), datetime(d), julianday(d), unixepoch(d), strftime('%Y', d), unixepoch(d, 'subsec'), date('now') IS NOT NULL FROM t",
  "SELECT json(json_quote(s)), json_array(n, s), json_object('a', n), json_quote(s) FROM t",
  "SELECT json_extract('{\"a\":1}', '$.a'), json_type('[1]'), json_valid(s), json_array_length('[1,2]'), '{\"a\":[1]}' -> '$.a', '{\"a\":2}' ->> '$.a' FROM t",
  'SELECT key, value, type, atom, id, parent, fullkey, path FROM json_each(\'[1,"a",null,1.5,{"b":2}]\')',
  'SELECT key, value, type, atom, id, parent, fullkey, path FROM json_tree(\'{"a":[1,{"b":null}]}\')',
  "SELECT (SELECT count(*) FROM u WHERE u.t_id = t.id), (SELECT v FROM u WHERE u.t_id = t.id LIMIT 1), (SELECT max(v) FROM u), (SELECT w FROM u ORDER BY id) FROM t",
  "SELECT (SELECT sum(n) FROM t WHERE n > 100), (SELECT 1), (SELECT count(*) FROM t)",
  // Aggregates of the enclosing SELECT and AS names read by subqueries.
  "SELECT (SELECT max(t.n)), (SELECT count(t.s) FROM u), (SELECT total(t.r) FROM u WHERE u.id > 100) FROM t",
  "SELECT n, (SELECT sum(t.n) FROM u WHERE u.id = 1) FROM t GROUP BY n",
  "SELECT s AS k, n FROM t WHERE EXISTS (SELECT 1 FROM u WHERE u.w = k)",
  "SELECT s, count(*) AS c FROM t GROUP BY s HAVING (SELECT c) > 0",
  "SELECT * FROM (SELECT id, s FROM t WHERE n > 0) AS q",
  "WITH q AS (SELECT id, s, n * 2 AS k FROM t) SELECT * FROM q",
  "WITH RECURSIVE c(x, y) AS (SELECT 1, 'a' UNION ALL SELECT x + 1, y || 'b' FROM c WHERE x < 4) SELECT x, y FROM c",
  "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x / 2.0 FROM c WHERE x > 0.1) SELECT x FROM c",
  "SELECT id, s FROM t UNION SELECT v, w FROM u",
  "SELECT n FROM t INTERSECT SELECT t_id FROM u",
  "SELECT s FROM t EXCEPT SELECT w FROM u",
  "SELECT 1 UNION ALL SELECT 'a' UNION ALL SELECT NULL",
  "VALUES (1, 'a'), (2.5, NULL)",
  "SELECT * FROM (VALUES (1, 'a'), (2, x'00'))",
  "SELECT a, b, c, k, f, a + f, typeof(c), rowid FROM st",
  "SELECT k, v FROM wr",
  "SELECT a, b, c FROM g",
  "SELECT type, name, tbl_name, sql FROM sqlite_schema",
  "SELECT s FROM t ORDER BY s LIMIT 2 OFFSET 1",
  "SELECT DISTINCT b FROM t",
  'SELECT true, false, true + 0, "true", (SELECT true) FROM tf',
  "SELECT v - v, v * 0, v + v, v / v, v * 2, v - 1, v * id, -v, v + 1e999, v * 1e999, v % 0.5, id % 0.5, id % 2.0, id % -1.5 FROM u",
  "SELECT total(v), sum(v), avg(v), sum(w), total(w), total(id) FROM u",
  "SELECT (v + 0) * 0, (1e999 + 0) * 0, (1e999 + 0) * 2, -(-1e999) - 1e999, abs(-1e999) - 1e999, (SELECT 1e999) * 0 FROM u",
  "SELECT total(CASE WHEN id > 2 THEN 1e999 ELSE -1e999 END), sum(CASE WHEN id > 2 THEN 1e999 ELSE -1e999 END), avg(id + 1e999 - 1e999) FROM u",
  "SELECT sum(CASE WHEN id > 2 THEN 1e999 ELSE -1e999 END) OVER (), total(v) OVER () FROM u",
  "SELECT k FROM (SELECT id AS k FROM t) FULL JOIN (SELECT t_id AS k FROM u) USING (k)",
  "SELECT iif(b, 1, n > 0, 'x'), iif(b, 1, n > 0, 'x', 2.5), iif(b, s), iif(b, s, z) FROM t",
];
const writes = [
  "UPDATE t SET s = s || 'x' WHERE id = 1 RETURNING id, s, n + 1",
  "DELETE FROM u WHERE id = 2 RETURNING *",
  "INSERT INTO u(t_id, v) VALUES (2, 3) RETURNING id, w, v",
  "INSERT INTO st(b) VALUES ('q') RETURNING *",
];

function catalog(sqls: string[], types: DescribeTypes = "declared") {
  return describeCatalog(
    { schema, queries: sqls.map((sql, i) => ({ name: `q${i}`, sql })) },
    { types },
  );
}
function described(d: CatalogDescription) {
  return d.queries.map((q) => {
    assert.ok(!("error" in q), `${q.name}: ${"error" in q ? q.error : ""}`);
    return q as DescribedQuery;
  });
}

function classOf(value: Value): StorageClass | null {
  if (value === null) return null;
  if (typeof value === "bigint") return "integer";
  if (typeof value === "number") return "real";
  if (typeof value === "string") return "text";
  if (value instanceof Uint8Array) return "blob";
  throw Error(`unexpected value ${String(value)}`);
}
function mismatches(q: DescribedQuery, rows: Value[][], label: string) {
  const out: string[] = [];
  for (const row of rows) {
    if (row.length !== q.columns.length)
      out.push(
        `${label}: ${row.length} values for ${q.columns.length} columns`,
      );
    row.forEach((value, i) => {
      const c = q.columns[i];
      const k = classOf(value);
      if (!c) return;
      if (k === null ? !c.nullable : !c.types.includes(k))
        out.push(
          `${label}: ${c.name} returned ${k ?? "null"}, described ${c.tsType}`,
        );
    });
  }
  return [...new Set(out)];
}

function nativeDatabase(seed: string[]) {
  const db = new NodeDatabase(":memory:", false);
  for (const sql of [...schema, ...seed]) db.raw.exec(sql);
  return db;
}
function nativeMismatches(
  queries: DescribedQuery[],
  sqls: string[],
  seed: string[],
  label: string,
  write = false,
) {
  const db = nativeDatabase(seed);
  const out: string[] = [];
  try {
    for (const [i, sql] of sqls.entries()) {
      if (write) db.raw.exec("SAVEPOINT w");
      let rows: Value[][];
      try {
        rows = nativeValues(db, sql);
      } catch (error) {
        // Integer overflow in abs() or sum(), or a BLOB in JSON, is an
        // error, not a value; only adversarial data may raise them.
        if (label !== "adversarial")
          throw Error(`${label} ${sql}: ${String(error)}`);
        continue;
      } finally {
        if (write) db.raw.exec("ROLLBACK TO w; RELEASE w");
      }
      out.push(...mismatches(queries[i]!, rows, `${label} ${sql}`));
    }
  } finally {
    db.close();
  }
  return out;
}

test("declared types: result columns and parameters", () => {
  const sqls = [
    "SELECT id, n, s, d, b, x, r, z, m FROM t",
    "SELECT t.id, u.v, u.id FROM t LEFT JOIN u ON u.t_id = t.id",
    "SELECT count(*), sum(n), avg(n), max(s), group_concat(s), total(r) FROM t",
    "SELECT n, count(*), sum(n), max(s) FROM t GROUP BY n",
    "SELECT (SELECT count(*) FROM u WHERE u.t_id = t.id), (SELECT v FROM u LIMIT 1) FROM t",
    "SELECT n + 1, n / 2, n * 1.5, s || 'x', length(s), coalesce(s, 'none'), CAST(n AS TEXT), n = 1, hex(z), typeof(x) FROM t",
    "SELECT id FROM t WHERE id = ? AND s = :name AND n IN (?, ?) LIMIT ?",
    "INSERT INTO t(n, s) VALUES (?, ?) RETURNING id, n, s",
    "UPDATE u SET v = @v WHERE id = $id RETURNING w",
    "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) SELECT x FROM c",
    "SELECT a, b, c, k, f FROM st",
    "SELECT k, v FROM wr",
    "SELECT row_number() OVER (), lag(n) OVER (ORDER BY id), sum(n) OVER (ORDER BY id) FROM t",
    "PRAGMA foreign_keys",
    "BEGIN",
  ];
  const q = described(catalog(sqls));
  const rows = q.map((x) => x.rowType);
  assert.deepEqual(rows, [
    "[bigint, bigint, string | null, bigint | number | string | null, bigint | null, bigint | number | string | Uint8Array | null, number | null, Uint8Array | null, bigint | number | null]",
    "[bigint, number | null, bigint | null]",
    "[bigint, bigint | null, number | null, string | null, string | null, number]",
    "[bigint, bigint, bigint, string | null]",
    "[bigint, number | null]",
    "[bigint, bigint, number, string | null, bigint | null, string, string, bigint, string, string]",
    "[bigint]",
    "[bigint, bigint, string | null]",
    "[string]",
    "[bigint]",
    "[bigint, string, bigint | number | string | Uint8Array | null, string | null, number | null]",
    "[string, bigint | null]",
    "[bigint, bigint | null, bigint]",
    // PRAGMA results are not typed.
    "[bigint | number | string | Uint8Array | null]",
    "[]",
  ]);
  assert.deepEqual(
    q.map((x) => x.kind),
    [
      "select",
      "select",
      "select",
      "select",
      "select",
      "select",
      "select",
      "insert",
      "update",
      "select",
      "select",
      "select",
      "select",
      "pragma",
      "transaction",
    ],
  );
  assert.equal(
    q[6]!.paramsType,
    "[bigint | number, string, bigint | number, bigint | number, bigint | number]",
  );
  assert.deepEqual(
    q[6]!.parameters.map((p) => [p.index, p.name]),
    [
      [1, null],
      [2, ":name"],
      [3, null],
      [4, null],
      [5, null],
    ],
  );
  assert.equal(q[7]!.paramsType, "[bigint | number, string | null]");
  assert.deepEqual(
    q[8]!.parameters.map((p) => [p.index, p.name, p.bindType]),
    [
      [1, "@v", "number | bigint"],
      [2, "$id", "bigint | number"],
    ],
  );
  assert.deepEqual(
    q[0]!.columns.map((c) => [c.name, c.table, c.column, c.declared]),
    [
      ["id", "t", "id", "INTEGER"],
      ["n", "t", "n", "INT"],
      ["s", "t", "s", "TEXT"],
      ["d", "t", "d", "DATETIME"],
      ["b", "t", "b", "BOOLEAN"],
      ["x", "t", "x", null],
      ["r", "t", "r", "REAL"],
      ["z", "t", "z", "BLOB"],
      ["m", "t", "m", "NUMERIC"],
    ],
  );
});

test("sound types assume only what SQLite enforces", () => {
  const q = described(
    catalog(
      [
        "SELECT id, n, s, d, b, x, r, z, m FROM t",
        "SELECT n + 1, n * 1.5, length(s), (SELECT count(*) FROM u) FROM t",
        "SELECT a, b, c, k, f, a + 1 FROM st",
        "SELECT k, v FROM wr",
      ],
      "sound",
    ),
  );
  const all = "bigint | number | string | Uint8Array";
  assert.deepEqual(
    q.map((x) => x.rowType),
    [
      `[bigint, ${all}, string | Uint8Array | null, ${all} | null, ${all} | null, ${all} | null, number | string | Uint8Array | null, ${all} | null, ${all} | null]`,
      "[bigint | number, number, bigint | null, bigint]",
      `[bigint, string, ${all} | null, string | null, number | null, bigint | number]`,
      `[string | Uint8Array, ${all} | null]`,
    ],
  );
});

test("types of TRUE columns, NaN, %, FULL JOIN USING and iif", () => {
  const sqls = [
    'SELECT true, false, true + 0 FROM tf',
    "SELECT v - v, v * 0, v * 2, v + 1e999, v * 1e999, v / 1, v % 0.5, id % 0.5, id % 2.0 FROM u",
    "SELECT total(v), sum(v), avg(v), total(id) FROM u",
    "SELECT k FROM (SELECT id AS k FROM t) FULL JOIN (SELECT t_id AS k FROM u) USING (k)",
    "SELECT iif(n > 0, 1, n < 0, 'x'), iif(n > 0, 1, n < 0, 'x', 2.5), iif(n > 0, 1) FROM t",
  ];
  const declared = described(catalog(sqls)).map((x) => x.rowType);
  const sound = described(catalog(sqls, "sound")).map((x) => x.rowType);
  const all = "bigint | number | string | Uint8Array";
  assert.deepEqual(declared, [
    "[string | null, bigint, bigint | number | null]",
    // `declared` reads finite REAL values; an infinite literal can still
    // make NaN.
    "[number, number, number, number, number | null, number, number | null, number | null, number]",
    "[number, number | null, number | null, number]",
    "[bigint | null]",
    "[bigint | string | null, bigint | number | string, bigint | null]",
  ]);
  assert.deepEqual(sound, [
    `[string | Uint8Array | null, ${all}, bigint | number | null]`,
    "[bigint | number | null, bigint | number | null, bigint | number, number | null, number | null, bigint | number, number | null, number | null, number]",
    "[number | null, bigint | number | null, number | null, number]",
    `[${all} | null]`,
    "[bigint | string | null, bigint | number | string, bigint | null]",
  ]);
});

test("declared counts an infinity written anywhere in the expression", () => {
  const q = described(
    catalog([
      "SELECT (1e999 + 0) * 0, (1e999 + 0) * 2, -(-1e999) - 1e999, abs(-1e999) - 1e999, (SELECT 1e999) * 0, v * 0 FROM u",
      "SELECT total(CASE WHEN id > 2 THEN 1e999 ELSE -1e999 END), total(v) FROM u",
      "SELECT sum(CASE WHEN id > 2 THEN 1e999 ELSE -1e999 END) OVER (), total(v) OVER () FROM u",
      // `declared` assumes REAL arithmetic does not overflow to infinity.
      "SELECT (1e308 * 2) - (1e308 * 2)",
    ]),
  );
  assert.deepEqual(
    q.map((x) => x.rowType),
    [
      "[number | null, number, number | null, number | null, number | null, number]",
      "[number | null, number]",
      "[number | null, number]",
      "[number]",
    ],
  );
});

test("parameters of INSERT SELECT arms and UPDATE FROM", () => {
  const q = described(
    catalog([
      "INSERT INTO u(t_id, v, w) SELECT *, ? FROM (SELECT 1, 2.5) UNION ALL SELECT 3, ?, ?",
      "UPDATE u SET w = ? FROM t WHERE t.id = u.t_id AND t.s = ?",
      "UPDATE u SET v = t.r + ? FROM t AS q, t WHERE t.id = q.id AND q.n > ?",
      // An AS name in ON, and ON of UPDATE FROM, which cannot read the target.
      "INSERT INTO u(t_id, v) SELECT q.*, ?1 AS k FROM (SELECT 1) AS q JOIN t ON k",
      'UPDATE u SET w = \'x\' FROM t JOIN tf ON tf."true" = ? AND tf."false" = ? WHERE t.id = u.id',
    ]),
  );
  assert.deepEqual(
    q.map((x) => x.parameters.map((p) => p.bindType)),
    [
      ["string", "number | bigint", "string"],
      ["string", "string"],
      ["bigint | number | string | Uint8Array | null", "bigint | number"],
      ["number | bigint"],
      ["string", "bigint | number"],
    ],
  );
});

test("column origins match sqlite3_column_table_name, column_name and decltype", () => {
  const origin = [
    "SELECT (id), (SELECT s FROM t LIMIT 1), +n, s COLLATE NOCASE, CAST(n AS INT), t.rowid FROM t",
    "SELECT label, m FROM v",
    "WITH q AS (SELECT r AS k, x FROM t) SELECT k, x FROM q",
    "SELECT * FROM (SELECT z, b FROM t)",
    "SELECT s FROM t UNION SELECT w FROM u",
    "SELECT 1 UNION SELECT s FROM t",
    "SELECT * FROM wr",
    "SELECT rowid, a FROM st",
  ];
  const sqls = [...reads, ...origin, ...writes];
  const queries = described(catalog(sqls));
  const db = nativeDatabase([]);
  try {
    for (const [i, sql] of sqls.entries()) {
      const expected = db.raw
        .prepare(sql)
        .columns()
        .map((c) => [c.name, c.table, c.column, c.type?.toUpperCase() ?? null]);
      const actual = queries[i]!.columns.map((c) => [
        c.name,
        c.table ?? null,
        c.column ?? null,
        c.declared ?? null,
      ]);
      assert.deepEqual(actual, expected, sql);
    }
  } finally {
    db.close();
  }
});

for (const types of ["declared", "sound"] as const) {
  test(`${types} types hold for native SQLite results`, () => {
    const queries = described(catalog(reads, types));
    const dml = described(catalog(writes, types));
    const seeds =
      types === "declared" ? [conforming] : [conforming, adversarial];
    const failures: string[] = [];
    for (const seed of [[], ...seeds]) {
      const label =
        seed.length === 0
          ? "empty"
          : seed === conforming
            ? "conforming"
            : "adversarial";
      failures.push(...nativeMismatches(queries, reads, seed, label));
      failures.push(...nativeMismatches(dml, writes, seed, label, true));
    }
    assert.deepEqual(failures, []);
  });
}

for (const [types, seed] of [
  ["declared", conforming],
  ["sound", adversarial],
] as const) {
  test(`${types} types hold for SQLike results on every path`, async () => {
    const queries = described(catalog(reads, types));
    const steps = [
      ...seed.map((sql, i) => ({ name: `seed${i}`, sql, write: true })),
      ...reads.map((sql, i) => ({ name: `q${i}`, sql })),
    ];
    const paths = await sixPaths(schema, steps);
    const failures: string[] = [];
    let checked = 0;
    try {
      for (const [p, path] of paths.entries()) {
        for (const [i] of seed.entries()) await path.execute(`seed${i}`);
        for (const [i, sql] of reads.entries()) {
          let rows: Value[][];
          try {
            rows = await path.execute(`q${i}`);
          } catch (error) {
            // As on native SQLite, only adversarial data may raise errors.
            if (types === "declared") throw error;
            continue;
          }
          checked += 1;
          failures.push(...mismatches(queries[i]!, rows, `path ${p} ${sql}`));
        }
      }
    } finally {
      await Promise.all(paths.map((p) => p.close()));
    }
    assert.deepEqual(failures, []);
    assert.ok(checked >= paths.length * (reads.length - 3));
  });
}

test("describe failures", () => {
  const d = catalog(["SELECT nosuch FROM t", "SELECT id FROM t"]);
  assert.match((d.queries[0] as { error: string }).error, /nosuch/);
  assert.equal((d.queries[1] as DescribedQuery).rowType, "[bigint]");
  assert.throws(
    () => describeCatalog({ schema: ["CREATE TABLE"], queries: [] }),
    /^Error: SQL describe: /,
  );
  assert.throws(
    () =>
      describeCatalog(
        { schema, queries: [] },
        { types: "loose" as DescribeTypes },
      ),
    /declared or sound/,
  );
});
