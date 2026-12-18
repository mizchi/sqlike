import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { cpus } from "node:os";
import { createHash } from "node:crypto";
import { NodeDatabase } from "../adapters/node-database.ts";
import { aotBindings, aotValue } from "../src/aot-values.ts";
import type { ResultCell, Value } from "../src/contract.ts";
import { engineSourcePaths, sourceHashes, fileHash } from "./measurement-manifest.ts";

// UNIQUE conflict checks on a table with a UNIQUE TEXT column. The baseline
// scans every row per check: its import alone is quadratic, so it stops at
// --before-limit rows. "quadratic" marks the shapes that check every row.
const args = process.argv.slice(2);
for (const arg of args) assert.match(arg, /^(--before-dir=.+|--output=.+|--rows=[0-9,]+|--before-limit=[0-9]+)$/);
const option = (name: string) => args.find((a) => a.startsWith(`--${name}=`))?.slice(name.length + 3);
const before = option("before-dir"),
  output = option("output") ?? "measurements/unique-conflict-current.json",
  sizes = (option("rows") ?? "1000,5000,10000,50000").split(",").map(Number),
  beforeLimit = Number(option("before-limit") ?? "5000");
const files: [string, string][] = [
  ...(before ? ([["before/js", `${before}/full.js`], ["before/wasm", `${before}/full.wasm`]] as [string, string][]) : []),
  [before ? "after/js" : "js", "_build/js/release/build/mizchi/sqlike/full/full.js"],
  [before ? "after/wasm" : "wasm", "_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"],
];
type Runtime = typeof import("../_build/js/release/build/mizchi/sqlike/full/full.js");
const runtimes: { engine: string; api: Runtime }[] = [];
for (const [engine, path] of files) {
  const api = path.endsWith(".wasm")
    ? (await WebAssembly.instantiate(readFileSync(path), {}, { builtins: ["js-string"], importedStringConstants: "_" })).instance.exports
    : await import(pathToFileURL(resolve(path)).href);
  runtimes.push({ engine, api: api as unknown as Runtime });
}
function checked(text: string) {
  const result = JSON.parse(text);
  if (result.error) throw Error(result.error);
  return result;
}
const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT UNIQUE,b INTEGER)",
  "CREATE TABLE c(id INTEGER PRIMARY KEY,a TEXT UNIQUE,b INTEGER)",
];
// Each shape runs once on a fresh import: its first conflict check is cold.
const shapes: { name: string; quadratic: boolean; statements: (rows: number) => string[] }[] = [
  { name: "import", quadratic: true, statements: () => [] },
  { name: "one INSERT", quadratic: false, statements: (rows) => [`INSERT INTO t VALUES(${rows + 1},'new',0)`] },
  { name: "1000 one-row INSERTs", quadratic: false, statements: (rows) => Array.from({ length: 1000 }, (_, i) => `INSERT INTO t VALUES(${rows + i + 1},'n${i}',${i})`) },
  { name: "UPDATE every key", quadratic: true, statements: () => ["UPDATE t SET a=a||'x'"] },
  { name: "CREATE UNIQUE INDEX", quadratic: true, statements: () => ["CREATE UNIQUE INDEX tb ON t(b)"] },
  { name: "INSERT SELECT", quadratic: true, statements: () => ["INSERT INTO c SELECT * FROM t"] },
];
const observe = "SELECT count(*),sum(length(a)),sum(b) FROM t;SELECT count(*) FROM c";
type Result = { rows: number; shape: string; engine: string } & ({ milliseconds: number } | { skipped: string });
const results: Result[] = [], fixtures: { rows: number; sqliteImageSHA256: string }[] = [];
// Warm each runtime's JIT on a small image first; nothing here is recorded.
{
  const native = new NodeDatabase(":memory:");
  schema.forEach((sql) => native.raw.exec(sql));
  for (let i = 1; i <= 200; i++) native.raw.exec(`INSERT INTO t VALUES(${i},'w${i}',${i})`);
  const image = Buffer.from(native.raw.serialize()).toString("base64");
  native.close();
  for (const { api } of runtimes) {
    for (const shape of shapes) {
      const db = api.database_open();
      checked(api.database_import_sqlite_base64(db, image));
      for (const sql of shape.statements(200).slice(0, 50)) {
        checked(api.database_prepared_exec(api.database_prepare(db, sql), aotBindings([]), false, true));
      }
    }
  }
}
for (const rows of sizes) {
  const native = new NodeDatabase(":memory:");
  try {
    schema.forEach((sql) => native.raw.exec(sql));
    native.transaction(() => {
      const t = native.raw.prepare("INSERT INTO t(id,a,b) VALUES(?,?,?)");
      for (let i = 1; i <= rows; i++) t.run(BigInt(i), `k${i}`, BigInt(i));
    });
    const bytes = native.raw.serialize(), image = Buffer.from(bytes).toString("base64");
    fixtures.push({ rows, sqliteImageSHA256: createHash("sha256").update(bytes).digest("hex") });
    for (const shape of shapes) {
      const oracle = new NodeDatabase(":memory:");
      let expected: Value[][][];
      try {
        const importStart = performance.now();
        oracle.raw.deserialize(bytes);
        const importMilliseconds = performance.now() - importStart;
        const start = performance.now();
        for (const sql of shape.statements(rows)) oracle.raw.exec(sql);
        const milliseconds = shape.name === "import" ? importMilliseconds : performance.now() - start;
        results.push({ rows, shape: shape.name, engine: "sqlite", milliseconds });
        expected = observe.split(";").map((sql) => {
          const s = oracle.raw.prepare(sql);
          s.setReadBigInts(true);
          s.setReturnArrays(true);
          return s.all() as unknown as Value[][];
        });
      } finally {
        oracle.close();
      }
      for (const { engine, api } of runtimes) {
        // The baseline's import alone is quadratic, so every shape needs it.
        if (engine.startsWith("before/") && rows > beforeLimit) {
          results.push({ rows, shape: shape.name, engine, skipped: "baseline import scans every row per check" });
          continue;
        }
        const db = api.database_open();
        const importStart = performance.now();
        checked(api.database_import_sqlite_base64(db, image));
        const importMilliseconds = performance.now() - importStart;
        const start = performance.now();
        for (const sql of shape.statements(rows)) {
          checked(api.database_prepared_exec(api.database_prepare(db, sql), aotBindings([]), false, true));
        }
        const milliseconds = shape.name === "import" ? importMilliseconds : performance.now() - start;
        const actual = observe.split(";").map((sql) =>
          checked(api.database_query_values(db, sql, "[]")).rows.map((row: ResultCell[]) => row.map(aotValue)));
        assert.deepEqual(actual, expected, `${engine} ${shape.name} ${rows}`);
        results.push({ rows, shape: shape.name, engine, milliseconds });
        (globalThis as { gc?: () => void }).gc?.();
      }
    }
  } finally {
    native.close();
  }
}
writeFileSync(output, JSON.stringify({
  format: "sqlike-unique-conflict@1",
  measuredAt: new Date().toISOString(),
  node: process.version,
  cpu: cpus()[0]?.model,
  scope: "Node in-memory SQL on an imported SQLite image; t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, b INTEGER) with distinct keys; each shape runs once on a fresh import, whose own validation of every row has already built the sorted index copy that the timed checks use; import time is measured alone; preparation of each statement included; no persistence or RPC",
  schema,
  shapes: shapes.map(({ name, quadratic, statements }) => ({ name, quadratic, example: statements(1000).slice(0, 2) })),
  observe,
  beforeLimit,
  fixtures,
  results,
  ...(before ? { baselineSources: JSON.parse(readFileSync(`${before}/sources.json`, "utf8")) } : {}),
  artifacts: Object.fromEntries(files.map(([, path]) => [path, fileHash(path)])),
  sources: sourceHashes([...engineSourcePaths(), "scripts/bench-unique-conflict.ts"]),
}, null, 2) + "\n");
console.table(results.map((r) => ({
  rows: r.rows,
  shape: r.shape,
  engine: r.engine,
  milliseconds: "milliseconds" in r ? r.milliseconds.toFixed(2) : r.skipped,
})));
