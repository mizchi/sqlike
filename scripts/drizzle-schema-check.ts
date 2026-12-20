import { is } from "drizzle-orm";
import { CasingCache } from "drizzle-orm/casing";
import { SQLiteTable, getTableConfig } from "drizzle-orm/sqlite-core";
import { describeCatalog } from "./describe-catalog.ts";
import { sqlikeColumnReads } from "../adapters/drizzle-columns.ts";
import type {
  DescribedQuery,
  StorageClass,
} from "../src/describe-contract.ts";
import type {
  DrizzleSchemaDifference,
  DrizzleSchemaOptions,
} from "../src/drizzle-schema-contract.ts";

/**
 * The storage classes each standard Drizzle 0.45 SQLite column reads: those it
 * writes and decodes back to its TypeScript type through the SQLike adapter
 * (which turns a safe INTEGER into a number for number and date columns).
 */
const reads: Record<string, readonly StorageClass[]> = {
  SQLiteInteger: ["integer", "real"],
  SQLiteReal: ["integer", "real"],
  SQLiteTimestamp: ["integer", "real"],
  SQLiteBoolean: ["integer"],
  SQLiteText: ["text"],
  SQLiteTextJson: ["text"],
  SQLiteNumeric: ["integer", "real", "text"],
  SQLiteNumericNumber: ["integer", "real"],
  SQLiteNumericBigInt: ["integer"],
  SQLiteBlobBuffer: ["blob"],
  SQLiteBlobJson: ["blob"],
  SQLiteBigInt: ["blob"],
};

const quote = (name: string) => `"${name.replaceAll('"', '""')}"`;
const folded = (name: string) => name.replace(/[A-Z]/g, (c) => c.toLowerCase());

/**
 * Compare Drizzle SQLite tables with the DDL that creates the database. Each
 * table is read with `SELECT *` and each Drizzle column written with an
 * INSERT, typed by describeCatalog, so names resolve as SQLike resolves them.
 * A difference means the Drizzle types do not describe what the DDL allows.
 */
export function compareDrizzleSchema(
  schema: readonly string[],
  drizzleSchema: Readonly<Record<string, unknown>> | readonly unknown[],
  { types = "declared", casing }: DrizzleSchemaOptions = {},
): DrizzleSchemaDifference[] {
  if (types !== "declared" && types !== "sound")
    throw Error("describe types must be declared or sound");
  if (casing !== undefined && casing !== "snake_case" && casing !== "camelCase")
    throw Error("casing must be snake_case or camelCase");
  const tables = Object.values(drizzleSchema).filter(
    (value): value is SQLiteTable => is(value, SQLiteTable),
  );
  const configs = tables.map((table) => {
    const config = getTableConfig(table);
    // Drizzle caches names by table name, so two definitions of one table
    // each need their own cache.
    const names = new CasingCache(casing);
    return {
      name: config.name,
      columns: config.columns.map((column) => ({
        column,
        name: names.getColumnCasing(column),
      })),
    };
  });
  const queries = configs.flatMap((t, i) => [
    { name: `r${i}`, sql: `SELECT * FROM ${quote(t.name)}` },
    ...t.columns.map((c, j) => ({
      name: `w${i}_${j}`,
      sql: `INSERT INTO ${quote(t.name)}(${quote(c.name)}) VALUES (?)`,
    })),
  ]);
  const described = new Map(
    describeCatalog({ schema: [...schema], queries }, { types }).queries.map(
      (q) => [q.name, q],
    ),
  );
  const differences: DrizzleSchemaDifference[] = [];
  configs.forEach((table, i) => {
    const read = described.get(`r${i}`)!;
    if ("error" in read) {
      differences.push({
        kind: "missingTable",
        table: table.name,
        message: `table ${table.name} cannot be read from the DDL: ${read.error}`,
      });
      return;
    }
    const ddl = new Map(read.columns.map((c) => [folded(c.name), c]));
    const seen = new Set<string>();
    table.columns.forEach(({ column, name }, j) => {
      const key = folded(name);
      seen.add(key);
      const at = `${table.name}.${name}`;
      const c = ddl.get(key);
      if (!c) {
        differences.push({
          kind: "missingColumn",
          table: table.name,
          column: name,
          message: `${at} is not a column of the DDL table`,
        });
        return;
      }
      const custom =
        column.columnType === "SQLiteCustomColumn"
          ? sqlikeColumnReads.get((column as { mapFrom?: unknown }).mapFrom)
          : undefined;
      const accepted =
        column.columnType === "SQLiteCustomColumn"
          ? (custom?.reads ?? null)
          : (reads[column.columnType] ?? null);
      const drizzle = {
        columnType: column.columnType,
        types: accepted === null ? null : [...accepted],
        notNull: column.notNull,
      };
      const ddlType = {
        types: c.types,
        nullable: c.nullable,
        declared: c.declared ?? null,
      };
      const unread =
        accepted === null ? [] : c.types.filter((k) => !accepted.includes(k));
      if (unread.length > 0)
        differences.push({
          kind: "type",
          table: table.name,
          column: name,
          ddl: ddlType,
          drizzle,
          message: `${at} may hold ${unread.join(", ")} (DDL type ${ddlType.declared ?? "none"}), but ${custom?.name ?? column.columnType} reads only ${accepted!.join(", ")}`,
        });
      if (column.notNull && c.nullable)
        differences.push({
          kind: "nullable",
          table: table.name,
          column: name,
          ddl: ddlType,
          drizzle,
          message: `${at} may be NULL in the DDL but is not null in Drizzle`,
        });
      const write = described.get(`w${i}_${j}`) as DescribedQuery | undefined;
      if (
        !column.notNull &&
        write !== undefined &&
        !("error" in write) &&
        write.parameters[0]?.nullable === false
      )
        differences.push({
          kind: "notNull",
          table: table.name,
          column: name,
          ddl: ddlType,
          drizzle,
          message: `${at} is NOT NULL in the DDL but Drizzle may write NULL`,
        });
    });
    for (const c of read.columns)
      if (!seen.has(folded(c.name)))
        differences.push({
          kind: "extraColumn",
          table: table.name,
          column: c.name,
          ddl: {
            types: c.types,
            nullable: c.nullable,
            declared: c.declared ?? null,
          },
          message: `${table.name}.${c.name} is in the DDL but not in Drizzle`,
        });
  });
  return differences;
}

