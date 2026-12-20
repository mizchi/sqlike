import type { Value } from "./contract.ts";

/**
 * The first foreign key that names no table, for SQLike's publication gates.
 *
 * SQLite and the SQLike engine let a parent table be dropped while every child
 * key is NULL, and `PRAGMA foreign_key_check` then reports nothing. The gates
 * still refuse to commit such a schema with foreign keys enforced, as they did
 * when that PRAGMA failed with `no such table`: a runtime from before then
 * cannot reopen the database, and writes to the child and snapshot installs
 * fail on it. Names compare with ASCII case folding, as SQLite's identifiers do.
 */
export function missingForeignKeyParent(
  rows: (sql: string) => Record<string, Value>[],
): string | undefined {
  const fold = (name: string) =>
    name.replace(/[A-Z]/g, (c) => c.toLowerCase());
  const tables = rows("SELECT name FROM sqlite_schema WHERE type = 'table'").map(
    (row) => String(row.name),
  );
  const names = new Set(tables.map(fold));
  for (const table of tables)
    for (const key of rows(
      `PRAGMA foreign_key_list("${table.replaceAll('"', '""')}")`,
    ))
      if (!names.has(fold(String(key.table))))
        return `FOREIGN KEY constraint failed: "${table}" references missing table "${String(key.table)}"`;
  return undefined;
}
