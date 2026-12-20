import type { Value } from "./contract.ts";

/**
 * Result rows as objects keyed by result column name, in column order. A later
 * column with the same name replaces an earlier one, and every name, including
 * `__proto__`, is an own data property.
 */
export function rowObjects(
  result: {
    readonly names: readonly string[];
    readonly rows?: readonly (readonly Value[])[];
  },
  rows: readonly (readonly Value[])[] | undefined = result.rows,
): Record<string, Value>[] {
  if (!Array.isArray(rows)) throw TypeError("rowObjects needs result rows");
  const names = result.names;
  return rows.map((row) => {
    if (row.length !== names.length)
      throw RangeError(
        `row has ${row.length} values for ${names.length} column names`,
      );
    return Object.fromEntries(names.map((name, i) => [name, row[i]!]));
  });
}
