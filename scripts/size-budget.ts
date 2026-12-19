import assert from "node:assert/strict";

/** Recorded JS / Wasm engine sizes that CI holds each build to. */
export const sizeBudgetFormat = "sqlike-size-budget@1";

export interface SizeBytes {
  raw: number;
  brotli: number;
}
export interface SizeTolerance {
  /** Growth allowed over a recorded size, as a fraction of it. */
  ratio: number;
  /** Growth always allowed, for small sizes and toolchain noise. */
  bytes: number;
}
export interface SizeBudget {
  format: typeof sizeBudgetFormat;
  tolerance: SizeTolerance;
  /** The toolchain the sizes were recorded with. */
  toolchain: Record<string, string>;
  /** `<profile>/<target>` to the size recorded for it. */
  artifacts: Record<string, SizeBytes>;
}
/**
 * Every status but `ok` fails the check. `under` fails too, so that the record
 * follows each shrink and later growth cannot spend the space it freed.
 */
export type SizeStatus = "ok" | "over" | "under" | "new" | "missing";
export interface SizeComparison {
  artifact: string;
  budget?: SizeBytes;
  current?: SizeBytes;
  status: SizeStatus;
}

const metrics = ["raw", "brotli"] as const;

export function validateSizeBudget(value: unknown): SizeBudget {
  const budget = value as SizeBudget;
  assert.equal(budget?.format, sizeBudgetFormat, "unknown size budget format");
  const { ratio, bytes } = budget.tolerance ?? {};
  assert.ok(
    Number.isFinite(ratio) && ratio >= 0 && ratio < 1,
    "size budget tolerance.ratio must be in [0, 1)",
  );
  assert.ok(
    Number.isSafeInteger(bytes) && bytes >= 0,
    "size budget tolerance.bytes must be a non-negative integer",
  );
  assert.ok(budget.toolchain && typeof budget.toolchain === "object");
  for (const [name, size] of Object.entries(budget.artifacts ?? {}))
    for (const metric of metrics)
      assert.ok(
        Number.isSafeInteger(size?.[metric]) && size[metric] > 0,
        `size budget ${name}.${metric} must be a positive integer`,
      );
  return budget;
}

/** Bytes a size recorded as `size` may grow before the check fails. */
export function sizeAllowance(size: number, tolerance: SizeTolerance) {
  return Math.max(Math.ceil(size * tolerance.ratio), tolerance.bytes);
}

/** Every budgeted artifact first, in budget order, then the unbudgeted ones. */
export function compareSizes(
  budget: SizeBudget,
  current: Readonly<Record<string, SizeBytes>>,
): SizeComparison[] {
  const names = [
    ...Object.keys(budget.artifacts),
    ...Object.keys(current).filter((n) => !(n in budget.artifacts)),
  ];
  return names.map((artifact) => {
    const recorded = budget.artifacts[artifact],
      measured = current[artifact];
    if (!measured)
      return { artifact, budget: recorded, status: "missing" as const };
    if (!recorded)
      return { artifact, current: measured, status: "new" as const };
    const delta = (m: (typeof metrics)[number]) => measured[m] - recorded[m];
    const allowed = (m: (typeof metrics)[number]) =>
      sizeAllowance(recorded[m], budget.tolerance);
    const status: SizeStatus = metrics.some((m) => delta(m) > allowed(m))
      ? "over"
      : metrics.some((m) => -delta(m) > allowed(m))
        ? "under"
        : "ok";
    return { artifact, budget: recorded, current: measured, status };
  });
}

export const failedSizes = (rows: readonly SizeComparison[]) =>
  rows.filter((r) => r.status !== "ok");

/** The budget with each artifact's recorded size replaced by its current one. */
export function updatedSizeBudget(
  budget: SizeBudget,
  current: Readonly<Record<string, SizeBytes>>,
  toolchain: Record<string, string>,
): SizeBudget {
  return {
    format: sizeBudgetFormat,
    tolerance: budget.tolerance,
    toolchain: { ...toolchain },
    artifacts: Object.fromEntries(
      Object.entries(current).map(([n, s]) => [
        n,
        { raw: s.raw, brotli: s.brotli },
      ]),
    ),
  };
}

const kib = (bytes: number) => `${(bytes / 1024).toFixed(2)} KiB`;
function change(current: number, recorded: number) {
  const delta = current - recorded;
  const sign = delta > 0 ? "+" : delta < 0 ? "-" : "±";
  const percent = ((Math.abs(delta) / recorded) * 100).toFixed(2);
  return `${sign}${Math.abs(delta).toLocaleString("en-US")} B (${sign}${percent}%)`;
}
const statusLabel: Record<SizeStatus, string> = {
  ok: "ok",
  over: "**over budget**",
  under: "**smaller: record it**",
  new: "**not in budget**",
  missing: "**no longer built**",
};
const updateLabel: Record<SizeStatus, string> = {
  ok: "ok",
  over: "recorded",
  under: "recorded",
  new: "recorded",
  missing: "removed",
};

/**
 * Markdown for job summaries and terminals. With `update`, the changes are
 * from the previous record and the status says what was recorded.
 */
export function sizeReport(
  budget: SizeBudget,
  rows: readonly SizeComparison[],
  toolchain: Record<string, string>,
  { update = false }: { update?: boolean } = {},
): string {
  const labels = update ? updateLabel : statusLabel;
  const lines = [
    "| Artifact | Minified / raw | Change | Brotli | Change | Status |",
    "| --- | ---: | ---: | ---: | ---: | --- |",
    ...rows.map((r) => {
      const cell = (m: (typeof metrics)[number]) => [
        r.current ? kib(r.current[m]) : "-",
        r.current && r.budget ? change(r.current[m], r.budget[m]) : "-",
      ];
      return `| ${r.artifact} | ${[...cell("raw"), ...cell("brotli"), labels[r.status]].join(" | ")} |`;
    }),
    "",
    `Growth allowed over each recorded size: ${(budget.tolerance.ratio * 100).toFixed(2)}% or ${budget.tolerance.bytes} B, whichever is larger.`,
  ];
  const drift = Object.keys({ ...budget.toolchain, ...toolchain }).filter(
    (k) => budget.toolchain[k] !== toolchain[k],
  );
  if (drift.length)
    lines.push(
      "",
      `The budget was recorded with ${drift.map((k) => `${k} ${budget.toolchain[k] ?? "(none)"}`).join(", ")}; this build used ${drift.map((k) => `${k} ${toolchain[k] ?? "(none)"}`).join(", ")}. Sizes may differ for that reason.`,
    );
  return lines.join("\n");
}
