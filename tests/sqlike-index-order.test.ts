import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";
import { buildSqlikeRuntime } from "../scripts/build-sqlike-runtime.ts";
import { analyzeCatalogRequirements } from "../scripts/analyze-catalog.ts";
import { defineSqlike } from "../src/sqlike-features.ts";
import { buildCatalog } from "../scripts/aot-compiler.ts";
import { buildDefinedCatalog } from "../scripts/defined-compiler.ts";
import { openCompiled } from "../src/sqlike-runtime.ts";
import { createDefinedDatabase } from "../adapters/defined-database-core.ts";
import { definedWasm } from "../adapters/defined-wasm.ts";
import type { CatalogSource } from "../src/aot-contract.ts";

// The order of the rows a single-table SELECT reads when SQLite's plan scans
// an index, as SQLite 3.53.4 and 3.54.1 produce it. SQLike chooses the index
// and its direction as SQLite's planner does (the WHERE terms, the loops and
// their costs, and the path that satisfies the ORDER BY, GROUP BY or DISTINCT)
// and reads the rows in that index's order: ties of an ORDER BY a reverse scan
// satisfies come in reverse, a range or covering scan of an index reads its
// order, a GROUP BY the index satisfies yields its groups in that order, and
// group_concat(), windows, LIMIT and INSERT SELECT see the same rows. Compared
// on plain SQL (JS / Wasm), portable AOT (JS / Wasm) and binary defined (JS /
// Wasm).
const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b, c, d)",
  "CREATE INDEX t_a ON t(a)",
  "CREATE INDEX t_bc ON t(b DESC, c)",
  "CREATE TABLE o(x, y)",
  "CREATE TABLE u(id INTEGER PRIMARY KEY, name TEXT COLLATE NOCASE, k UNIQUE, v)",
  "CREATE INDEX u_name ON u(name, v DESC)",
  "CREATE TABLE w(a, b, PRIMARY KEY(a DESC, b)) WITHOUT ROWID",
];
const seed = [
  "INSERT INTO t VALUES(1,2,'p',3,'one'),(2,1,'q',1,'two'),(3,2,'p',1,'three'),(4,3,'r',2,'four'),(5,1,'q',2,'five'),(6,NULL,'p',NULL,'six'),(7,2,NULL,1,'seven'),(8,3,'r',1,'eight'),(9,1,'p',2,'nine')",
  "INSERT INTO u VALUES(1,'b','k3',2),(2,'A','k1',1),(3,'a','k2',3),(4,'B','k5',1),(5,'c',NULL,2),(6,'a',NULL,1),(7,'b','k0',2)",
  "INSERT INTO w VALUES(1,'x'),(1,'y'),(2,'z'),(3,'v'),(2,'u'),(3,'w')",
];

const queries = [
  // A reverse scan gives the ties of ORDER BY ... DESC in reverse.
  "SELECT id, a FROM t ORDER BY a DESC",
  "SELECT id, a FROM t ORDER BY a DESC LIMIT 4",
  "SELECT id, a FROM t ORDER BY a DESC, id",
  "SELECT * FROM w ORDER BY a",
  "SELECT * FROM w ORDER BY a LIMIT 3",
  // A range of an index reads the index's order, DESC columns included.
  "SELECT id FROM t WHERE a > 1",
  "SELECT id, a FROM t WHERE a >= 1 ORDER BY a DESC",
  "SELECT id, b FROM t WHERE b > 'p'",
  "SELECT id, b, c FROM t WHERE b = 'p'",
  "SELECT group_concat(id) FROM t WHERE b > 'p'",
  "SELECT id, name FROM u WHERE name = 'A'",
  "SELECT id, k FROM u WHERE k > 'k1'",
  "SELECT id FROM u WHERE name = 'a' ORDER BY v",
  "SELECT id FROM u WHERE name > 'a' LIMIT 2",
  "SELECT id FROM u WHERE name = 'b' AND v = 2",
  "SELECT * FROM u WHERE id > 2 ORDER BY id DESC LIMIT 2",
  // An IN reads its values in order, each value's rows in the index's order.
  "SELECT id, a FROM t WHERE a IN (3, 1)",
  "SELECT id, a FROM t WHERE a IN (1, 3) ORDER BY a DESC",
  "SELECT id, name FROM u WHERE name IN ('B', 'a') ORDER BY name DESC",
  "SELECT max(c), id FROM t WHERE b IN ('p', 'r')",
  // A covering index is the smaller scan.
  "SELECT a FROM t",
  "SELECT b, c FROM t",
  "SELECT k FROM u",
  "SELECT name, v FROM u ORDER BY name",
  "SELECT id, name, v FROM u ORDER BY name DESC",
  // DISTINCT and GROUP BY in the index's order, and the rows of each group.
  "SELECT DISTINCT a FROM t",
  "SELECT DISTINCT b FROM t",
  "SELECT DISTINCT name FROM u",
  "SELECT DISTINCT name, v FROM u",
  "SELECT DISTINCT a FROM w",
  "SELECT a, group_concat(id) FROM t GROUP BY a",
  "SELECT b, group_concat(id) FROM t GROUP BY b",
  "SELECT b, count(*) FROM t WHERE c > 1 GROUP BY b",
  "SELECT name, group_concat(id) FROM u GROUP BY name",
  "SELECT name COLLATE BINARY, group_concat(id) FROM u GROUP BY 1",
  "SELECT name, max(v) FROM u GROUP BY name ORDER BY name DESC",
  "SELECT a, group_concat(b) FROM w GROUP BY a",
  "SELECT a, count(*) FROM w GROUP BY a",
  "SELECT group_concat(DISTINCT b) FROM t",
  "SELECT group_concat(DISTINCT a) FROM t WHERE a > 1",
  "SELECT count(DISTINCT name), group_concat(DISTINCT name) FROM u",
  "SELECT min(a) FROM t",
  // min() / max() keep the first row of each IN value, and each rowid an IN
  // names is one row.
  "SELECT max(a) FROM t WHERE a = 2 AND rowid IN (1, 3)",
  "SELECT min(a) FROM t WHERE a = 2 AND rowid IN (3, 1)",
  // The bare columns of tied extrema come from the row SQLite reads first.
  "SELECT max(a), d FROM t",
  "SELECT id, max(a) FROM t WHERE a < 3",
  "SELECT max(a), d FROM t WHERE a IN (1, 2)",
  // Windows read the rows in the order of the scan under their sort.
  "SELECT id, a, row_number() OVER (ORDER BY a) FROM t",
  "SELECT id, b, group_concat(id) OVER (PARTITION BY b) FROM t",
  "SELECT a, b, row_number() OVER (ORDER BY a) FROM w",
  // Equivalent columns, and subqueries, plan the same way.
  "SELECT id, a, b FROM t WHERE a = c AND c > 1",
  "SELECT x, (SELECT group_concat(id) FROM t WHERE b >= x) FROM (SELECT 'q' AS x UNION ALL SELECT 'p')",
  "SELECT x, (SELECT id FROM t WHERE a = x ORDER BY a DESC LIMIT 1) FROM (SELECT 1 AS x UNION ALL SELECT 2)",
  "SELECT id FROM t WHERE id IN (SELECT id FROM t ORDER BY a DESC LIMIT 3)",
  "SELECT d FROM t WHERE id IN (SELECT id FROM t WHERE b = 'p' ORDER BY c LIMIT 2)",
  "SELECT b FROM w WHERE a IN (SELECT a FROM w ORDER BY a LIMIT 1)",
  // INSERT SELECT writes the rows, and assigns rowids, in the same order.
  "INSERT INTO o SELECT id, a FROM t WHERE a > 1",
  "SELECT rowid, x, y FROM o",
  "DELETE FROM o",
  "INSERT INTO o SELECT id, b FROM t ORDER BY b",
  "SELECT rowid, x, y FROM o",
  "DELETE FROM o",
  "INSERT INTO o SELECT name, group_concat(id) FROM u GROUP BY name RETURNING rowid, x, y",
  "DELETE FROM o",
  // The example of issue #23: the row a LIMIT keeps follows the scan.
  "DELETE FROM w WHERE b IN (SELECT b FROM w ORDER BY a LIMIT 1) RETURNING a, b",
  "SELECT * FROM w",
];

test("single-table index scan order matches SQLite on six paths", async () => {
  await compareSixQueries(queries, schema, seed);
});

test("index scan order: SQLite 3.53.4 and 3.54.1 agree on every query", async () => {
  const sqlite = await sqlite3InitModule();
  const native = new NodeDatabase(":memory:"),
    official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  try {
    for (const q of [...schema, ...seed]) {
      native.raw.exec(q);
      official.raw.exec(q);
    }
    for (const sql of queries) assert.deepEqual(official.values(sql), nativeValues(native, sql), sql);
  } finally {
    native.close();
    official.raw.close();
  }
});

// A catalog whose tables have no index but the rowid's reads every scan in
// the rowid's order, so its runtime leaves the planner out; one with an index
// keeps it, and a runtime without it rejects such a catalog at load.
test("indexOrder is inferred from the schema, removed without indexes and validated at load", async () => {
  const parts = (schema: string[]) =>
    analyzeCatalogRequirements({ schema, queries: [{ name: "q", sql: "SELECT 1" }] }).queryParts;
  for (const ddl of [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, a)",
    "CREATE TABLE t(a, b)",
    "CREATE TABLE t(id INTEGER, a, PRIMARY KEY(id))",
  ])
    assert.ok(!parts([ddl]).includes("indexOrder"), ddl);
  for (const schema of [
    ["CREATE TABLE t(id INTEGER PRIMARY KEY, a)", "CREATE INDEX t_a ON t(a)"],
    ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE)"],
    ["CREATE TABLE t(id INT PRIMARY KEY, a)"],
    ["CREATE TABLE t(id INTEGER PRIMARY KEY DESC, a)"],
    ["CREATE TABLE t(a, b, PRIMARY KEY(a, b))"],
    ["CREATE TABLE t(a PRIMARY KEY, b) WITHOUT ROWID"],
  ])
    assert.ok(parts(schema).includes("indexOrder"), schema.join("; "));
  const queries = [
    { name: "seed", sql: "INSERT INTO t VALUES(1,2),(2,1),(3,2),(4,1),(5,3)" },
    { name: "q", sql: "SELECT id FROM t ORDER BY a DESC" },
    { name: "range", sql: "SELECT id FROM t WHERE a > ?" },
  ];
  const plain: CatalogSource = { schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY, a)"], queries };
  const indexed: CatalogSource = {
    schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY, a)", "CREATE INDEX t_a ON t(a)"],
    queries,
  };
  const native = new NodeDatabase(":memory:");
  const dir = await mkdtemp(join(tmpdir(), "sqlike-index-order-"));
  try {
    for (const q of [...indexed.schema, indexed.queries[0]!.sql]) native.raw.exec(q);
    for (const mode of ["aot", "defined"] as const)
      for (const [name, catalog] of [["plain", plain], ["indexed", indexed]] as const) {
        const built = await buildSqlikeRuntime(defineSqlike({ mode }), {
          catalog,
          outDir: join(dir, mode, name),
          minify: false,
        });
        const code = await readFile(join(built.directory, "runtime.js"), "utf8");
        const planner = code
          .split("\n")
          .some((line) => line.startsWith("function ") && line.includes("plan__select__scan__in("));
        assert.equal(planner, name === "indexed", `${mode}/${name}: planner`);
        const js = await import(pathToFileURL(join(built.directory, "runtime.js")).href);
        const wasm = (
          await WebAssembly.instantiate(
            await readFile(join(built.directory, "runtime.wasm")),
            {},
            { builtins: ["js-string"], importedStringConstants: "_" },
          )
        ).instance.exports;
        for (const [i, raw] of [js, wasm].entries()) {
          const open = async (source: CatalogSource) =>
            mode === "aot"
              ? openCompiled(raw, buildCatalog(source).artifact)
              : await createDefinedDatabase(i === 0 ? raw : definedWasm(raw)).memory(
                  buildDefinedCatalog(source),
                );
          if (name === "plain") {
            await assert.rejects(open(indexed), /catalog capability disabled: query indexOrder/);
            continue;
          }
          const db = await open(indexed);
          try {
            await db.execute("seed");
            assert.deepEqual((await db.execute("q")).rows, nativeValues(native, indexed.queries[1]!.sql), `${mode}/${i}`);
            assert.deepEqual(
              (await db.execute("range", [1n])).rows,
              nativeValues(native, indexed.queries[2]!.sql, [1n]),
              `${mode}/${i}`,
            );
          } finally {
            if ("close" in db && typeof db.close === "function") await db.close();
          }
        }
      }
  } finally {
    native.close();
    await rm(dir, { recursive: true, force: true });
  }
});
