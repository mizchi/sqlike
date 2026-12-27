// Compares the catalog formats an execute-only runtime could load: the JSON
// program of the portable AOT executor and the binary definitions of the
// defined runtime, each with the Cell JSON bind / result ABI and with the JS
// typed ABI. Only the JSON + Cell JSON runtime is a product configuration. The
// other three are built from a patched temporary copy of the sources so the
// four differ only in the catalog reader and the value boundary. None of them
// restores an image. See docs/internal/aot-catalog-format.md.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { brotliCompressSync, brotliDecompressSync, constants } from "node:zlib";
import { DatabaseSync } from "node:sqlite";
import { parseAst } from "vite";
import { buildSqlikeRuntime } from "./build-sqlike-runtime.ts";
import { buildCatalog } from "./aot-compiler.ts";
import { buildDefinedCatalog } from "./defined-compiler.ts";
import { minifyRuntime } from "./oxc-runtime.ts";
import { engineSourcePaths, sourceHashes } from "./measurement-manifest.ts";
import { defineSqlike, primaryKeyIndex, type SqlikeFeature } from "../src/sqlike-features.ts";
import type { SqlikeOptimizer } from "../src/sqlike-build-graph.ts";
import { aotBindings, aotValue } from "../src/aot-values.ts";
import type { CatalogSource } from "../src/aot-contract.ts";
import type { Value } from "../src/contract.ts";

const output = process.argv[2] ?? "measurements/catalog-format-comparison.json";
if (process.argv.length > 3) throw Error("usage: compare-catalog-formats.ts [report.json]");

const crud: CatalogSource = {
  schema: ["CREATE TABLE item(id INTEGER PRIMARY KEY,title TEXT,n INTEGER)"],
  queries: [
    { name: "create", sql: "INSERT INTO item VALUES(?,?,?)" },
    { name: "read", sql: "SELECT id,title,n FROM item WHERE id=?" },
    { name: "update", sql: "UPDATE item SET title=?,n=? WHERE id=?" },
    { name: "delete", sql: "DELETE FROM item WHERE id=?" },
  ],
};
const select: CatalogSource = { schema: [], queries: [{ name: "get", sql: "SELECT ? AS v" }] };
const id = 9007199254740993n;
const crudCalls: [string, Value[]][] = [
  ["create", [id, "日本語", 1.5]],
  ["read", [id]],
  ["update", ["changed", 2n, id]],
  ["read", [id]],
  ["delete", [id]],
  ["read", [id]],
];
// The same three catalogs as scripts/explore-aot-size.ts.
const cases: {
  name: string;
  catalog: CatalogSource;
  features: readonly SqlikeFeature[];
  optimizers?: readonly SqlikeOptimizer[];
  calls: [string, Value[]][];
}[] = [
  { name: "select-executor", catalog: select, features: [], optimizers: [], calls: [["get", [id]]] },
  { name: "crud-executor", catalog: crud, features: [], optimizers: [], calls: crudCalls },
  { name: "crud-vite-default", catalog: crud, features: [primaryKeyIndex], calls: crudCalls },
];

const work = await mkdtemp(join(tmpdir(), "sqlike-catalog-formats-"));
async function copySources(name: string) {
  const root = join(work, name);
  await mkdir(join(root, "packages"), { recursive: true });
  for (const p of ["sqlike", "litestream"])
    await cp(resolve("packages", p), join(root, "packages", p), {
      recursive: true,
      filter: (s) => !s.includes("/_build/") && !s.includes("/.mooncakes/"),
    });
  await cp(resolve("examples/aot"), join(root, "examples/aot"), { recursive: true });
  return root;
}
async function patch(path: string, edit: (text: string) => string) {
  const before = await readFile(path, "utf8");
  const after = edit(before);
  assert.notEqual(after, before, `patch did not apply: ${path}`);
  await writeFile(path, after);
}
const full = (root: string) => join(root, "packages/sqlike/src/full");
/** The JSON executor already drops image restore (CAP_API_SNAPSHOT); do the same here. */
async function openWithoutImage(root: string) {
  await patch(join(full(root), "aot.mbt"), (t) =>
    t.replace(
      /    if image != "" \{\n      if CAP_API_SNAPSHOT \{\n        aot_restore_checked\(result, image\)\n      \} else \{\n        raise sqlite_misuse\("AOT snapshot API is disabled"\)\n      \}\n    \}\n/,
      "    ignore(image)\n",
    ),
  );
  await patch(join(full(root), "binary_catalog.mbt"), (t) =>
    t.replace(
      /    if !image\.is_empty\(\) \{\n      defined_restore_checked\(db, image\)\n    \}\n/,
      "    ignore(image)\n",
    ) + "\n///|\npub fn defined_core(db : DefinedDatabase) -> AotDatabase {\n  db.core\n}\n",
  );
}
const executeExports = ["defined_open", "defined_info", "defined_execute", "defined_set_clock", "defined_seed_random"];
async function binaryCellSources() {
  const root = await copySources("binary-cell");
  await openWithoutImage(root);
  await patch(join(root, "packages/sqlike/src/defined/moon.pkg"), (t) =>
    t.replace(/"exports":\s*\[[^\]]+\]/g, `"exports": ${JSON.stringify(executeExports)}`),
  );
  return root;
}
// The typed entry's link exports are fixed; keep their names and leave the
// functions outside open / info / clock / random / execute_typed empty.
async function typedSources(kind: "json" | "binary") {
  const root = await copySources("typed-" + kind);
  await openWithoutImage(root);
  const path = join(root, "packages/sqlike/src/experimental-aot-typed/aot.mbt");
  const text = await readFile(path, "utf8");
  const helpers = text.slice(text.indexOf("///|\n/// The JS boundary"), text.indexOf("///|\npub fn values_typed"));
  const execute = text.slice(text.indexOf("///|\npub fn execute_typed"), text.indexOf("///|\npub fn copy_connection_state"));
  assert.ok(helpers.includes("fn typed_bindings") && execute.includes("aot_native_execute(db,"));
  const db = kind === "json" ? "@sqlike.AotDatabase" : "@sqlike.DefinedDatabase";
  const core = kind === "json" ? "db" : "@sqlike.defined_core(db)";
  const open = kind === "json"
    ? "pub fn open(program : String, image : String) -> @sqlike.AotDatabase {\n  @sqlike.aot_open(program, image)\n}"
    : 'pub fn open(schema : Bytes, statements : Bytes) -> @sqlike.DefinedDatabase {\n  @sqlike.defined_open(schema, statements, b"")\n}';
  const linked = (await readFile(join(root, "packages/sqlike/src/experimental-aot-typed/moon.pkg"), "utf8"))
    .match(/"exports":\s*\[([^\]]+)\]/)![1]!.match(/"[a-z_]+"/g)!.map((s) => JSON.parse(s) as string);
  const stubs = linked
    .filter((n) => !["open", "info", "execute_typed", "set_clock", "seed_random"].includes(n))
    .map((n) => `///|\npub fn ${n}() -> Unit {\n  ()\n}`)
    .join("\n\n");
  await writeFile(
    path,
    `///|\n${open}\n\n///|\npub fn info(db : ${db}) -> String {\n  @sqlike.${kind === "json" ? "aot" : "defined"}_info(db)\n}\n\n` +
      `///|\npub fn set_clock(db : ${db}, millis : String) -> String {\n  @sqlike.aot_set_clock(${core}, millis)\n}\n\n` +
      `///|\npub fn seed_random(seed : String) -> String {\n  @sqlike.aot_seed_random(seed)\n}\n\n` +
      helpers +
      execute.replace("db : @sqlike.AotDatabase", `db : ${db}`).replace("aot_native_execute(db,", `aot_native_execute(${core},`) +
      stubs + "\n",
  );
  return root;
}

function sizes(bytes: Uint8Array) {
  const compressed = brotliCompressSync(bytes, { params: { [constants.BROTLI_PARAM_QUALITY]: 11 } });
  assert.deepEqual(new Uint8Array(brotliDecompressSync(compressed)), new Uint8Array(bytes));
  return { bytes: bytes.length, brotli: compressed.length };
}
// Unminified function-body bytes by what the function does. These locate the
// readers; they are not additive compressed attribution.
const groups: [string, RegExp][] = [
  ["programJsonReader", /FromJson/],
  ["programJsonWriter", /ToJson/],
  ["binaryReader", /Binary4read|binary__(reader|program|value|hex|id)/],
  ["coreJson", /PC14json|json__/],
  ["strconv", /7strconv/],
  ["sha256", /6crypto/],
];
function rawGroups(code: string) {
  const result: Record<string, number> = { total: 0 };
  for (const node of parseAst(code).body as { type: string; start: number; end: number; id?: { name?: string }; declarations?: { id?: { name?: string } }[] }[]) {
    const name = node.type === "VariableDeclaration" ? node.declarations?.[0]?.id?.name : node.id?.name;
    const bytes = node.end - node.start;
    result.total! += bytes;
    const group = name && groups.find(([, re]) => re.test(name))?.[0];
    if (group) result[group] = (result[group] ?? 0) + bytes;
  }
  return result;
}

type Variant = "json-cell" | "binary-cell" | "json-typed" | "binary-typed";
const sources: Record<Variant, string> = {
  "json-cell": resolve("."),
  "binary-cell": await binaryCellSources(),
  "json-typed": await typedSources("json"),
  "binary-typed": await typedSources("binary"),
};
const rows = [];
try {
  for (const sample of cases) {
    for (const variant of Object.keys(sources) as Variant[]) {
      const typed = variant.endsWith("typed");
      const binary = variant.startsWith("binary");
      const directory = join(work, "out", sample.name, variant);
      const built = await buildSqlikeRuntime(
        defineSqlike({ mode: variant === "binary-cell" ? "defined" : "aot", features: sample.features }),
        {
          outDir: directory,
          catalog: sample.catalog,
          optimizers: sample.optimizers,
          ...(variant === "json-cell" ? { apiCapabilities: [] } : {}),
          ...(typed ? { nativeResults: true } : { targets: ["js", "wasm-gc"] as const }),
          minify: false,
          sourceRoot: sources[variant],
        },
      );
      const raw = await readFile(join(directory, "runtime.js"), "utf8");
      const code = await minifyRuntime(join(directory, "runtime.js"), built.exports);
      await writeFile(join(directory, "min.js"), code);
      const engine = await import(pathToFileURL(join(directory, "min.js")).href);
      const defined = binary ? buildDefinedCatalog(sample.catalog) : undefined;
      const program = binary ? undefined : buildCatalog(sample.catalog).artifact;
      const db = typed
        ? binary ? engine.open(defined!.schema, defined!.statements) : engine.open(program, "")
        : binary
          ? engine.defined_open(defined!.schema, defined!.statements, new Uint8Array())
          : engine.aot_open(program, "");
      const info = JSON.parse(typed ? engine.info(db) : binary ? engine.defined_info(db) : engine.aot_info(db));
      assert.equal(info.error, undefined, `${sample.name}/${variant}: ${info.error}`);
      const execute = (name: string, params: Value[]) => {
        if (typed) {
          const result = engine.execute_typed(db, name, params);
          if (result instanceof Error || result?.error) throw Error(String(result.error ?? result));
          return result as { rows: Value[][]; changes: number };
        }
        const text = (binary ? engine.defined_execute : engine.aot_execute)(db, name, aotBindings(params));
        const result = JSON.parse(text);
        if (result.error) throw Error(result.error);
        return { ...result, rows: result.rows.map((row: never[]) => row.map(aotValue)) } as { rows: Value[][]; changes: number };
      };
      const oracle = new DatabaseSync(":memory:");
      try {
        for (const ddl of sample.catalog.schema) oracle.exec(ddl);
        for (const [name, params] of sample.calls) {
          const stmt = oracle.prepare(sample.catalog.queries.find((q) => q.name === name)!.sql);
          stmt.setReadBigInts(true);
          stmt.setReturnArrays(true);
          const result = execute(name, params);
          if (stmt.columns().length) assert.deepEqual(result.rows, stmt.all(...(params as never[])), `${sample.name}/${variant} ${name}`);
          else assert.equal(result.changes, Number(stmt.run(...(params as never[])).changes), `${sample.name}/${variant} ${name}`);
        }
      } finally {
        oracle.close();
      }
      let wasm;
      if (!typed) wasm = sizes(await readFile(join(directory, "runtime.wasm")));
      rows.push({
        catalog: sample.name,
        variant,
        exports: built.exports,
        js: sizes(Buffer.from(code)),
        ...(wasm ? { wasm } : {}),
        rawGroups: rawGroups(raw),
      });
    }
  }
} finally {
  await rm(work, { recursive: true, force: true });
}
await mkdir(resolve(output, ".."), { recursive: true });
await writeFile(
  output,
  JSON.stringify(
    {
      format: "sqlike-catalog-format-comparison@1",
      measuredAt: new Date().toISOString(),
      node: process.version,
      moon: execFileSync("moon", ["version", "--all", "--no-path"], { encoding: "utf8" }).trim(),
      scope:
        "Execute-only engines without image restore. json-cell is the portable AOT executor (apiCapabilities []). binary-cell is the defined runtime linked with its five execute exports. json-typed and binary-typed are the JS typed-ABI entry reduced to open / info / set_clock / seed_random / execute_typed, built from a patched temporary copy. OXC minify and Brotli quality 11 per file; Wasm GC files are as linked. rawGroups are unminified function-body bytes, not additive compressed attribution.",
      verification:
        "Every JS engine ran the catalog against native node:sqlite, including exact int64 parameters and CRUD state transitions.",
      sources: sourceHashes([
        ...engineSourcePaths(), "scripts/compare-catalog-formats.ts", "scripts/build-sqlike-runtime.ts",
        "scripts/oxc-runtime.ts", "scripts/aot-compiler.ts", "scripts/defined-compiler.ts",
        "src/sqlike-build-plan.ts", "src/sqlike-build-graph.json", "src/aot-values.ts",
      ]),
      rows,
    },
    null,
    2,
  ) + "\n",
);
console.table(rows.map((r) => ({ catalog: r.catalog, variant: r.variant, js: r.js.bytes, brotli: r.js.brotli, wasm: r.wasm?.bytes })));
