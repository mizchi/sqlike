// Query parts that keep code minimal catalogs never run out of their runtimes:
// INSERT SELECT (`insertSelect`), AS names and numbers the clauses of a
// SELECT resolve (`resultNames`), CHECK constraints (`check`), ON CONFLICT
// (`upsert`), the rows a CREATE TABLE AS puts in a catalog (`catalogRows`),
// and the reads of the table SQL that only indexes but the rowid's need
// (`indexOrder`). Each is inferred from the catalog, its code is absent from a
// runtime built for a catalog without it, such a runtime rejects a catalog
// that needs it at load (JS and Wasm, portable AOT and binary defined), and a
// runtime with every part gives native SQLite's results.
import { test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { buildSqlikeRuntime } from "../scripts/build-sqlike-runtime.ts";
import { analyzeCatalogRequirements } from "../scripts/analyze-catalog.ts";
import { defineSqlike } from "../src/sqlike-features.ts";
import { buildCatalog } from "../scripts/aot-compiler.ts";
import { buildDefinedCatalog } from "../scripts/defined-compiler.ts";
import { openAotExecutor, aotExecutorWasm } from "../src/sqlike-aot-executor.ts";
import { createDefinedDatabase } from "../adapters/defined-database-core.ts";
import { definedWasm } from "../adapters/defined-wasm.ts";
import type { CatalogSource } from "../src/aot-contract.ts";
import type { Value } from "../src/contract.ts";

type Out = Value[][] | { error: string };

const table = "CREATE TABLE t(id INTEGER PRIMARY KEY, n INTEGER, s TEXT)";
const seed = { name: "seed", sql: "INSERT INTO t(n, s) VALUES(1,'a'),(2,'b'),(2,'c'),(5,'d')" };
// Every part this catalog needs is one the others need too, so a runtime
// built for it names the part a catalog adds when it rejects that catalog.
const base: CatalogSource = {
  schema: [table],
  queries: [
    seed,
    { name: "groups", sql: "SELECT n AS k, count(*) FROM t GROUP BY n ORDER BY k" },
    { name: "ordered", sql: "SELECT id, s AS label FROM t WHERE n > 1 ORDER BY label DESC" },
    { name: "replace", sql: "INSERT OR REPLACE INTO t VALUES(1, 9, 'r')" },
    { name: "ignore", sql: "INSERT OR IGNORE INTO t VALUES(1, 8, 'i')" },
    { name: "change", sql: "UPDATE t SET n = n + 1 WHERE id > 2" },
    { name: "remove", sql: "DELETE FROM t WHERE id = 4" },
    { name: "rows", sql: "SELECT * FROM t ORDER BY id" },
  ],
};
const parts: Record<string, { catalog: CatalogSource; marker: string }> = {
  insertSelect: {
    marker: "insert__select__streams(",
    catalog: {
      schema: [table],
      queries: [
        seed,
        { name: "copy", sql: "INSERT INTO t(n, s) SELECT n + 10, s || '!' FROM t WHERE n > 1" },
        { name: "rows", sql: "SELECT * FROM t ORDER BY id" },
      ],
    },
  },
  resultNames: {
    marker: "substitute__aliases(",
    catalog: {
      schema: [table],
      queries: [
        seed,
        { name: "numbered", sql: "SELECT n, count(*) FROM t GROUP BY 1 ORDER BY 1" },
        { name: "where", sql: "SELECT n + 1 AS k FROM t WHERE k > 2 ORDER BY k" },
        { name: "having", sql: "SELECT s AS g, sum(n) FROM t GROUP BY g HAVING g <> 'c' ORDER BY g" },
      ],
    },
  },
  check: {
    marker: "check__constraint__name(",
    catalog: {
      schema: [
        "CREATE TABLE k(id INTEGER PRIMARY KEY, n INTEGER CONSTRAINT small CHECK(n < 100), s TEXT CHECK(s <> 'bad'))",
      ],
      queries: [
        { name: "seed", sql: "INSERT INTO k(n, s) VALUES(1,'a'),(2,'b'),(2,'c'),(5,'d')" },
        { name: "large", sql: "INSERT INTO k(n, s) VALUES(100, 'x')" },
        { name: "bad", sql: "INSERT INTO k(n, s) VALUES(1, 'bad')" },
        { name: "grow", sql: "UPDATE k SET n = n * 30" },
        { name: "rows", sql: "SELECT * FROM k ORDER BY id" },
      ],
    },
  },
  upsert: {
    marker: "upsert__target__key(",
    catalog: {
      schema: [table],
      queries: [
        seed,
        { name: "add", sql: "INSERT INTO t VALUES(1, 3, 'u') ON CONFLICT(id) DO UPDATE SET n = n + excluded.n" },
        { name: "keep", sql: "INSERT INTO t VALUES(2, 0, 'k') ON CONFLICT DO NOTHING" },
        { name: "when", sql: "INSERT INTO t VALUES(3, 7, 'w') ON CONFLICT(id) DO UPDATE SET s = excluded.s WHERE n > 5" },
        { name: "rows", sql: "SELECT * FROM t ORDER BY id" },
      ],
    },
  },
  catalogRows: {
    marker: "validate__table__rows(",
    catalog: {
      schema: [table, "CREATE TABLE c AS SELECT 1 AS a, 'x' AS b"],
      queries: [seed, { name: "rows", sql: "SELECT * FROM c" }],
    },
  },
};
// Every part at once, with the cases only indexes reach: a partial UNIQUE
// index as an ON CONFLICT target and a WITHOUT ROWID table's key order.
const indexed: CatalogSource = {
  schema: [
    "CREATE TABLE u(id INTEGER PRIMARY KEY, n INTEGER CHECK(n < 1000), s TEXT)",
    "CREATE UNIQUE INDEX u_s ON u(s) WHERE n > 0",
    "CREATE TABLE w(a TEXT, b INTEGER, PRIMARY KEY(b DESC, a)) WITHOUT ROWID",
    "CREATE TABLE c AS SELECT 1 AS a, 'x' AS b",
  ],
  queries: [
    { name: "seed", sql: "INSERT INTO u(n, s) VALUES(1,'a'),(2,'b'),(2,'c'),(5,'d')" },
    {
      name: "partial",
      sql: "INSERT INTO u(n, s) VALUES(4, 'a') ON CONFLICT(s) WHERE n > 0 DO UPDATE SET n = n + excluded.n",
    },
    { name: "copy", sql: "INSERT INTO w SELECT s, n FROM u" },
    { name: "renumber", sql: "UPDATE w SET b = b + 1" },
    { name: "keys", sql: "SELECT b AS k, a FROM w WHERE k > 1" },
    { name: "rows", sql: "SELECT * FROM u ORDER BY 1" },
  ],
};
const catalogs = [base, indexed, ...Object.values(parts).map((p) => p.catalog)];
// The runtime with every part is built for all the catalogs at once.
const all: CatalogSource = {
  schema: [...new Set(catalogs.flatMap((c) => c.schema))],
  queries: catalogs.flatMap((c, i) => c.queries.map((q) => ({ name: `${i}.${q.name}`, sql: q.sql }))),
};

function native(source: CatalogSource): Record<string, Out> {
  const db = new DatabaseSync(":memory:");
  try {
    for (const sql of source.schema) db.exec(sql);
    const out: Record<string, Out> = {};
    for (const { name, sql } of source.queries) {
      try {
        const stmt = db.prepare(sql);
        stmt.setReadBigInts(true);
        stmt.setReturnArrays(true);
        out[name] = stmt.columns().length === 0
          ? (stmt.run(), [])
          : (stmt.all() as unknown as Value[][]);
      } catch (error) {
        out[name] = { error: (error as Error).message };
      }
    }
    return out;
  } finally {
    db.close();
  }
}

test("query parts are inferred from the catalogs that need them", () => {
  const inferred = (source: CatalogSource): readonly string[] =>
    analyzeCatalogRequirements(source).queryParts;
  const plain = inferred(base);
  for (const [part, { catalog }] of Object.entries(parts)) {
    assert.ok(!plain.includes(part), `base: ${part}`);
    assert.ok(inferred(catalog).includes(part), part);
  }
  for (const part of ["upsert", "insertSelect", "resultNames", "check", "catalogRows", "indexOrder"])
    assert.ok(inferred(indexed).includes(part), `indexed: ${part}`);
  // An AS name ORDER BY reads, or one inside a subquery, is not resolved here.
  const named = (sql: string) =>
    inferred({ schema: [table], queries: [{ name: "q", sql }] }).includes("resultNames");
  assert.equal(named("SELECT n AS k FROM t ORDER BY k"), false);
  assert.equal(named("SELECT n AS k FROM t GROUP BY n"), false);
  assert.equal(named("SELECT s AS k, count(*) FROM t GROUP BY +1"), true);
  assert.equal(named("SELECT n AS k FROM t GROUP BY k COLLATE nocase"), true);
  assert.equal(named("SELECT a.n AS k FROM t AS a JOIN t AS b ON k = b.id"), true);
  // OR REPLACE and OR IGNORE are not upserts.
  const upsert = (sql: string) =>
    inferred({ schema: [table], queries: [{ name: "q", sql }] }).includes("upsert");
  assert.equal(upsert("INSERT OR REPLACE INTO t VALUES(1, 1, 'a')"), false);
  assert.equal(upsert("INSERT INTO t VALUES(1, 1, 'a') ON CONFLICT DO NOTHING"), true);
});

test("runtimes leave out the code of parts their catalog lacks and reject catalogs that need it", async () => {
  const expected = new Map<CatalogSource, Record<string, Out>>();
  for (const source of catalogs) expected.set(source, native(source));
  const dir = await mkdtemp(join(tmpdir(), "sqlike-runtime-parts-"));
  try {
    for (const mode of ["aot", "defined"] as const)
      for (const [name, catalog] of [["base", base], ["all", all]] as const) {
        const built = await buildSqlikeRuntime(defineSqlike({ mode }), {
          catalog,
          outDir: join(dir, mode, name),
          minify: false,
          ...(mode === "aot" ? { apiCapabilities: [] } : {}),
        });
        const code = await readFile(join(built.directory, "runtime.js"), "utf8");
        const functions = code.split("\n").filter((line) => line.startsWith("function "));
        const markers = Object.entries(parts)
          // A defined runtime restores images, whose rows it checks as well.
          .filter(([part]) => mode === "aot" || part !== "catalogRows")
          .map(([part, { marker }]) => [part, marker] as const);
        markers.push(["indexOrder", "table__primary__slot("]);
        for (const [part, marker] of markers)
          assert.equal(
            functions.some((line) => line.includes(marker)),
            name === "all",
            `${mode}/${name}: ${part}`,
          );
        const jsRuntime = await import(pathToFileURL(join(built.directory, "runtime.js")).href);
        const wasmRuntime = (
          await WebAssembly.instantiate(
            await readFile(join(built.directory, "runtime.wasm")),
            {},
            { builtins: ["js-string"], importedStringConstants: "_" },
          )
        ).instance.exports;
        for (const [i, raw] of [jsRuntime, wasmRuntime].entries()) {
          const open = async (source: CatalogSource) => {
            if (mode === "aot") {
              const db = openAotExecutor(
                i === 0 ? raw : aotExecutorWasm(raw as WebAssembly.Exports),
                buildCatalog(source).artifact,
              );
              return { execute: async (query: string) => db.execute(query), close: async () => db.close() };
            }
            const db = await createDefinedDatabase(i === 0 ? raw : definedWasm(raw)).memory(
              buildDefinedCatalog(source),
            );
            return { execute: (query: string) => db.execute(query), close: async () => db.close() };
          };
          const label = `${mode}/${name}/${i === 0 ? "js" : "wasm"}`;
          const sources = name === "base" ? [base] : catalogs;
          if (name === "base")
            for (const [part, { catalog: needs }] of Object.entries(parts)) {
              await assert.rejects(
                open(needs),
                new RegExp(`catalog capability disabled: query ${part}$`),
                `${label}: ${part}`,
              );
            }
          for (const source of sources) {
            const db = await open(source);
            try {
              for (const { name: query } of source.queries) {
                let out: Out;
                try {
                  out = (await db.execute(query)).rows;
                } catch (error) {
                  out = { error: (error as Error).message };
                }
                assert.deepEqual(out, expected.get(source)![query], `${label}: ${query}`);
              }
            } finally {
              await db.close();
            }
          }
        }
      }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
