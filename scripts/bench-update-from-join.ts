import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { cpus } from "node:os";
import { createHash } from "node:crypto";
import { NodeDatabase } from "../adapters/node-database.ts";
import { aotBindings, aotValue } from "../src/aot-values.ts";
import type { Value } from "../src/contract.ts";
import { engineSourcePaths, sourceHashes, fileHash } from "./measurement-manifest.ts";

// General UPDATE FROM joins beside the IPK lookup control. A source with a
// UNIQUE secondary index is left out: importing it checks each row by a scan.
const args = process.argv.slice(2);
for (const arg of args) assert.match(arg, /^(--before-dir=.+|--output=.+|--rows=[0-9,]+)$/);
const option = (name: string) => args.find((a) => a.startsWith(`--${name}=`))?.slice(name.length + 3);
const before = option("before-dir"),
  output = option("output") ?? "measurements/update-from-join-current.json",
  sizes = (option("rows") ?? "1000,5000,100000").split(",").map(Number);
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
const target = "CREATE TABLE t(id INTEGER PRIMARY KEY,k TEXT,n INTEGER)";
const shapes = [
  { name: "ipk lookup", source: "CREATE TABLE s(id INTEGER PRIMARY KEY,k TEXT,n INTEGER)", query: "UPDATE t SET n=s.n+?1 FROM s WHERE t.id=s.id" },
  { name: "text column", source: "CREATE TABLE s(id INTEGER PRIMARY KEY,k TEXT,n INTEGER)", query: "UPDATE t SET n=s.n+?1 FROM s WHERE t.k=s.k" },
  { name: "text column + CASE", source: "CREATE TABLE s(id INTEGER PRIMARY KEY,k TEXT,n INTEGER)", query: "UPDATE t SET n=CASE WHEN s.n>50 THEN s.n+?1 ELSE t.n END FROM s WHERE t.k=s.k" },
  { name: "aggregate subquery", source: "CREATE TABLE s(id INTEGER PRIMARY KEY,k TEXT,n INTEGER)", query: "UPDATE t SET n=d.total+?1 FROM (SELECT k,sum(n) AS total FROM s GROUP BY k) AS d WHERE t.k=d.k" },
  { name: "WITHOUT ROWID source key", source: "CREATE TABLE s(k TEXT PRIMARY KEY,id INTEGER,n INTEGER) WITHOUT ROWID", query: "UPDATE t SET n=s.n+?1 FROM s WHERE t.k=s.k" },
];
const observe = "SELECT count(*),sum(n),changes() FROM t";
const results = [], fixtures = [];
function measure(run: (delta: bigint) => void) {
  run(0n);
  const samples = [1n, 2n, 3n].map((delta) => {
    const start = performance.now();
    run(delta);
    return { delta: Number(delta), milliseconds: performance.now() - start };
  });
  return { samples, medianMilliseconds: samples.map((s) => s.milliseconds).sort((a, b) => a - b)[1]! };
}
for (const rows of sizes) {
  for (const shape of shapes) {
    const native = new NodeDatabase(":memory:");
    try {
      [target, shape.source].forEach((sql) => native.raw.exec(sql));
      native.transaction(() => {
        const t = native.raw.prepare("INSERT INTO t(id,k,n) VALUES(?,?,0)");
        const s = native.raw.prepare("INSERT INTO s(id,k,n) VALUES(?,?,?)");
        for (let i = 1; i <= rows; i++) {
          t.run(BigInt(i), `k${i}`);
          s.run(BigInt(i), `k${i}`, BigInt(i % 100));
        }
      });
      const bytes = native.raw.serialize(), image = Buffer.from(bytes).toString("base64");
      fixtures.push({ rows, shape: shape.name, sqliteImageSHA256: createHash("sha256").update(bytes).digest("hex") });
      const statement = native.raw.prepare(shape.query);
      const plan = native.raw.prepare("EXPLAIN QUERY PLAN " + shape.query).all(0).map((row) => String(row.detail));
      results.push({ rows, shape: shape.name, engine: "sqlite/prepared", plan, ...measure((delta) => { statement.run(delta); }) });
      const oracle = native.raw.prepare(observe);
      oracle.setReadBigInts(true);
      oracle.setReturnArrays(true);
      const expected = oracle.all();
      for (const { engine, api } of runtimes) {
        // The baseline groups by a linear search over the groups seen so far:
        // 100k distinct keys would take hours, so that pair is recorded unrun.
        if (engine.startsWith("before/") && shape.name === "aggregate subquery" && rows > 5000) {
          results.push({ rows, shape: shape.name, engine, skipped: "baseline GROUP BY is quadratic in distinct keys" });
          continue;
        }
        const db = api.database_open();
        checked(api.database_import_sqlite_base64(db, image));
        const prepared = api.database_prepare(db, shape.query);
        try {
          const timing = measure((delta) => {
            checked(api.database_prepared_exec(prepared, aotBindings([delta]), false, true));
          });
          const actual: Value[][] = checked(api.database_query_values(db, observe, "[]")).rows.map((row: any[]) => row.map(aotValue));
          assert.deepEqual(actual, expected);
          results.push({ rows, shape: shape.name, engine, ...timing });
        } catch (error) {
          // Only the frozen baseline may stop at its explicit join limit.
          assert.ok(engine.startsWith("before/"), String(error));
          assert.match(String(error), /UPDATE FROM join resource limit/);
          results.push({ rows, shape: shape.name, engine, error: "UPDATE FROM join resource limit" });
        }
        (globalThis as { gc?: () => void }).gc?.();
      }
    } finally {
      native.close();
    }
  }
}
writeFileSync(output, JSON.stringify({
  format: "sqlike-update-from-join@1",
  measuredAt: new Date().toISOString(),
  node: process.version,
  cpu: cpus()[0]?.model,
  scope: "Node in-memory prepared SQL; one-to-one joins on the IPK or on a unique TEXT column without an index; all targets updated; no RETURNING; warmup then three single-statement samples with changing bindings; setup, import, preparation and verification excluded; no persistence or RPC",
  target,
  shapes,
  observe,
  fixtures,
  results,
  ...(before ? { baselineSources: JSON.parse(readFileSync(`${before}/sources.json`, "utf8")) } : {}),
  artifacts: Object.fromEntries(files.map(([, path]) => [path, fileHash(path)])),
  sources: sourceHashes([...engineSourcePaths(), "scripts/bench-update-from-join.ts"]),
}, null, 2) + "\n");
console.table(results.map((r) => ({
  rows: r.rows,
  shape: r.shape,
  engine: r.engine,
  milliseconds: "medianMilliseconds" in r ? r.medianMilliseconds.toFixed(2) : "error" in r ? r.error : "skipped",
})));
