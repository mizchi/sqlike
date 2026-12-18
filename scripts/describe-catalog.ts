import { describe_program } from "../_build/js/release/build/mizchi/sqlike/compiler/compiler.js";
import type { CatalogSource } from "../src/aot-contract.ts";
import type {
  CatalogDescription,
  DescribeFailure,
  DescribeTypes,
  DescribedQuery,
  StorageClass,
} from "../src/describe-contract.ts";

interface RawType {
  name: string | null;
  types: StorageClass[];
  nullable: boolean;
  table?: string;
  column?: string;
  declared?: string | null;
}
interface RawQuery {
  name: string;
  kind?: DescribedQuery["kind"];
  parameters?: (RawType & { index: number })[];
  columns?: (RawType & { name: string })[];
  error?: string;
}

const output: Record<StorageClass, string> = {
  integer: "bigint",
  real: "number",
  text: "string",
  blob: "Uint8Array",
};
const input: Record<StorageClass, string> = {
  integer: "bigint | number",
  real: "number | bigint",
  text: "string",
  blob: "Uint8Array",
};
function union(
  t: { types: StorageClass[]; nullable: boolean },
  names: Record<StorageClass, string>,
) {
  const parts = [...new Set(t.types.flatMap((c) => names[c].split(" | ")))];
  if (t.nullable) parts.push("null");
  return parts.length === 0 ? "never" : parts.join(" | ");
}
const tuple = (items: string[]) => `[${items.join(", ")}]`;
function origin(t: RawType) {
  return t.table === undefined
    ? {}
    : { table: t.table, column: t.column, declared: t.declared ?? null };
}

/**
 * Infer each catalog query's parameter and result column types from the
 * catalog's DDL, with SQLike's own SQL resolution. A query SQLike cannot
 * prepare against the schema is returned with its error; a schema SQLike
 * cannot load throws.
 */
export function describeCatalog(
  source: CatalogSource,
  { types = "declared" }: { types?: DescribeTypes } = {},
): CatalogDescription {
  if (
    !Array.isArray(source.schema) ||
    !source.schema.every((sql) => typeof sql === "string") ||
    !Array.isArray(source.queries) ||
    !source.queries.every(
      (q) => typeof q.name === "string" && typeof q.sql === "string",
    )
  )
    throw Error("invalid catalog source");
  if (types !== "declared" && types !== "sound")
    throw Error("describe types must be declared or sound");
  const raw = JSON.parse(
    describe_program(
      JSON.stringify({
        schema: source.schema,
        queries: source.queries.map(({ name, sql }) => ({ name, sql })),
        types,
      }),
    ),
  ) as { error?: string; queries: RawQuery[] };
  if (raw.error) throw Error(`SQL describe: ${raw.error}`);
  return {
    format: "sqlike-describe@1",
    types,
    queries: raw.queries.map((q): DescribedQuery | DescribeFailure => {
      if (q.error !== undefined) return { name: q.name, error: q.error };
      const columns = q.columns!.map((c) => ({
        name: c.name,
        types: c.types,
        nullable: c.nullable,
        tsType: union(c, output),
        ...origin(c),
      }));
      const parameters = q.parameters!.map((p) => ({
        index: p.index,
        name: p.name,
        types: p.types,
        nullable: p.nullable,
        tsType: union(p, output),
        bindType: union(p, input),
      }));
      return {
        name: q.name,
        kind: q.kind!,
        parameters,
        columns,
        rowType: tuple(columns.map((c) => c.tsType)),
        paramsType: tuple(parameters.map((p) => p.bindType)),
      };
    }),
  };
}
