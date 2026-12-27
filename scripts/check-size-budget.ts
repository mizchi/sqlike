import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { appendFile, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { brotliCompressSync, brotliDecompressSync, constants } from "node:zlib";
import { buildSqlikeRuntime } from "./build-sqlike-runtime.ts";
import {
  allSqlikeFeatures,
  baselineSqlike,
  defineSqlike,
  fullSqlike,
  primaryKeyIndex,
} from "../src/sqlike-features.ts";
import {
  compareSizes,
  failedSizes,
  sizeBudgetFormat,
  sizeReport,
  updatedSizeBudget,
  validateSizeBudget,
  type SizeBudget,
  type SizeBytes,
} from "./size-budget.ts";

// Builds the watched engines from the sources, as an application build would,
// and holds their JS / Wasm sizes to size-budget.json. `--update` records the
// current sizes instead, so growth shows in the pull request that causes it.
const budgetPath = "size-budget.json",
  outDir = "generated/size-budget";
const args = process.argv.slice(2);
assert.ok(
  args.every((a) => a === "--update"),
  "usage: check-size-budget.ts [--update]",
);
const update = args.includes("--update");

const crud = {
  schema: ["CREATE TABLE item(id INTEGER PRIMARY KEY,title TEXT,n INTEGER)"],
  queries: [
    { name: "create", sql: "INSERT INTO item VALUES(?,?,?)" },
    { name: "read", sql: "SELECT id,title,n FROM item WHERE id=?" },
    { name: "update", sql: "UPDATE item SET title=?,n=? WHERE id=?" },
    { name: "delete", sql: "DELETE FROM item WHERE id=?" },
  ],
};
const execution = allSqlikeFeatures.filter(
  (f) => !["binarySync", "sqlitePages", "ltx"].includes(f.name),
);
const profiles = [
  // Dynamic SQL with every implemented feature (`@mizchi/sqlike/runtime` full).
  { name: "full", profile: fullSqlike(), options: {} },
  // Dynamic SQL with the default entry's features.
  { name: "baseline", profile: baselineSqlike(), options: {} },
  // Binary catalogs with every execution feature (`@mizchi/sqlike/defined`).
  {
    name: "defined",
    profile: defineSqlike({ mode: "defined", features: execution }),
    options: {},
  },
  // Portable AOT with every feature but SQLite pages.
  {
    name: "aot",
    profile: defineSqlike({
      mode: "aot",
      features: fullSqlike("aot")
        .features.filter((n) => n !== "sqlitePages")
        .map((name) => ({ name })),
    }),
    options: {},
  },
  // Portable AOT trimmed to a four-query CRUD catalog: shared code shows here.
  {
    name: "aot-crud",
    profile: defineSqlike({ mode: "aot", features: [primaryKeyIndex] }),
    options: { catalog: crud },
  },
  // Execute-only binary definitions of the same catalog: the typed JS entry
  // that Vite's `catalogFormat: "binary"` builds, and the Cell JSON exports.
  {
    name: "defined-crud-typed",
    profile: defineSqlike({ mode: "defined", features: [primaryKeyIndex] }),
    options: { catalog: crud, nativeResults: true },
  },
  {
    name: "defined-crud",
    profile: defineSqlike({ mode: "defined", features: [primaryKeyIndex] }),
    options: { catalog: crud, apiCapabilities: [] },
  },
];

function brotli(bytes: Uint8Array) {
  const compressed = brotliCompressSync(bytes, {
    params: { [constants.BROTLI_PARAM_QUALITY]: 11 },
  });
  assert.deepEqual(brotliDecompressSync(compressed), Buffer.from(bytes));
  return compressed.length;
}
const moonc = execFileSync("moon", ["version", "--all"], { encoding: "utf8" })
  .split("\n")
  .find((l) => l.startsWith("moonc "))
  ?.split(/\s+/)[1];
assert.ok(moonc, "moonc version not found");
const toolchain = { node: process.version, moonc };

await rm(outDir, { recursive: true, force: true });
const current: Record<string, SizeBytes> = {};
for (const { name, profile, options } of profiles) {
  const directory = join(outDir, name);
  await buildSqlikeRuntime(profile, { outDir: directory, ...options });
  // The typed ABI links for JS only; such profiles end in "-typed".
  for (const target of "nativeResults" in options ? ["js"] : ["js", "wasm"]) {
    const bytes = await readFile(join(directory, `runtime.${target}`));
    current[`${name}/${target}`] = { raw: bytes.length, brotli: brotli(bytes) };
  }
}

const budget: SizeBudget =
  update && !existsSync(budgetPath)
    ? {
        format: sizeBudgetFormat,
        tolerance: { ratio: 0.005, bytes: 512 },
        toolchain: {},
        artifacts: {},
      }
    : validateSizeBudget(JSON.parse(await readFile(budgetPath, "utf8")));
const rows = compareSizes(budget, current);
const report = sizeReport(budget, rows, toolchain, { update });
const title = update
  ? "JS / Wasm sizes recorded in size-budget.json"
  : "JS / Wasm size budget";
console.log(`${title}\n\n${report}`);
if (process.env.GITHUB_STEP_SUMMARY)
  await appendFile(process.env.GITHUB_STEP_SUMMARY, `## ${title}\n\n${report}\n`);
await mkdir(outDir, { recursive: true });
await writeFile(
  join(outDir, "report.json"),
  JSON.stringify({ toolchain, budget, current, rows }, null, 2) + "\n",
);
if (update) {
  await writeFile(
    budgetPath,
    JSON.stringify(updatedSizeBudget(budget, current, toolchain), null, 2) +
      "\n",
  );
} else if (failedSizes(rows).length) {
  console.error(
    `\n${failedSizes(rows)
      .map((r) => r.artifact)
      .join(", ")}: outside the size budget. ` +
      "Make a growth smaller if it is not intended, then run `just size-update` " +
      "and commit size-budget.json, for a shrink as well as an accepted growth.",
  );
  process.exitCode = 1;
}
