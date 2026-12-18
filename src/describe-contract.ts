/** SQLite storage classes a value can have. */
export type StorageClass = "integer" | "real" | "text" | "blob";
/**
 * How column types are read from the DDL.
 * - `declared` (default) trusts declared types: an INTEGER column holds
 *   integers, BOOLEAN reads INTEGER, DATE/TIME read INTEGER, REAL or TEXT,
 *   and integer arithmetic is assumed not to overflow.
 * - `sound` assumes only what SQLite enforces: STRICT column types, NOT NULL,
 *   the INTEGER PRIMARY KEY and the conversions of each column affinity.
 */
export type DescribeTypes = "declared" | "sound";
export interface DescribedType {
  types: StorageClass[];
  nullable: boolean;
  /** Result values as SQLike returns them (INTEGER is bigint). */
  tsType: string;
  /** The table column read directly, as sqlite3_column_table_name reports it. */
  table?: string;
  column?: string;
  /** The column's declared type, as sqlite3_column_decltype reports it. */
  declared?: string | null;
}
export interface DescribedColumn extends DescribedType {
  name: string;
}
export interface DescribedParameter extends DescribedType {
  /** 1-based, as SQLite numbers parameters. */
  index: number;
  /** `:name`, `@name` or `$name`; null for `?` and `?NNN`. */
  name: string | null;
  /** Values accepted for binding (a JS number binds REAL, a bigint INTEGER). */
  bindType: string;
}
export type StatementKind =
  | "select"
  | "insert"
  | "update"
  | "delete"
  | "pragma"
  | "transaction";
export interface DescribedQuery {
  name: string;
  kind: StatementKind;
  parameters: DescribedParameter[];
  columns: DescribedColumn[];
  /** Tuple of the result row, e.g. `[bigint, string | null]`. */
  rowType: string;
  /** Tuple of the parameters, e.g. `[bigint | number]`. */
  paramsType: string;
}
export interface DescribeFailure {
  name: string;
  /** SQLike's error preparing the query against the schema. */
  error: string;
}
export interface CatalogDescription {
  format: "sqlike-describe@1";
  types: DescribeTypes;
  queries: (DescribedQuery | DescribeFailure)[];
}
