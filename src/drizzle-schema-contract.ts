import type { DescribeTypes, StorageClass } from "./describe-contract.ts";

export type DrizzleSchemaDifferenceKind =
  /** The DDL has no table (or view) of that name. */
  | "missingTable"
  /** A Drizzle column the DDL table does not have. */
  | "missingColumn"
  /** A DDL column no Drizzle column names. */
  | "extraColumn"
  /** The DDL column may hold a storage class the Drizzle column does not read: one it neither writes nor decodes back to its type. */
  | "type"
  /** The DDL column may be NULL but the Drizzle column is not null. */
  | "nullable"
  /** The DDL column rejects NULL but Drizzle may write it. */
  | "notNull";

export interface DrizzleSchemaDifference {
  kind: DrizzleSchemaDifferenceKind;
  table: string;
  column?: string;
  /** What the DDL allows, as describeCatalog reads the column. */
  ddl?: { types: StorageClass[]; nullable: boolean; declared: string | null };
  /** The Drizzle column and the storage classes it reads; `types` is null for custom columns other than sqliteBytes and sqliteInt64, whose decoders are not checked. */
  drizzle?: {
    columnType: string;
    types: StorageClass[] | null;
    notNull: boolean;
  };
  message: string;
}

export interface DrizzleSchemaOptions {
  /** describeCatalog's reading of the DDL. Default `declared`. */
  types?: DescribeTypes;
  /** The `casing` given to drizzle(), for columns named by their keys. */
  casing?: "snake_case" | "camelCase";
}
