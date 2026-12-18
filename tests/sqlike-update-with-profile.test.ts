import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { defineSqlike } from "../src/sqlike-features.ts";
import { buildSqlikeRuntime } from "../scripts/build-sqlike-runtime.ts";
import { analyzeCatalogRequirements } from "../scripts/analyze-catalog.ts";
import { buildCatalog } from "../scripts/aot-compiler.ts";
import { buildDefinedCatalog } from "../scripts/defined-compiler.ts";
import { openCompiled } from "../src/sqlike-runtime.ts";
import { createDefinedDatabase } from "../adapters/defined-database-core.ts";
import { definedWasm } from "../adapters/defined-wasm.ts";
import { openSql } from "../src/sqlike-runtime.ts";
import * as baseline from "../_build/js/release/build/mizchi/sqlike/sqlike.js";

const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY,a INTEGER,b INTEGER)",
  "CREATE TABLE s(id INTEGER PRIMARY KEY,x INTEGER,y INTEGER)",
];
const requirementsOf = (sql: string) => analyzeCatalogRequirements({ schema, queries: [{ name: "q", sql }] });

test("row-value SET needs rowValues only for a subquery, and WITH UPDATE only the cte part", () => {
  const list = requirementsOf("UPDATE t SET (a,b)=(b,a)");
  assert.deepEqual(list.features, []);
  assert.deepEqual(list.queryParts, []);
  assert.deepEqual(requirementsOf("UPDATE t SET (a,b)=(SELECT x,y FROM s WHERE s.id=t.id)").features, ["rowValues"]);
  const plain = requirementsOf("WITH c AS (SELECT id,x FROM s) UPDATE t SET a=(SELECT x FROM c WHERE c.id=t.id)");
  assert.deepEqual(plain.features, []);
  assert.deepEqual(plain.queryParts, ["cte", "source"]);
  assert.deepEqual(requirementsOf("WITH c AS (SELECT 1) UPDATE t SET a=1").queryParts, ["cte"]);
  const recursive = requirementsOf(
    "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<3) UPDATE t SET a=(SELECT max(n) FROM r)",
  );
  assert.ok(recursive.queryParts.includes("recursiveCte"));
  assert.deepEqual(requirementsOf("UPDATE t AS d SET a=1 WHERE d.id=1").features, ["updateFrom"]);
});

test("WITH UPDATE and row-value SET run on built runtimes without a parser", async () => {
  const catalog = {
    schema,
    queries: [
      { name: "seedt", sql: "INSERT INTO t VALUES(1,10,20),(2,11,21),(3,12,22)" },
      { name: "seeds", sql: "INSERT INTO s VALUES(1,100,200),(2,101,201)" },
      {
        name: "q",
        sql: "WITH c AS (SELECT id,x+?1 AS v FROM s) UPDATE t AS d SET (a,b)=(SELECT v,v*2 FROM c WHERE c.id=d.id) WHERE d.id IN (SELECT id FROM c) RETURNING id,a,b",
      },
      { name: "change", sql: "UPDATE s SET x=x+10" },
      { name: "swap", sql: "UPDATE t SET (a,b)=(b,a) WHERE id=?1 RETURNING id,a,b" },
    ],
  };
  const requirements = analyzeCatalogRequirements(catalog);
  assert.deepEqual(requirements.features, ["rowValues", "updateFrom"]);
  assert.ok(requirements.queryParts.includes("cte"));
  const dir = await mkdtemp(join(tmpdir(), "sqlike-update-with-profile-"));
  try {
    for (const mode of ["aot", "defined"] as const) {
      const built = await buildSqlikeRuntime(defineSqlike({ mode }), { catalog, outDir: join(dir, mode), minify: false });
      assert.deepEqual(built.requirements, requirements);
      const code = await readFile(join(built.directory, "runtime.js"), "utf8");
      assert.doesNotMatch(code, /function [^\n]*parse__statement\(/);
      const js = await import(pathToFileURL(join(built.directory, "runtime.js")).href);
      const wasm = (await WebAssembly.instantiate(await readFile(join(built.directory, "runtime.wasm")), {},
        { builtins: ["js-string"], importedStringConstants: "_" })).instance.exports;
      for (const [i, raw] of [js, wasm].entries()) {
        const db = mode === "aot" ? openCompiled(raw, buildCatalog(catalog).artifact)
          : await createDefinedDatabase(i === 0 ? raw : definedWasm(raw)).memory(buildDefinedCatalog(catalog));
        try {
          await db.execute("seedt"); await db.execute("seeds");
          assert.deepEqual((await db.execute("q", [1n])).rows, [[1n, 101n, 202n], [2n, 102n, 204n]]);
          await db.execute("change");
          assert.deepEqual((await db.execute("q", [0n])).rows, [[1n, 110n, 220n], [2n, 111n, 222n]]);
          assert.deepEqual((await db.execute("swap", [3n])).rows, [[3n, 22n, 12n]]);
        } finally { if ("close" in db && typeof db.close === "function") await db.close(); }
      }
    }
  } finally { await rm(dir, { recursive: true, force: true }); }
});

test("the baseline entry runs a row-value list and rejects the rest before writing", () => {
  const db = openSql(baseline as any);
  try {
    db.run("CREATE TABLE t(id INTEGER PRIMARY KEY,a,b)");
    db.run("INSERT INTO t VALUES(1,10,20),(2,11,21)");
    assert.deepEqual(db.values("UPDATE t SET (a,b)=(b,a) WHERE id=1 RETURNING *"), [[1n, 20n, 10n]]);
    for (const [sql, error] of [
      ["UPDATE t SET (a,b)=(SELECT 1,2) WHERE id=2", /^feature disabled: rowValues$/],
      ["WITH c AS (SELECT 5 AS v) UPDATE t SET a=(SELECT v FROM c) WHERE id=2", /^catalog capability disabled: query cte$/],
      ["WITH c AS (SELECT 5 AS v) UPDATE t SET a=7 WHERE id=2", /^catalog capability disabled: query cte$/],
      ["UPDATE t AS d SET a=1", /^feature disabled: updateFrom$/],
    ] as const)
      assert.throws(() => db.run(sql), (e: unknown) => e instanceof Error && error.test(e.message), sql);
    assert.deepEqual(db.values("SELECT * FROM t ORDER BY id"), [[1n, 20n, 10n], [2n, 11n, 21n]]);
  } finally {
    db.close();
  }
});
