import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  compareSizes,
  failedSizes,
  sizeAllowance,
  sizeBudgetFormat,
  sizeReport,
  updatedSizeBudget,
  validateSizeBudget,
  type SizeBudget,
} from "../scripts/size-budget.ts";

const budget: SizeBudget = {
  format: sizeBudgetFormat,
  tolerance: { ratio: 0.01, bytes: 100 },
  toolchain: { node: "v1", moonc: "v2" },
  artifacts: {
    "big/js": { raw: 100_000, brotli: 20_000 },
    "small/wasm": { raw: 2_000, brotli: 1_000 },
  },
};

test("growth past the larger of the ratio and the byte allowance fails", () => {
  assert.equal(sizeAllowance(100_000, budget.tolerance), 1_000);
  assert.equal(sizeAllowance(2_000, budget.tolerance), 100);
  assert.equal(sizeAllowance(10_001, budget.tolerance), 101);
  const status = (big: { raw: number; brotli: number }) =>
    compareSizes(budget, { "big/js": big, "small/wasm": { raw: 2_000, brotli: 1_000 } })[0]!
      .status;
  assert.equal(status({ raw: 101_000, brotli: 20_200 }), "ok");
  assert.equal(status({ raw: 101_001, brotli: 20_000 }), "over");
  assert.equal(status({ raw: 100_000, brotli: 20_201 }), "over");
  // A metric over budget fails even when the other shrank.
  assert.equal(status({ raw: 90_000, brotli: 20_201 }), "over");
  assert.equal(status({ raw: 98_999, brotli: 20_000 }), "under");
  assert.equal(status({ raw: 99_000, brotli: 19_800 }), "ok");
});

test("artifacts missing from the build or the budget fail, and so do smaller ones", () => {
  const rows = compareSizes(budget, {
    "big/js": { raw: 50_000, brotli: 10_000 },
    "new/js": { raw: 1, brotli: 1 },
  });
  assert.deepEqual(
    rows.map((r) => [r.artifact, r.status]),
    [
      ["big/js", "under"],
      ["small/wasm", "missing"],
      ["new/js", "new"],
    ],
  );
  assert.deepEqual(
    failedSizes(rows).map((r) => r.artifact),
    ["big/js", "small/wasm", "new/js"],
  );
  assert.deepEqual(
    failedSizes(compareSizes(budget, {
      "big/js": { raw: 99_000, brotli: 19_800 },
      "small/wasm": { raw: 2_100, brotli: 900 },
    })),
    [],
  );
});

test("an update records exactly the current artifacts and keeps the tolerance", () => {
  const current = { "big/js": { raw: 7, brotli: 3 } };
  const next = updatedSizeBudget(budget, current, { node: "v9", moonc: "v2" });
  assert.deepEqual(next, {
    format: sizeBudgetFormat,
    tolerance: budget.tolerance,
    toolchain: { node: "v9", moonc: "v2" },
    artifacts: current,
  });
  assert.deepEqual(failedSizes(compareSizes(next, current)), []);
});

test("the report shows sizes, signed changes, statuses and toolchain drift", () => {
  const rows = compareSizes(budget, {
    "big/js": { raw: 102_400, brotli: 20_000 },
    "small/wasm": { raw: 1_000, brotli: 1_000 },
  });
  const report = sizeReport(budget, rows, { node: "v1", moonc: "v3" });
  assert.match(report, /\| big\/js \| 100\.00 KiB \| \+2,400 B \(\+2\.40%\) \| 19\.53 KiB \| ±0 B \(±0\.00%\) \| \*\*over budget\*\* \|/);
  assert.match(report, /\| small\/wasm \| 0\.98 KiB \| -1,000 B \(-50\.00%\) \|.*\*\*smaller: record it\*\* \|/);
  assert.match(report, /1\.00% or 100 B/);
  assert.match(report, /recorded with moonc v2; this build used moonc v3/);
  assert.doesNotMatch(sizeReport(budget, rows, budget.toolchain), /recorded with/);
  // An update reports what it recorded instead of what would fail.
  const recorded = sizeReport(budget, rows, budget.toolchain, { update: true });
  assert.match(recorded, /\| big\/js \|.*\| recorded \|/);
  assert.match(recorded, /\| small\/wasm \|.*\| recorded \|/);
  assert.doesNotMatch(recorded, /over budget|record it/);
});

test("malformed budgets are rejected", () => {
  for (const bad of [
    { ...budget, format: "other" },
    { ...budget, tolerance: { ratio: 1, bytes: 0 } },
    { ...budget, tolerance: { ratio: 0.01, bytes: -1 } },
    { ...budget, artifacts: { "x/js": { raw: 0, brotli: 1 } } },
    { ...budget, artifacts: { "x/js": { raw: 1.5, brotli: 1 } } },
  ])
    assert.throws(() => validateSizeBudget(bad));
  assert.equal(validateSizeBudget(budget), budget);
});

test("the recorded budget is valid and covers JS and Wasm for each watched engine, and JS alone for the typed ABI", () => {
  const recorded = validateSizeBudget(
    JSON.parse(readFileSync("size-budget.json", "utf8")),
  );
  const names = Object.keys(recorded.artifacts);
  const profiles = [...new Set(names.map((n) => n.split("/")[0]!))];
  assert.ok(profiles.length >= 5);
  assert.deepEqual(
    names,
    profiles.flatMap((p) =>
      p.endsWith("-typed") ? [`${p}/js`] : [`${p}/js`, `${p}/wasm`],
    ),
  );
  assert.deepEqual(Object.keys(recorded.toolchain).sort(), ["moonc", "node"]);
});
