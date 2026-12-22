import type { ResultCell, Value } from "./contract.ts";
import type { BrowserDatabase } from "./backend-contract.ts";
import { aotBindings, aotValue } from "./aot-values.ts";
import { seedRandom } from "./sqlike-random.ts";
import { createSqlStatementCache } from "./sql-statement-cache.ts";
import { missingForeignKeyParent } from "./foreign-key-parents.ts";
/** Opaque handles belong to the injected generated runtime, including Wasm GC. */
export interface CompiledRuntime<Handle = unknown> {
  aot_open(artifact: string, image: string): Handle;
  aot_info(db: Handle): string;
  aot_execute(db: Handle, name: string, bindings: string): string;
  aot_dump(db: Handle): string;
  aot_restore(db: Handle, image: string): string;
  aot_clone(db: Handle): Handle;
  aot_copy_connection_state(target: Handle, source: Handle): string;
  aot_set_clock(db: Handle, milliseconds: string): string;
  aot_seed_random?(seed: string): string;
}
function checked<T>(json: string): T {
  const value = JSON.parse(json);
  if (value.error)
    throw Object.assign(Error(value.error), { code: value.code });
  return value as T;
}
/** No default runtime import. The selected ESM/Wasm module is the entire engine.
 * Publication/persistence is an independent host responsibility. */
export function openCompiled<Handle>(
  runtime: CompiledRuntime<Handle>,
  artifact: string,
  image = "",
) {
  // An image's CHECK constraints may call random() while it is opened.
  seedRandom(runtime, runtime.aot_seed_random);
  let db = runtime.aot_open(artifact, image);
  checked(runtime.aot_info(db));
  return {
    execute(
      name: string,
      params: Value[] = [],
    ): {
      names: string[];
      rows: Value[][];
      readonly: boolean;
      changes: number;
    } {
      seedRandom(runtime, runtime.aot_seed_random);
      checked(runtime.aot_set_clock(db, String(Date.now())));
      const r = checked<{
        names: string[];
        rows: ResultCell[][];
        readonly: boolean;
        changes: number;
      }>(runtime.aot_execute(db, name, aotBindings(params)));
      return { ...r, rows: r.rows.map((row) => row.map(aotValue)) };
    },
    dump: () => runtime.aot_dump(db),
    restore: (image: string) => {
      seedRandom(runtime, runtime.aot_seed_random);
      checked(runtime.aot_restore(db, image));
    },
    transaction<T>(body: () => T): T {
      const before = runtime.aot_clone(db);
      try {
        const value = body();
        if (value && typeof (value as { then?: unknown }).then === "function")
          throw Error("transaction must be synchronous");
        checked(runtime.aot_info(db));
        return value;
      } catch (e) {
        checked(runtime.aot_copy_connection_state(before, db));
        db = before;
        throw e;
      }
    },
  };
}

export interface SqlRuntime<Handle = unknown, PreparedHandle = unknown> {
  database_open(): Handle;
  database_exec(
    db: Handle,
    sql: string,
    bindings: string,
    readonly: boolean,
  ): string;
  database_dump(db: Handle): string;
  database_restore(db: Handle, image: string): string;
  database_clone(db: Handle): Handle;
  database_copy_connection_state(target: Handle, source: Handle): void;
  database_version(db: Handle): number;
  database_changeset?(db: Handle, before: Handle): string;
  database_exec_values?(db: Handle, sql: string, bindings: string): string;
  database_set_clock(db: Handle, milliseconds: string): string;
  database_seed_random?(seed: string): string;
  database_prepare?(db: Handle, sql: string): PreparedHandle;
  database_prepared_exec?(query: PreparedHandle, bindings: string, readonly: boolean, positional: boolean): string;
}
export interface SqlConnectionOptions {
  /** Opt-in connection-local LRU. Budget counts SQL text UTF-16 bytes;
   * AST/plan allocations are additional. Defaults: disabled, 64 KiB text. */
  statementCache?: { capacity: number; maxSqlBytes?: number };
}
export interface SqlConnection extends BrowserDatabase {
  values(sql: string, params?: Value[]): Value[][];
  savepoint<T>(body: () => T): T;
  runMigration(sql: string): void;
  dump(): string;
  close(): void;
}
/** Synchronous SQL driver with an injected feature-selected runtime. No default
 * engine, sync protocol, persistence worker, FTS or LSM import is reachable here. */
export function openSql<Handle, PreparedHandle = unknown>(
  runtime: SqlRuntime<Handle, PreparedHandle>,
  image?: string,
  options: SqlConnectionOptions = {},
): SqlConnection {
  const statements = createSqlStatementCache(options.statementCache, sql => runtime.database_prepare!(db, sql));
  if (statements && (!runtime.database_prepare || !runtime.database_prepared_exec))
    throw Error("runtime does not support SQL statement cache");
  let db = runtime.database_open(),
    active = false,
    closed = false,
    // The schema version whose foreign key parents need no check: the opened
    // one, or the last one whose foreign keys named only existing tables.
    parentsChecked: number;
  if (image !== undefined) {
    seedRandom(runtime, runtime.database_seed_random);
    checked(runtime.database_restore(db, image));
  }
  parentsChecked = runtime.database_version(db);
  const clearStatements = () => { statements?.clear(); };
  const restoreConnection = (before: Handle) => {
    runtime.database_copy_connection_state(before, db);
    clearStatements();
    db = before;
  };
  const executeText = (sql: string, bindings: string, readonly: boolean, positional: boolean): string => {
    const entry = statements?.get(sql);
    if (!entry) {
      if (positional) {
        if (!runtime.database_exec_values) throw Error("runtime does not support positional results");
        return runtime.database_exec_values(db, sql, bindings);
      }
      return runtime.database_exec(db, sql, bindings, readonly);
    }
    return runtime.database_prepared_exec!(entry.handle, bindings, readonly, positional);
  };
  const execute = (
    sql: string,
    params: Value[] = [],
    readonly = false,
  ): Record<string, Value>[] => {
    if (closed) throw Error("Sqlike connection is closed");
    seedRandom(runtime, runtime.database_seed_random);
    checked(runtime.database_set_clock(db, String(Date.now())));
    const result = checked<{ rows: Record<string, ResultCell>[] }>(
      executeText(sql, aotBindings(params), readonly, false),
    );
    return result.rows.map((row) =>
      Object.fromEntries(Object.entries(row).map(([k, v]) => [k, aotValue(v)])),
    );
  };
  const connection = {
    all: (sql: string, params?: Value[]) => execute(sql, params),
    query: (sql: string, params?: Value[]) => execute(sql, params, true),
    run: (sql: string, params?: Value[]) => {
      execute(sql, params);
    },
    runMigration: (sql: string) => { execute(sql); },
    values(sql: string, params: Value[] = []): Value[][] {
      if (closed) throw Error("Sqlike connection is closed");
      if (!runtime.database_exec_values)
        throw Error("runtime does not support positional results");
      seedRandom(runtime, runtime.database_seed_random);
      checked(runtime.database_set_clock(db, String(Date.now())));
      const result = checked<{ rows: ResultCell[][] }>(
        executeText(sql, aotBindings(params), false, true),
      );
      return result.rows.map((row) => row.map(aotValue));
    },
    schemaVersion: () => runtime.database_version(db),
    schemaEntries: () => decodeSchemaEntries(execute("SELECT name,type,tbl_name,sql FROM sqlite_schema WHERE sql IS NOT NULL")),
    dump: () => {
      if (closed) throw Error("Sqlike connection is closed");
      return runtime.database_dump(db);
    },
    close: () => {
      if (active) throw Error("cannot close an active transaction");
      clearStatements();
      closed = true;
    },
    transaction<T>(body: () => T): T {
      if (closed || active) throw Error("closed or nested Sqlike transaction");
      const before = runtime.database_clone(db);
      active = true;
      try {
        const result = body();
        if (result && typeof (result as { then?: unknown }).then === "function")
          throw Error("transaction must be synchronous");
        if (execute("PRAGMA foreign_keys")[0]?.foreign_keys === 1n) {
          if (execute("PRAGMA foreign_key_check").length)
            throw Error("FOREIGN KEY constraint failed");
          const version = runtime.database_version(db);
          if (version !== parentsChecked) {
            const missing = missingForeignKeyParent((sql) => execute(sql));
            if (missing) throw Error(missing);
            parentsChecked = version;
          }
        }
        return result;
      } catch (e) {
        restoreConnection(before);
        throw e;
      } finally {
        active = false;
      }
    },
    transactionWithoutForeignKeys<T>(body: () => T): T {
      return this.transaction(() => {
        const enabled = execute("PRAGMA foreign_keys")[0]!.foreign_keys;
        execute("PRAGMA foreign_keys=OFF");
        try {
          return body();
        } finally {
          execute(`PRAGMA foreign_keys=${enabled === 1n ? "ON" : "OFF"}`);
        }
      });
    },
    savepoint<T>(body: () => T): T {
      if (closed || !active) throw Error("savepoint requires an active transaction");
      if (body.constructor.name === "AsyncFunction")
        throw Error("savepoint must be synchronous");
      const before = runtime.database_clone(db);
      try {
        const result = body();
        if (result && typeof (result as { then?: unknown }).then === "function")
          throw Error("savepoint must be synchronous");
        return result;
      } catch (error) {
        restoreConnection(before);
        throw error;
      }
    },
    ...(runtime.database_changeset
      ? {
          capture(body: () => void): Uint8Array {
            const capture = () => {
              const before = runtime.database_clone(db);
              checked(runtime.database_changeset!(db, before));
              body();
              return Uint8Array.from(
                checked<{ data: number[] }>(
                  runtime.database_changeset!(db, before),
                ).data,
              );
            };
            // A nested capture still owns rollback even if its caller catches the error.
            const before = runtime.database_clone(db);
            try {
              return active ? capture() : connection.transaction(capture);
            } catch (e) {
              restoreConnection(before);
              throw e;
            }
          },
        }
      : {}),
  };
  return connection;
}
import { decodeSchemaEntries } from "./schema-entries.ts";
