import { test } from "node:test";
import assert from "node:assert/strict";
import { NodeDatabase } from "../adapters/node-database.ts";
import { describeCatalog } from "../scripts/describe-catalog.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { sixPaths } from "./compatibility/six-paths.ts";
import {
  adversarial,
  adversarialValues,
  classOf,
  conforming,
  mismatches,
  reads,
  schema,
  writes,
} from "./compatibility/describe-corpus.ts";
import type { Value } from "../src/contract.ts";
import type {
  CatalogDescription,
  DescribeTypes,
  DescribedQuery,
} from "../src/describe-contract.ts";

// describeCatalog infers each query's parameter and result column types from
// the DDL. `declared` trusts declared column types; `sound` assumes only what
// SQLite enforces. Each mode is checked for precision (golden types), for the
// column origins sqlite3_column_table_name / column_name / decltype report,
// and for soundness: every value native SQLite (and, for `declared`, the six
// SQLike paths) returns has a described storage class, or is null where the
// column is described nullable, on empty and seeded tables.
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
    "[bigint]",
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

// CHECK constraints that test typeof() of a column, or IS [NOT] NULL, narrow
// its type; SQLite rejects a row when a CHECK is false, after the column
// affinity converts the value. Each column has a table of its own, so a value
// one CHECK rejects does not keep the others from being stored.
const checks: [string, string, string, string][] = [
  // [declared type, CHECK, declared rowType, sound rowType]
  ["INTEGER", "typeof(v) = 'integer'", "bigint", "bigint"],
  ["TEXT", "v IS NULL OR typeof(v) = 'text'", "string | null", "string | null"],
  ["", "typeof(v) IN ('integer', 'real')", "bigint | number", "bigint | number"],
  ["REAL", "typeof(v) <> 'text' AND v IS NOT NULL", "number", "number | Uint8Array"],
  ["BLOB", "typeof(v) NOT IN ('null', 'blob')", "bigint | number | string", "bigint | number | string"],
  // JSON reads INTEGER and REAL under `declared`; the CHECK admits only TEXT.
  ["JSON", "typeof(v) == 'text'", "string", "string"],
  ["", "NOT (typeof(v) IS 'blob' OR typeof(v) IS 'null')", "bigint | number | string", "bigint | number | string"],
  ["TEXT", "'text' = typeof(c7.v)", "string", "string"],
  ["INTEGER", "v IS NOT NULL", "bigint", "bigint | number | string | Uint8Array"],
  // Not narrowed: other expressions, and an OR with one.
  ["INTEGER", "v > 0", "bigint | null", "bigint | number | string | Uint8Array | null"],
  ["TEXT", "typeof(v) = 'text' OR v > 5", "string | null", "string | Uint8Array | null"],
  ["TEXT", "typeof(v) = 'TEXT' COLLATE NOCASE", "string | null", "string | Uint8Array | null"],
];
const checkSchema = [
  ...checks.map(
    ([type, check], i) =>
      `CREATE TABLE c${i}(id INTEGER PRIMARY KEY, v ${type} CHECK(${check}))`,
  ),
  "CREATE TABLE cs(id INTEGER PRIMARY KEY, v ANY CHECK(typeof(v) != 'blob')) STRICT",
  "CREATE TABLE cp(id INTEGER PRIMARY KEY, a, b, c, CHECK(typeof(a) = 'integer' AND typeof(b) = 'text'), CHECK(typeof(c) = 'real' OR typeof(a) = 'text'))",
];
const checkTables = [...checks.map((_, i) => `c${i}`), "cs"];

test("CHECK constraints on typeof() and NULL narrow column types", () => {
  for (const [m, types] of (["declared", "sound"] as const).entries()) {
    const d = described(
      describeCatalog(
        {
          schema: checkSchema,
          queries: [
            ...checkTables.map((t) => ({ name: t, sql: `SELECT v FROM ${t}` })),
            { name: "cp", sql: "SELECT a, b, c FROM cp" },
            { name: "add", sql: "INSERT INTO c0(v) VALUES (?)" },
            { name: "set", sql: "UPDATE c1 SET v = ? WHERE id = ?" },
          ],
        },
        { types },
      ),
    );
    assert.deepEqual(
      d.slice(0, checks.length + 1).map((q) => q.rowType),
      [...checks.map((c) => `[${c[2 + m]}]`), "[bigint | number | string | null]"],
      types,
    );
    // Each column is narrowed by its own CHECKs alone: c stays any value,
    // although a TEXT a, the other way to pass the second CHECK, fails the first.
    assert.equal(
      d[checks.length + 1]!.rowType,
      "[bigint, string, bigint | number | string | Uint8Array | null]",
    );
    assert.equal(d.at(-2)!.paramsType, "[bigint | number]");
    assert.equal(d.at(-1)!.paramsType, "[string | null, bigint | number]");
  }
});

test("CHECK-narrowed types hold for every value native SQLite and the six paths store", async () => {
  const values = ["NULL", ...adversarialValues];
  const steps = [
    ...checkTables.flatMap((t) =>
      values.map((v, i) => ({
        name: `${t}_${i}`,
        sql: `INSERT INTO ${t}(v) VALUES(${v})`,
        write: true,
      })),
    ),
    ...checkTables.map((t) => ({
      name: `r_${t}`,
      sql: `SELECT v FROM ${t} ORDER BY id`,
      write: false,
    })),
  ];
  const native = new NodeDatabase(":memory:", false);
  const paths = await sixPaths(checkSchema, steps);
  const failures: string[] = [];
  let stored = 0;
  try {
    checkSchema.forEach((sql) => native.raw.exec(sql));
    const accepted = steps.map((step) => {
      if (!step.write) return true;
      try {
        native.raw.exec(step.sql);
        return true;
      } catch {
        return false;
      }
    });
    const rows = new Map(
      checkTables.map((t) => [t, nativeValues(native, `SELECT v FROM ${t} ORDER BY id`)]),
    );
    for (const [p, path] of paths.entries()) {
      for (const [i, step] of steps.entries())
        if (step.write)
          assert.equal(
            await path.execute(step.name).then(
              () => true,
              () => false,
            ),
            accepted[i],
            `path ${p}: ${step.sql}`,
          );
      for (const t of checkTables)
        assert.deepEqual(await path.execute(`r_${t}`), rows.get(t), `path ${p}: ${t}`);
    }
    for (const types of ["declared", "sound"] as const) {
      const d = described(
        describeCatalog(
          {
            schema: checkSchema,
            queries: checkTables.map((t) => ({ name: t, sql: `SELECT v FROM ${t}` })),
          },
          { types },
        ),
      );
      // `declared` holds for values of the declared type; when the CHECKs
      // admit none of them, it takes what they admit of `sound`.
      const plain = described(
        describeCatalog(
          {
            schema: checkSchema
              .filter((sql) => !sql.startsWith("CREATE TABLE cp"))
              .map((sql) => sql.replace(/ CHECK\(.*\)\)/, ")")),
            queries: checkTables.map((t) => ({ name: t, sql: `SELECT v FROM ${t}` })),
          },
          { types },
        ),
      );
      for (const [i, t] of checkTables.entries()) {
        const all = rows.get(t)!;
        stored += all.length;
        const own = plain[i]!.columns[0]!;
        const kept =
          types === "sound" || d[i]!.columns[0]!.types.some((c) => !own.types.includes(c))
            ? all
            : all.filter((row) =>
                row[0] === null ? own.nullable : own.types.includes(classOf(row[0]!)!),
              );
        failures.push(...mismatches(d[i]!, kept, `${types} ${t}`));
      }
    }
  } finally {
    native.close();
    await Promise.all(paths.map((p) => p.close()));
  }
  assert.deepEqual(failures, []);
  assert.ok(stored > 100, `${stored} rows stored`);
});

// The PRAGMAs a catalog may read, with foreign key violations (one in a
// WITHOUT ROWID child), expression and partial indexes, generated columns and
// defaults, so every nullable result column holds NULL on some row. The
// foreign keys are deferred, so the violations stand until the transaction
// ends, on native SQLite and on every path, which all enforce foreign keys.
const deferred = "DEFERRABLE INITIALLY DEFERRED";
const pragmaSchema = [
  "CREATE TABLE p(id INTEGER PRIMARY KEY, k TEXT UNIQUE)",
  `CREATE TABLE ch(id INTEGER PRIMARY KEY, p_id INTEGER REFERENCES p(id) ON DELETE CASCADE ${deferred}, pk TEXT REFERENCES p ${deferred}, n INT NOT NULL DEFAULT 3, g INT AS (n * 2))`,
  `CREATE TABLE wch(k TEXT PRIMARY KEY, p_id INTEGER REFERENCES p(id) ${deferred}) WITHOUT ROWID`,
  "CREATE INDEX ch_expr ON ch(lower(pk), n DESC)",
  "CREATE UNIQUE INDEX ch_part ON ch(n COLLATE NOCASE) WHERE n > 0",
];
const pragmaSeed = [
  "INSERT INTO p VALUES(1, 'a')",
  "BEGIN",
  "INSERT INTO ch(id, p_id, pk, n) VALUES(1, 1, NULL, 1), (2, 9, 'x', 2)",
  "INSERT INTO wch VALUES('w', 8)",
];
const pragmas: [string, string][] = [
  ["PRAGMA table_info(ch)", "[bigint, string, string, bigint, string | null, bigint]"],
  ["PRAGMA table_xinfo(ch)", "[bigint, string, string, bigint, string | null, bigint, bigint]"],
  ["PRAGMA index_list(ch)", "[bigint, string, bigint, string, bigint]"],
  ["PRAGMA index_info(ch_expr)", "[bigint, bigint, string | null]"],
  ["PRAGMA index_xinfo(ch_expr)", "[bigint, bigint, string | null, bigint, string, bigint]"],
  ["PRAGMA index_xinfo(ch_part)", "[bigint, bigint, string | null, bigint, string, bigint]"],
  ["PRAGMA foreign_key_list(ch)", "[bigint, bigint, string, string, string | null, string, string, string]"],
  ["PRAGMA foreign_key_check", "[string, bigint | null, string, bigint]"],
  ["PRAGMA foreign_key_check(wch)", "[string, bigint | null, string, bigint]"],
  ["PRAGMA table_info(nosuch)", "[bigint, string, string, bigint, string | null, bigint]"],
  ["PRAGMA encoding", "[string]"],
  ["PRAGMA schema_version", "[bigint]"],
  ["PRAGMA foreign_keys", "[bigint]"],
  ["PRAGMA defer_foreign_keys", "[bigint]"],
  ["PRAGMA recursive_triggers", "[bigint]"],
];

test("PRAGMA result types hold on native SQLite and the six paths", async () => {
  const d = described(
    describeCatalog({
      schema: pragmaSchema,
      queries: pragmas.map(([sql], i) => ({ name: `p${i}`, sql })),
    }),
  );
  assert.deepEqual(
    d.map((q) => [q.kind, q.rowType]),
    pragmas.map(([, rowType]) => ["pragma", rowType]),
  );
  const steps = [
    ...pragmaSeed.map((sql, i) => ({ name: `seed${i}`, sql, write: true })),
    ...pragmas.map(([sql], i) => ({ name: `p${i}`, sql })),
    { name: "rollback", sql: "ROLLBACK", write: true },
  ];
  const native = new NodeDatabase(":memory:", false);
  const paths = await sixPaths(pragmaSchema, steps);
  const failures: string[] = [];
  const nulls = new Set<string>();
  const results: Value[][][][] = [];
  try {
    [...pragmaSchema, ...pragmaSeed].forEach((sql) => native.raw.exec(sql));
    results.push(pragmas.map(([sql]) => nativeValues(native, sql)));
    native.raw.exec("ROLLBACK");
    for (const path of paths) {
      for (const [i] of pragmaSeed.entries()) await path.execute(`seed${i}`);
      const rows: Value[][][] = [];
      for (const [i] of pragmas.entries()) rows.push(await path.execute(`p${i}`));
      await path.execute("rollback");
      results.push(rows);
    }
    for (const [r, result] of results.entries())
      for (const [i, rows] of result.entries()) {
        failures.push(...mismatches(d[i]!, rows, `${r ? `path ${r - 1}` : "native"} ${pragmas[i]![0]}`));
        for (const row of rows)
          row.forEach((v, c) => v === null && nulls.add(`${i}.${c}`));
      }
  } finally {
    native.close();
    await Promise.all(paths.map((p) => p.close()));
  }
  // The paths return native SQLite's rows; a foreign_key_check of every table
  // lists them in another order (recorded in docs/internal/describe-types.md).
  const key = (rows: Value[][]) =>
    rows.map((row) => JSON.stringify(row, (_, v) => (typeof v === "bigint" ? `${v}n` : v)));
  for (const [r, result] of results.entries())
    for (const [i, rows] of result.entries())
      if (pragmas[i]![0] === "PRAGMA foreign_key_check")
        assert.deepEqual(key(rows).sort(), key(results[0]![i]!).sort(), `path ${r - 1}`);
      else assert.deepEqual(rows, results[0]![i], `path ${r - 1}: ${pragmas[i]![0]}`);
  assert.deepEqual(failures, []);
  // Every nullable PRAGMA column read NULL on some path.
  for (const [i, q] of d.entries())
    for (const [c, column] of q.columns.entries())
      if (column.nullable && i !== 9)
        assert.ok(nulls.has(`${i}.${c}`), `${pragmas[i]![0]} ${column.name}`);
});
