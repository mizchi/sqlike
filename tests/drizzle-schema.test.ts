import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { eq, relations, sql } from "drizzle-orm";
import {
  blob,
  customType,
  integer,
  numeric,
  real,
  sqliteTable,
  text,
} from "drizzle-orm/sqlite-core";
import type { SQLiteColumn, SQLiteTable } from "drizzle-orm/sqlite-core";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { drizzle, sqliteBytes, sqliteInt64 } from "../adapters/drizzle.ts";
import {
  MoonDatabase,
  type MoonSqlRuntime,
} from "../adapters/moon-database.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";
import { compareDrizzleSchema } from "../scripts/drizzle-schema-check.ts";
import { describeCatalog } from "../scripts/describe-catalog.ts";
import type { DrizzleClient } from "../src/drizzle-contract.ts";
import type { DrizzleSchemaDifference } from "../src/drizzle-schema-contract.ts";
import type { Value } from "../src/contract.ts";
import { adversarialValues, classOf } from "./compatibility/describe-corpus.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { sixPaths } from "./compatibility/six-paths.ts";

const users = sqliteTable("users", {
  id: integer().primaryKey({ autoIncrement: true }),
  name: text().notNull().unique(),
  active: integer({ mode: "boolean" }).notNull().default(true),
  created: integer({ mode: "timestamp_ms" }).notNull(),
  meta: text({ mode: "json" }).$type<{ n: number }>(),
  score: real(),
  bytes: sqliteBytes(),
  wide: sqliteInt64(),
});
const usersDdl =
  "CREATE TABLE users(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL UNIQUE,active INTEGER NOT NULL DEFAULT 1,created INTEGER NOT NULL,meta TEXT,score REAL,bytes BLOB,wide INTEGER)";
const brief = (differences: DrizzleSchemaDifference[]) =>
  differences.map((d) => [d.kind, d.table, d.column ?? null]);

test("Drizzle schema differences from the DDL", () => {
  const posts = sqliteTable("posts", {
    id: integer().primaryKey(),
    user: integer().references(() => users.id),
    title: text(),
    slug: text().notNull(),
    body: text(),
  });
  const ghosts = sqliteTable("ghosts", { id: integer() });
  const schema = [
    usersDdl,
    "CREATE TABLE posts(id INTEGER PRIMARY KEY, user INTEGER REFERENCES users(id), title TEXT NOT NULL, slug TEXT, extra DATE)",
  ];
  const drizzleSchema = {
    users,
    posts,
    ghosts,
    postsRelations: relations(posts, ({ one }) => ({
      author: one(users, { fields: [posts.user], references: [users.id] }),
    })),
  };
  const declared = compareDrizzleSchema(schema, drizzleSchema);
  assert.deepEqual(brief(declared), [
    ["notNull", "posts", "title"],
    ["nullable", "posts", "slug"],
    ["missingColumn", "posts", "body"],
    ["extraColumn", "posts", "extra"],
    ["missingTable", "ghosts", null],
  ]);
  assert.deepEqual(declared[0], {
    kind: "notNull",
    table: "posts",
    column: "title",
    ddl: { types: ["text"], nullable: false, declared: "TEXT" },
    drizzle: { columnType: "SQLiteText", types: ["text"], notNull: false },
    message: "posts.title is NOT NULL in the DDL but Drizzle may write NULL",
  });
  assert.equal(
    declared[1]!.message,
    "posts.slug may be NULL in the DDL but is not null in Drizzle",
  );
  assert.match(declared[4]!.message, /ghosts.*no such table/);
  // A table list reads the same; relations and other values are not tables.
  assert.deepEqual(
    compareDrizzleSchema(schema, [users, posts, ghosts]),
    declared,
  );

  // `sound` assumes only what SQLite enforces: TEXT may hold a BLOB, INTEGER
  // and REAL may hold TEXT, and only the INTEGER PRIMARY KEY stays exact.
  const sound = compareDrizzleSchema(schema, { users, posts }, {
    types: "sound",
  });
  assert.deepEqual(
    brief(sound.filter((d) => d.table === "users")),
    ["name", "active", "created", "meta", "score", "bytes", "wide"].map(
      (column) => ["type", "users", column],
    ),
  );
  // CHECKs on typeof() pin a column's storage class under `sound` too.
  const tags = sqliteTable("tags", {
    id: integer().primaryKey(),
    name: text().notNull(),
    n: integer(),
  });
  assert.deepEqual(
    compareDrizzleSchema(
      [
        "CREATE TABLE tags(id INTEGER PRIMARY KEY, name TEXT NOT NULL CHECK(typeof(name) = 'text'), n INTEGER CHECK(n IS NULL OR typeof(n) = 'integer'))",
      ],
      { tags },
      { types: "sound" },
    ),
    [],
  );
  assert.deepEqual(
    sound.find((d) => d.column === "active")?.message,
    "users.active may hold real, text, blob (DDL type INTEGER), but SQLiteBoolean reads only integer",
  );
});

test("Drizzle column names, casing, views and custom columns", () => {
  const tag = customType<{ data: string; driverData: Uint8Array }>({
    dataType: () => "blob",
    fromDriver: (value) => new TextDecoder().decode(value),
  });
  const events = sqliteTable("Events", {
    id: integer().primaryKey(),
    startsAt: integer({ mode: "timestamp" }).notNull(),
    Note: text(),
    bytes: sqliteBytes(),
    wide: sqliteInt64(),
    tag: tag(),
  });
  const names = sqliteTable("names", { name: text().notNull() });
  const schema = [
    "CREATE TABLE events(id INTEGER PRIMARY KEY, starts_at INTEGER NOT NULL, note TEXT, bytes TEXT, wide REAL, tag BLOB)",
    "CREATE TABLE people(id INTEGER PRIMARY KEY, name TEXT NOT NULL)",
    "CREATE VIEW names AS SELECT name FROM people",
  ];
  // Table and column names match as SQLite resolves them, ignoring ASCII case.
  const plain = compareDrizzleSchema(schema, { events, names });
  assert.deepEqual(brief(plain), [
    ["missingColumn", "Events", "startsAt"],
    ["type", "Events", "bytes"],
    ["type", "Events", "wide"],
    ["extraColumn", "Events", "starts_at"],
  ]);
  assert.deepEqual(
    plain.filter((d) => d.kind === "type").map((d) => d.message),
    [
      "Events.bytes may hold text (DDL type TEXT), but sqliteBytes reads only blob",
      "Events.wide may hold real (DDL type REAL), but sqliteInt64 reads only integer",
    ],
  );
  // drizzle({ casing }) names a column by its key; the user's custom decoder
  // is not checked; a Drizzle table over a view is read through the view.
  assert.deepEqual(
    brief(compareDrizzleSchema(schema, { events, names }, { casing: "snake_case" })),
    [
      ["type", "Events", "bytes"],
      ["type", "Events", "wide"],
    ],
  );
  // Each definition of a table is named by its own columns.
  const older = sqliteTable("events", { id: integer().primaryKey() });
  const newer = sqliteTable("events", {
    id: integer().primaryKey(),
    startsAt: integer({ mode: "timestamp" }).notNull(),
  });
  const others = ["note", "bytes", "wide", "tag"].map((c) => ["extraColumn", "events", c]);
  assert.deepEqual(
    brief(compareDrizzleSchema(schema, [older, newer], { casing: "snake_case" })),
    [["extraColumn", "events", "starts_at"], ...others, ...others],
  );
  assert.throws(
    () => compareDrizzleSchema(schema, {}, { types: "exact" as never }),
    /declared or sound/,
  );
  assert.throws(
    () => compareDrizzleSchema(schema, {}, { casing: "kebab" as never }),
    /snake_case or camelCase/,
  );
  assert.throws(
    () => compareDrizzleSchema(["CREATE TABLE"], { events }),
    /SQL describe/,
  );
});

// Every standard Drizzle SQLite column, SQLike's custom columns and one user
// custom column, with the TypeScript type each one decodes to and the errors
// with which it refuses a stored value (an unsafe integer for a number or date,
// a text that does not parse).
const kinds = {
  int: { make: () => integer(), is: (v: unknown) => typeof v === "number" },
  bool: {
    make: () => integer({ mode: "boolean" }),
    is: (v: unknown) => typeof v === "boolean",
  },
  sec: {
    make: () => integer({ mode: "timestamp" }),
    is: (v: unknown) => v instanceof Date,
  },
  ms: {
    make: () => integer({ mode: "timestamp_ms" }),
    is: (v: unknown) => v instanceof Date,
  },
  real: { make: () => real(), is: (v: unknown) => typeof v === "number" },
  text: { make: () => text(), is: (v: unknown) => typeof v === "string" },
  json: { make: () => text({ mode: "json" }), is: () => true },
  num: { make: () => numeric(), is: (v: unknown) => typeof v === "string" },
  numNumber: {
    make: () => numeric({ mode: "number" }),
    is: (v: unknown) => typeof v === "number",
  },
  numBig: {
    make: () => numeric({ mode: "bigint" }),
    is: (v: unknown) => typeof v === "bigint",
  },
  buf: {
    make: () => blob({ mode: "buffer" }),
    is: (v: unknown) => Buffer.isBuffer(v),
  },
  blobJson: { make: () => blob({ mode: "json" }), is: () => true },
  blobBig: {
    make: () => blob({ mode: "bigint" }),
    is: (v: unknown) => typeof v === "bigint",
  },
  bytes: { make: () => sqliteBytes(), is: (v: unknown) => v instanceof Uint8Array },
  int64: { make: () => sqliteInt64(), is: (v: unknown) => typeof v === "bigint" },
  custom: {
    make: customType<{ data: string; driverData: unknown }>({
      dataType: () => "blob",
      fromDriver: (value) => String(value),
    }),
    is: () => true,
  },
} as const;
type Kind = keyof typeof kinds;
const refusals: Partial<Record<Kind, string>> = {
  int: "RangeError",
  sec: "RangeError",
  ms: "RangeError",
  real: "RangeError",
  numNumber: "RangeError",
  json: "SyntaxError",
  blobJson: "SyntaxError",
  blobBig: "SyntaxError",
};
const names = Object.keys(kinds) as Kind[];
const affinities = [
  "INTEGER",
  "REAL",
  "TEXT",
  "BLOB",
  "NUMERIC",
  "",
  "BOOLEAN",
  "DATETIME",
  "JSON",
];
const strict = ["INTEGER", "REAL", "TEXT", "BLOB", "ANY"];
const tables = [
  ...affinities.map((type, i) => ({ name: `t${i}`, type, strict: false })),
  ...strict.map((type, i) => ({ name: `s${i}`, type, strict: true })),
];
const ddl = tables.map(
  (t) =>
    `CREATE TABLE ${t.name}(id INTEGER PRIMARY KEY, ${names.map((k) => `${k} ${t.type}`).join(", ")})${t.strict ? " STRICT" : ""}`,
);
// Every other Drizzle column is not null; the DDL columns all allow NULL.
const drizzleTables = Object.fromEntries(
  tables.map((t) => [
    t.name,
    sqliteTable(t.name, {
      id: integer().primaryKey(),
      ...Object.fromEntries(
        names.map((k, i) => {
          const column = kinds[k].make();
          return [k, i % 2 ? column.notNull() : column];
        }),
      ),
    }),
  ]),
) as unknown as Record<
  string,
  SQLiteTable & Record<string, SQLiteColumn> & { id: SQLiteColumn }
>;
// One row per stored value, with that value in every column of the table.
const stored = ["NULL", ...adversarialValues];
const inserts = tables.flatMap((t) =>
  stored.map(
    (v, i) =>
      `INSERT INTO ${t.name}(id, ${names.join(", ")}) VALUES(${i + 1}, ${names.map(() => v).join(", ")})`,
  ),
);

type Outcome = { value: string; typed: boolean } | { error: string };
// A comparable rendering of a decoded value: -0, bigint, bytes and invalid
// dates stay distinct.
function render(v: unknown): string {
  if (v instanceof Date) return `Date ${v.getTime()}`;
  if (v instanceof Uint8Array)
    return `${v.constructor.name} ${Buffer.from(v).toString("hex")}`;
  if (typeof v === "bigint") return `${v}n`;
  if (typeof v === "number") return Object.is(v, -0) ? "-0" : String(v);
  return `${typeof v} ${JSON.stringify(v, (_, x) => (typeof x === "bigint" ? `${x}n` : x))}`;
}

async function drizzleClients() {
  const wasm = (
    await WebAssembly.instantiate(
      readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"),
      {},
      { builtins: ["js-string"], importedStringConstants: "_" },
    )
  ).instance.exports as unknown as MoonSqlRuntime;
  const clients: (DrizzleClient & { close(): void })[] = [
    new NodeDatabase(":memory:"),
    new MoonDatabase(),
    new MoonDatabase(undefined, undefined, wasm),
  ];
  const sqlite = await sqlite3InitModule(),
    official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  clients.push(Object.assign(official, { close: () => official.raw.close() }));
  return clients;
}

test("Drizzle columns without a difference decode every value the DDL allows on native, the official WASM and SQLike", async () => {
  // Raw values: native SQLite and the six SQLike paths store and read the same.
  const native = new NodeDatabase(":memory:");
  const steps = [
    ...inserts.map((sql, i) => ({ name: `i${i}`, sql, write: true })),
    ...tables.map((t) => ({
      name: `r_${t.name}`,
      sql: `SELECT * FROM ${t.name} ORDER BY id`,
    })),
  ];
  const paths = await sixPaths(ddl, steps);
  const raw = new Map<string, Value[][]>();
  let accepted: boolean[];
  try {
    ddl.forEach((sql) => native.raw.exec(sql));
    accepted = inserts.map((sql) => {
      try {
        native.raw.exec(sql);
        return true;
      } catch {
        return false;
      }
    });
    for (const t of tables)
      raw.set(t.name, nativeValues(native, `SELECT * FROM ${t.name} ORDER BY id`));
    for (const [p, path] of paths.entries()) {
      for (const [i] of inserts.entries())
        assert.equal(
          await path.execute(`i${i}`).then(
            () => true,
            () => false,
          ),
          accepted[i],
          `path ${p}: ${inserts[i]}`,
        );
      for (const t of tables)
        assert.deepEqual(await path.execute(`r_${t.name}`), raw.get(t.name), `path ${p}: ${t.name}`);
    }
  } finally {
    native.close();
    await Promise.all(paths.map((p) => p.close()));
  }

  // Decoded values: each column read alone, so one refused value does not
  // hide the others; the four Drizzle clients agree on every outcome.
  const clients = await drizzleClients();
  const decoded = new Map<string, Outcome[]>();
  try {
    const observed = clients.map((client) => {
      ddl.forEach((sql) => client.run(sql));
      // A STRICT table refuses a value of another type; the six paths above
      // refuse the same ones.
      inserts.forEach((sql, i) => accepted[i] && client.run(sql));
      const db = drizzle(client);
      const out = new Map<string, Outcome[]>();
      for (const t of tables) {
        const table = drizzleTables[t.name]!;
        const ids = raw.get(t.name)!.map((row) => row[0] as bigint);
        for (const k of names) {
          const read = db
            .select({ v: table[k]! })
            .from(table)
            .where(eq(table.id, sql.placeholder("id")))
            .prepare();
          out.set(
            `${t.name}.${k}`,
            ids.map((id) => {
              try {
                const v = read.get({ id })!.v;
                return { value: render(v), typed: v !== null && kinds[k].is(v) };
              } catch (error) {
                const e = error as Error;
                return { error: `${e.name}: ${e.message}` };
              }
            }),
          );
        }
      }
      return out;
    });
    for (const [c, out] of observed.entries())
      assert.deepEqual(out, observed[0], `client ${c}`);
    for (const [key, outcomes] of observed[0]!) decoded.set(key, outcomes);
  } finally {
    clients.forEach((client) => client.close());
  }

  for (const types of ["declared", "sound"] as const) {
    const differences = compareDrizzleSchema(ddl, drizzleTables, { types });
    const columns = new Map(
      describeCatalog(
        {
          schema: ddl,
          queries: tables.map((t) => ({ name: t.name, sql: `SELECT * FROM ${t.name}` })),
        },
        { types },
      ).queries.flatMap((q) =>
        "error" in q ? [] : q.columns.map((c): [string, (typeof q.columns)[number]] => [`${q.name}.${c.name}`, c]),
      ),
    );
    const failures: string[] = [];
    let checked = 0;
    // The DDL allows NULL everywhere: exactly the not-null Drizzle columns differ.
    assert.deepEqual(
      differences.filter((d) => d.kind !== "type").map((d) => `${d.kind} ${d.table}.${d.column}`),
      tables.flatMap((t) =>
        names.filter((_, i) => i % 2).map((k) => `nullable ${t.name}.${k}`),
      ),
    );
    for (const t of tables) {
      const rows = raw.get(t.name)!;
      names.forEach((k, j) => {
        const key = `${t.name}.${k}`;
        const ddlColumn = columns.get(key)!;
        const values = rows.map((row) => row[j + 1]!);
        const difference = differences.find(
          (d) => d.kind === "type" && d.table === t.name && d.column === k,
        );
        if (difference) {
          // A difference names only storage classes the column really holds.
          const held = new Set(values.map(classOf));
          for (const c of ddlColumn.types)
            if (!difference.drizzle!.types!.includes(c) && !held.has(c))
              failures.push(`${types} ${key}: ${c} is never stored`);
          return;
        }
        decoded.get(key)!.forEach((outcome, r) => {
          const c = classOf(values[r]!);
          if (c !== null && !ddlColumn.types.includes(c)) {
            // `declared` holds only for values of the declared types; `sound`
            // types cover every value SQLite stores.
            if (types === "sound") failures.push(`${key}: stored ${c}`);
            return;
          }
          if ("error" in outcome) {
            if (c === null || !outcome.error.startsWith(`${refusals[k]}:`))
              failures.push(`${types} ${key} row ${r + 1}: ${outcome.error}`);
            return;
          }
          checked += 1;
          if (c === null ? outcome.value !== "object null" : !outcome.typed)
            failures.push(`${types} ${key} row ${r + 1}: read ${outcome.value}`);
        });
      });
    }
    assert.deepEqual(failures, []);
    assert.ok(checked > 200, `${types}: ${checked} values checked`);
  }
});
