import {
  Column,
  One,
  SQL,
  entityKind,
  fillPlaceholders,
  is,
  DefaultLogger,
  NoopLogger,
} from "drizzle-orm";
import type {
  DriverValueDecoder,
  Logger,
  Query,
  ExtractTablesWithRelations,
  RelationalSchemaConfig,
  TableRelationalConfig,
  TablesRelationalConfig,
} from "drizzle-orm";
import {
  createTableRelationsHelpers,
  extractTablesRelationalConfig,
} from "drizzle-orm/relations";
import type { BuildRelationalQueryResult } from "drizzle-orm/relations";
import {
  BaseSQLiteDatabase,
  SQLiteSyncDialect,
  SQLiteTransaction,
  customType,
} from "drizzle-orm/sqlite-core";
import {
  SQLiteSession,
  SQLitePreparedQuery,
} from "drizzle-orm/sqlite-core/session";
import type {
  PreparedQueryConfig,
  SQLiteExecuteMethod,
  SQLiteTransactionConfig,
} from "drizzle-orm/sqlite-core/session";
import {
  RelationalQueryBuilder,
  SQLiteSyncRelationalQuery,
} from "drizzle-orm/sqlite-core/query-builders/query";
import type { SelectedFieldsOrdered } from "drizzle-orm/sqlite-core/query-builders/select.types";
import type { DrizzleConfig } from "drizzle-orm/utils";
import * as utils from "drizzle-orm/utils";
import type {
  DrizzleClient,
  DrizzleRunResult,
} from "../src/drizzle-contract.ts";
import type { Value } from "../src/contract.ts";

/** Drizzle 0.45.4 exports this runtime mapper but omits @internal declarations.
 * Keep the version-dependent contract here rather than recreating JOIN mapping. */
const mapper = (
  utils as unknown as {
    mapResultRow(
      fields: SelectedFieldsOrdered,
      row: unknown[],
      joins?: Record<string, boolean>,
    ): unknown;
  }
).mapResultRow;
function checkedNumber(value: bigint): number {
  const number = Number(value);
  if (!Number.isSafeInteger(number))
    throw RangeError(
      "Drizzle number column exceeds safe integer range; use sqliteInt64",
    );
  return number;
}
/** INTEGER stays bigint except for number/date columns, which require a safe integer. */
function driverValue(field: unknown, value: unknown): unknown {
  if (
    typeof value === "bigint" &&
    is(field, Column) &&
    (field.dataType === "number" || field.dataType === "date")
  )
    return checkedNumber(value);
  return value;
}

type RelationalSelection = BuildRelationalQueryResult["selection"];
const jsonNumber = /-?(?:0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)?/y;
const jsonWord = /true|false|null/y;
/** Strict JSON with SQLite's storage classes: an integer literal is an INTEGER and
 * stays exact as bigint; a literal with a fraction or exponent is a REAL. */
function parseRelationalJson(text: string): unknown {
  let at = 0;
  const fail = (): never => {
    throw SyntaxError(`invalid Drizzle relational JSON at offset ${at}`);
  };
  const space = () => {
    while (
      text[at] === " " ||
      text[at] === "\n" ||
      text[at] === "\r" ||
      text[at] === "\t"
    )
      at++;
  };
  const token = (pattern: RegExp) => {
    pattern.lastIndex = at;
    const match = pattern.exec(text);
    if (match) at = pattern.lastIndex;
    return match;
  };
  const string = (): string => {
    const start = at++;
    while (at < text.length && text[at] !== '"')
      at += text[at] === "\\" ? 2 : 1;
    if (at >= text.length) fail();
    return JSON.parse(text.slice(start, ++at)) as string;
  };
  const items = <T>(close: string, item: () => T): T[] => {
    const out: T[] = [];
    at++;
    space();
    if (text[at] === close) {
      at++;
      return out;
    }
    for (;;) {
      out.push(item());
      space();
      if (text[at] === close) {
        at++;
        return out;
      }
      if (text[at++] !== ",") fail();
    }
  };
  const value = (): unknown => {
    space();
    const next = text[at];
    if (next === "[") return items("]", value);
    if (next === "{")
      // fromEntries defines own properties, so "__proto__" stays data.
      return Object.fromEntries(
        items("}", () => {
          space();
          if (text[at] !== '"') fail();
          const key = string();
          space();
          if (text[at++] !== ":") fail();
          return [key, value()] as const;
        }),
      );
    if (next === '"') return string();
    const number = token(jsonNumber);
    if (number)
      return number[1] || number[2] ? Number(number[0]) : BigInt(number[0]);
    const word = token(jsonWord) ?? fail();
    return word[0] === "null" ? null : word[0] === "true";
  };
  const result = value();
  space();
  if (at !== text.length) fail();
  return result;
}
/** A relation arrives as JSON text; inside another relation SQLite 3.53.4 embeds it as
 * an array while 3.54.1 embeds JSON text again, so both forms are accepted. */
function relationalRows(value: unknown, path: string): unknown[] {
  const rows = typeof value === "string" ? parseRelationalJson(value) : value;
  if (!Array.isArray(rows))
    throw TypeError(`invalid Drizzle relational result for ${path}`);
  return rows;
}
/** SQL.decoder is @internal in the declarations; mapWith() sets it. */
type DecodedSql = { decoder: DriverValueDecoder<unknown, unknown> };
function decoderOf(
  field: RelationalSelection[number]["field"],
): DriverValueDecoder<unknown, unknown> {
  if (is(field, Column)) return field;
  return ((is(field, SQL) ? field : field.sql) as unknown as DecodedSql).decoder;
}
/** Same result shape as Drizzle's mapRelationalRow, but each value is decoded with
 * its own column, so nested JSON values follow the same rules as top-level ones. */
function relationalRow(
  tables: TablesRelationalConfig,
  table: TableRelationalConfig,
  row: unknown[],
  selection: RelationalSelection,
): Record<string, unknown> {
  const result: Record<string, unknown> = {};
  // An extras key may be "__proto__"; defining it keeps it a data field.
  const put = (key: string, value: unknown) =>
    Object.defineProperty(result, key, { value, enumerable: true, writable: true, configurable: true });
  for (const [i, item] of selection.entries()) {
    const value = row[i];
    if (!item.isJson) {
      put(
        item.tsKey,
        value === null
          ? null
          : decoderOf(item.field).mapFromDriverValue(driverValue(item.field, value)),
      );
      continue;
    }
    const target = tables[item.relationTableTsKey!]!;
    const nested = (sub: unknown) =>
      relationalRow(
        tables,
        target,
        relationalRows(sub, `${table.tsName}.${item.tsKey}`),
        item.selection,
      );
    if (is(table.relations[item.tsKey], One)) put(item.tsKey, value === null ? null : nested(value));
    else put(item.tsKey, relationalRows(value, `${table.tsName}.${item.tsKey}`).map(nested));
  }
  return result;
}
type RelationalMapper = (rows: unknown[][]) => unknown;
/** Only mappers built here may reach the driver: Drizzle's own mapper decodes
 * values without their column and cannot keep int64 or safe-number checks. */
const relationalMappers = new WeakSet<Function>();
function relationalMapper(
  tables: TablesRelationalConfig,
  table: TableRelationalConfig,
  selection: RelationalSelection,
  first: boolean,
): RelationalMapper {
  const map: RelationalMapper = (rows) => {
    const mapped = rows.map((row) => relationalRow(tables, table, row, selection));
    return first ? mapped[0] : mapped;
  };
  relationalMappers.add(map);
  return map;
}
/** Drizzle 0.45.4 runtime fields of SQLiteRelationalQuery, private in its declarations. */
type RelationalQueryState = {
  schema: TablesRelationalConfig;
  tableConfig: TableRelationalConfig;
  session: SQLiteSession<"sync", DrizzleRunResult, Record<string, unknown>, Schema>;
  mode: "many" | "first";
  _toSQL(): {
    query: BuildRelationalQueryResult;
    builtQuery: Query;
  };
};
class SqlikeRelationalQuery<TResult> extends SQLiteSyncRelationalQuery<TResult> {
  static override readonly [entityKind]: string = "SqlikeSyncRelationalQuery";
  /** @internal Drizzle's prepare(), sync() and execute() all call this. */
  _prepare(isOneTimeQuery = false) {
    const state = this as unknown as RelationalQueryState;
    const { query, builtQuery } = state._toSQL();
    const first = state.mode === "first";
    return state.session[isOneTimeQuery ? "prepareOneTimeQuery" : "prepareQuery"](
      builtQuery,
      undefined,
      first ? "get" : "all",
      true,
      relationalMapper(state.schema, state.tableConfig, query.selection, first),
    );
  }
}
class SqlikeRelationalQueryBuilder extends RelationalQueryBuilder<
  "sync",
  Record<string, unknown>,
  Schema,
  TableRelationalConfig
> {
  static override readonly [entityKind]: string =
    "SqlikeRelationalQueryBuilder";
  private query(config: object, mode: "many" | "first") {
    return new SqlikeRelationalQuery(
      this.fullSchema,
      this.schema,
      this.tableNamesMap,
      this.table,
      this.tableConfig,
      this.dialect,
      this.session as never,
      config as never,
      mode,
    );
  }
  override findMany(config?: object) {
    return this.query(config ?? {}, "many") as never;
  }
  override findFirst(config?: object) {
    return this.query(config ? { ...config, limit: 1 } : { limit: 1 }, "first") as never;
  }
}
/** Replace the builders BaseSQLiteDatabase created for `db.query`, also in transactions. */
function installRelationalQueries(
  db: {
    _: {
      fullSchema: Record<string, unknown>;
      schema: Schema | undefined;
      tableNamesMap: Record<string, string>;
    };
    query: unknown;
  },
  dialect: SQLiteSyncDialect,
  session: SQLiteSession<"sync", DrizzleRunResult, Record<string, unknown>, Schema>,
) {
  const { fullSchema, schema, tableNamesMap } = db._;
  if (!schema) return;
  const query = db.query as Record<string, unknown>;
  for (const [name, table] of Object.entries(schema))
    query[name] = new SqlikeRelationalQueryBuilder(
      "sync",
      fullSchema,
      schema,
      tableNamesMap,
      fullSchema[name] as never,
      table,
      dialect,
      session as never,
    );
}
function params(values: unknown[]): Value[] {
  return values.map((value) => {
    if (
      value === null ||
      typeof value === "string" ||
      typeof value === "bigint"
    )
      return value;
    if (typeof value === "number" && Number.isFinite(value)) return value;
    if (value instanceof Uint8Array) return value.slice();
    throw TypeError(
      "unsupported Drizzle binding; encode values with a column type",
    );
  });
}
function assertSynchronousCallback(callback: Function) {
  if (callback.constructor.name === "AsyncFunction")
    throw Error("Drizzle transaction callback must be synchronous");
}
function requireSynchronousResult<T>(result: T): T {
  if (result && typeof (result as { then?: unknown }).then === "function")
    throw Error("Drizzle transaction callback must be synchronous");
  return result;
}

export const sqliteBytes = customType<{
  data: Uint8Array;
  driverData: Uint8Array;
}>({
  dataType: () => "blob",
  toDriver: (value) => value.slice(),
  fromDriver: (value) => Uint8Array.from(value),
});
export const sqliteInt64 = customType<{ data: bigint; driverData: bigint }>({
  dataType: () => "integer",
  toDriver: (value) => value,
  fromDriver: (value) => {
    if (typeof value !== "bigint")
      throw TypeError("expected int64 driver value");
    return value;
  },
});

type Schema = TablesRelationalConfig;
type Config<T extends Record<string, unknown>> = Pick<
  DrizzleConfig<T>,
  "schema" | "logger" | "casing"
>;
export class SqlikeDrizzleDatabase<
  T extends Record<string, unknown> = Record<string, never>,
> extends BaseSQLiteDatabase<"sync", DrizzleRunResult, T> {
  static override readonly [entityKind]: string = "SqlikeDrizzleDatabase";
  declare readonly $client: DrizzleClient;
}
export class DrizzleSession<
  TFull extends Record<string, unknown>,
  TSchema extends Schema,
> extends SQLiteSession<"sync", DrizzleRunResult, TFull, TSchema> {
  static override readonly [entityKind]: string = "SqlikeDrizzleSession";
  private depth = 0;
  get active() {
    return this.depth !== 0;
  }
  private savepointId = 0;
  constructor(
    readonly client: DrizzleClient,
    private dialectValue: SQLiteSyncDialect,
    private schemaValue: RelationalSchemaConfig<TSchema> | undefined,
    readonly logger: Logger,
  ) {
    super(dialectValue);
  }
  atomic<T>(body: () => T): T {
    if (this.depth) return this.nested(body);
    return this.client.transaction(() => {
      this.depth++;
      try {
        return requireSynchronousResult(body());
      } finally {
        this.depth--;
      }
    });
  }
  prepareQuery<T extends PreparedQueryConfig>(
    query: Query,
    fields: SelectedFieldsOrdered | undefined,
    method: SQLiteExecuteMethod,
    arrayMode: boolean,
    customResultMapper?: (rows: unknown[][]) => unknown,
  ): DrizzlePrepared<T> {
    if (customResultMapper && !relationalMappers.has(customResultMapper))
      throw Error(
        "Drizzle custom result mappers are supported only for SQLike db.query relational queries",
      );
    return new DrizzlePrepared<T>(
      this,
      query,
      fields,
      method,
      arrayMode,
      customResultMapper,
    );
  }
  transaction<T>(
    callback: (
      tx: SQLiteTransaction<"sync", DrizzleRunResult, TFull, TSchema>,
    ) => T,
    config?: SQLiteTransactionConfig,
  ): T {
    assertSynchronousCallback(callback);
    if (config?.behavior)
      throw Error(
        "explicit Drizzle transaction behavior is unsupported by the portable driver",
      );
    const run = () =>
      requireSynchronousResult(
        callback(
          new DrizzleTransaction(
            "sync",
            this.dialectValue,
            this,
            this.schemaValue,
          ),
        ),
      );
    if (!this.depth) return this.atomic(run);
    return this.nested(run);
  }
  private nested<T>(run: () => T): T {
    if (this.client.savepoint) return this.client.savepoint(run);
    const name = `__drizzle_sp_${this.savepointId++}`;
    this.client.run(`SAVEPOINT ${name}`);
    try {
      const result = run();
      this.client.run(`RELEASE ${name}`);
      return result;
    } catch (error) {
      this.client.run(`ROLLBACK TO ${name}`);
      this.client.run(`RELEASE ${name}`);
      throw error;
    }
  }
}
class DrizzleTransaction<
  TFull extends Record<string, unknown>,
  TSchema extends Schema,
> extends SQLiteTransaction<"sync", DrizzleRunResult, TFull, TSchema> {
  static override readonly [entityKind]: string = "SqlikeDrizzleTransaction";
  constructor(
    resultType: "sync",
    dialect: SQLiteSyncDialect,
    session: DrizzleSession<TFull, TSchema>,
    schema: RelationalSchemaConfig<TSchema> | undefined,
    nestedIndex?: number,
  ) {
    super(resultType, dialect, session, schema, nestedIndex);
    installRelationalQueries(this, dialect, session as never);
  }
  override transaction<T>(
    callback: (tx: DrizzleTransaction<TFull, TSchema>) => T,
  ): T {
    return (
      this as unknown as { session: DrizzleSession<TFull, TSchema> }
    ).session.transaction(callback);
  }
}
class DrizzlePrepared<
  T extends PreparedQueryConfig,
> extends SQLitePreparedQuery<T & { type: "sync"; run: DrizzleRunResult }> {
  static override readonly [entityKind]: string = "SqlikeDrizzlePreparedQuery";
  declare joinsNotNullableMap?: Record<string, boolean>;
  constructor(
    private owner: DrizzleSession<Record<string, unknown>, Schema>,
    query: Query,
    private fields: SelectedFieldsOrdered | undefined,
    method: SQLiteExecuteMethod,
    private arrayMode: boolean,
    private customMapper?: (rows: unknown[][]) => unknown,
  ) {
    super("sync", method, query);
  }
  private bound(values: Record<string, unknown> = {}) {
    const bound = params(fillPlaceholders(this.query.params, values));
    this.owner.logger.logQuery(this.query.sql, bound);
    return bound;
  }
  private mapped(rows: Value[][]): unknown {
    if (this.customMapper) return this.customMapper(rows);
    return rows.map((row) =>
      mapper(
        this.fields!,
        row.map((value, i) => driverValue(this.fields![i]!.field, value)),
        this.joinsNotNullableMap,
      ),
    );
  }
  run(values?: Record<string, unknown>): DrizzleRunResult {
    const bound = this.bound(values);
    return this.owner.atomic(() => {
      this.owner.client.run(this.query.sql, bound);
      const row = this.owner.client.values(
        "SELECT changes(),last_insert_rowid()",
      )[0]!;
      if (typeof row[0] !== "bigint" || typeof row[1] !== "bigint")
        throw Error("invalid SQLite mutation counters");
      return { changes: checkedNumber(row[0]), lastInsertRowid: row[1] };
    });
  }
  all(values?: Record<string, unknown>): T["all"] {
    const bound = this.bound(values);
    return this.owner.atomic(() => {
      if (!this.fields && !this.customMapper)
        return this.owner.client.all(this.query.sql, bound) as T["all"];
      return this.mapped(
        this.owner.client.values(this.query.sql, bound),
      ) as T["all"];
    });
  }
  get(values?: Record<string, unknown>): T["get"] {
    if (!this.customMapper)
      return (this.all(values) as unknown[])[0] as T["get"];
    // A relational mapper receives the single row, as with Drizzle's own drivers.
    const bound = this.bound(values);
    return this.owner.atomic(() => {
      const rows = this.owner.client.values(this.query.sql, bound);
      return rows.length ? this.mapped(rows.slice(0, 1)) : undefined;
    }) as T["get"];
  }
  values(values?: Record<string, unknown>): T["values"] {
    const bound = this.bound(values);
    return this.owner.atomic(() =>
      this.owner.client.values(this.query.sql, bound),
    ) as T["values"];
  }
  isResponseInArrayMode() {
    return this.arrayMode;
  }
}
const sessions = new WeakMap<
  object,
  DrizzleSession<Record<string, unknown>, Schema>
>();
/** @internal Migration preflight must fail before scheduling async hashing. */
export function assertDrizzleMigrationIdle(db: object): void {
  const session = sessions.get(db);
  if (!session || session.active)
    throw Error("migration requires an idle Drizzle connection");
}
export function drizzle<
  T extends Record<string, unknown> = Record<string, never>,
>(client: DrizzleClient, config: Config<T> = {}): SqlikeDrizzleDatabase<T> {
  if (typeof client.values !== "function" || typeof mapper !== "function")
    throw Error(
      "Drizzle requires positional execution and compatible drizzle-orm 0.45.4",
    );
  const dialect = new SQLiteSyncDialect({ casing: config.casing });
  const tables = config.schema
    ? extractTablesRelationalConfig(config.schema, createTableRelationsHelpers)
    : undefined;
  const schema = tables
    ? {
        fullSchema: config.schema!,
        schema: tables.tables as ExtractTablesWithRelations<T>,
        tableNamesMap: tables.tableNamesMap,
      }
    : undefined;
  const logger =
    config.logger === true
      ? new DefaultLogger()
      : config.logger || new NoopLogger();
  const session = new DrizzleSession<T, ExtractTablesWithRelations<T>>(
    client,
    dialect,
    schema,
    logger,
  );
  const db = new SqlikeDrizzleDatabase<T>("sync", dialect, session, schema);
  installRelationalQueries(db, dialect, session as never);
  Object.defineProperty(db, "$client", { value: client });
  sessions.set(
    db,
    session as unknown as DrizzleSession<Record<string, unknown>, Schema>,
  );
  return db;
}
