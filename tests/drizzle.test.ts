import { test } from "node:test";
import assert from "node:assert/strict";
import { eq, sql, and, inArray, relations, TransactionRollbackError } from "drizzle-orm";
import { integer, text, real, sqliteTable } from "drizzle-orm/sqlite-core";
import { drizzle as proxyDrizzle } from "drizzle-orm/sqlite-proxy";
import { DatabaseSync } from "node:sqlite";
import {
  drizzle,
  sqliteBytes,
  sqliteInt64,
  type DrizzleSession,
} from "../adapters/drizzle.ts";
import {
  MoonDatabase,
  type MoonSqlRuntime,
} from "../adapters/moon-database.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { readFileSync } from "node:fs";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { WasmDatabase } from "../adapters/wasm-database.ts";
import type { DrizzleClient } from "../src/drizzle-contract.ts";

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
const posts = sqliteTable("posts", {
  id: integer().primaryKey(),
  user: integer().references(() => users.id),
  title: text(),
});
const schema = { users, posts };
const date = new Date("2026-01-02T03:04:05.000Z");
test("Drizzle CRUD, RETURNING, placeholders and duplicate JOIN columns agree on native/JS/Wasm", async () => {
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
  official.run("PRAGMA foreign_keys=ON");
  clients.push(Object.assign(official, { close: () => official.raw.close() }));
  try {
    const observations = clients.map((client) => {
      client.run(
        "CREATE TABLE users(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL UNIQUE,active INTEGER NOT NULL DEFAULT 1,created INTEGER NOT NULL,meta TEXT,score REAL,bytes BLOB,wide INTEGER)",
      );
      client.run(
        "CREATE TABLE posts(id INTEGER PRIMARY KEY,user INTEGER REFERENCES users(id),title TEXT)",
      );
      const db = drizzle(client, { schema });
      const output: unknown[] = [];
      output.push(
        db
          .insert(users)
          .values({
            name: "\ufeffone\0",
            created: date,
            active: true,
            meta: { n: 1 },
            score: 1,
            bytes: new Uint8Array([0, 255]),
            wide: 9223372036854775807n,
          })
          .returning()
          .get(),
      );
      output.push(
        db
          .insert(users)
          .values({ name: "two", created: date })
          .returning({ id: users.id, title: users.name })
          .all(),
      );
      output.push(
        db
          .insert(users)
          .values({ name: "two", created: date })
          .onConflictDoNothing()
          .returning()
          .all(),
      );
      output.push(
        db
          .insert(users)
          .values({ name: "two", created: date })
          .onConflictDoUpdate({ target: users.name, set: { score: 2.5 } })
          .returning({ id: users.id, score: users.score })
          .get(),
      );
      assert.throws(() =>
        client.run(
          "INSERT INTO users(name,created) VALUES('bad',0) ON CONFLICT(other.name) DO UPDATE SET name='bad'",
        ),
      );
      db.insert(posts).values({ id: 7, user: 1, title: "post" }).run();
      output.push(
        db
          .select({ user: users, post: posts })
          .from(users)
          .leftJoin(posts, eq(users.id, posts.user))
          .orderBy(users.id)
          .all(),
      );
      output.push(
        db
          .update(users)
          .set({ score: sql`${users.score}+1` })
          .where(eq(users.id, 1))
          .returning({
            id: users.id,
            upper: sql<string>`upper(${users.name})`.mapWith(String),
            next: sql<number>`${users.score}+1`.mapWith(Number),
          })
          .get(),
      );
      const prepared = db
        .select({ name: users.name, wide: users.wide })
        .from(users)
        .where(eq(users.id, sql.placeholder("id")))
        .prepare();
      output.push(prepared.get({ id: 1 }));
      output.push(
        db
          .select({ id: users.id })
          .from(users)
          .where(and(inArray(users.id, [1, 2]), eq(users.active, true)))
          .orderBy(users.id)
          .all(),
      );
      output.push(db.delete(users).where(eq(users.id, 2)).returning().all());
      assert.deepEqual(output[0], {
        id: 1,
        name: "\ufeffone\0",
        active: true,
        created: date,
        meta: { n: 1 },
        score: 1,
        bytes: new Uint8Array([0, 255]),
        wide: 9223372036854775807n,
      });
      assert.equal(
        db.select().from(users).where(eq(users.id, 99)).get(),
        undefined,
      );
      return output;
    });
    for (const observation of observations.slice(1))
      assert.deepEqual(observation, observations[0]);
  } finally {
    for (const client of clients) client.close();
  }
});

test("Drizzle transaction/nested rollback and unsafe number RETURNING never publish rejected rows", () => {
  for (const client of [new NodeDatabase(":memory:"), new MoonDatabase()]) {
    try {
      client.run(
        "CREATE TABLE users(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL UNIQUE,active INTEGER NOT NULL DEFAULT 1,created INTEGER NOT NULL,meta TEXT,score REAL,bytes BLOB,wide INTEGER)",
      );
      client.run(
        "CREATE TABLE posts(id INTEGER PRIMARY KEY,user INTEGER REFERENCES users(id),title TEXT)",
      );
      const db = drizzle(client, { schema });
      db.transaction((tx) => {
        tx.insert(users).values({ name: "kept", created: date }).run();
        assert.throws(() =>
          tx.transaction((nested) => {
            nested
              .insert(users)
              .values({ name: "rolled back", created: date })
              .run();
            nested.rollback();
          }),
        );
        tx.insert(users).values({ name: "also kept", created: date }).run();
      });
      assert.deepEqual(
        db.select({ name: users.name }).from(users).orderBy(users.id).all(),
        [{ name: "kept" }, { name: "also kept" }],
      );
      assert.throws(() =>
        db.transaction((tx) => {
          tx.insert(users)
            .values({ name: "outer rollback", created: date })
            .run();
          throw Error("stop");
        }),
      );
      assert.throws(
        () =>
          db
            .insert(users)
            .values({
              id: sql`9007199254740993`,
              name: "unsafe",
              created: date,
            })
            .returning()
            .all(),
        /safe integer/,
      );
      db.transaction((tx) => {
        assert.throws(
          () =>
            tx
              .insert(users)
              .values({
                id: sql`9007199254740993`,
                name: "caught unsafe",
                created: date,
              })
              .returning()
              .all(),
          /safe integer/,
        );
        assert.equal(
          tx.select().from(users).where(eq(users.name, "caught unsafe")).get(),
          undefined,
        );
      });
      assert.throws(
        () =>
          db.transaction(async (tx) => {
            tx.insert(users).values({ name: "async", created: date }).run();
          }),
        /synchronous/,
      );
      assert.deepEqual(
        db.select({ name: users.name }).from(users).orderBy(users.id).all(),
        [{ name: "kept" }, { name: "also kept" }],
      );
    } finally {
      client.close();
    }
  }
});

const authors = sqliteTable("authors", {
  id: integer().primaryKey(),
  name: text().notNull(),
  active: integer({ mode: "boolean" }).notNull(),
  born: integer({ mode: "timestamp_ms" }),
  profile: text({ mode: "json" }).$type<{ tags: string[] }>(),
  rating: real(),
  wide: sqliteInt64(),
  avatar: sqliteBytes(),
});
const books = sqliteTable("books", {
  id: integer().primaryKey(),
  author: integer().notNull(),
  title: text(),
  price: real(),
});
const reviews = sqliteTable("reviews", {
  id: integer().primaryKey(),
  book: integer().notNull(),
  stars: integer(),
  body: text(),
});
const relationalSchema = {
  authors,
  books,
  reviews,
  authorsRelations: relations(authors, ({ many }) => ({ books: many(books) })),
  booksRelations: relations(books, ({ one, many }) => ({
    author: one(authors, { fields: [books.author], references: [authors.id] }),
    reviews: many(reviews),
  })),
  reviewsRelations: relations(reviews, ({ one }) => ({
    book: one(books, { fields: [reviews.book], references: [books.id] }),
  })),
};
const relationalDdl = [
  "CREATE TABLE authors(id INTEGER PRIMARY KEY,name TEXT NOT NULL,active INTEGER NOT NULL,born INTEGER,profile TEXT,rating REAL,wide INTEGER,avatar BLOB)",
  "CREATE TABLE books(id INTEGER PRIMARY KEY,author INTEGER NOT NULL REFERENCES authors(id),title TEXT,price REAL)",
  "CREATE TABLE reviews(id INTEGER PRIMARY KEY,book INTEGER NOT NULL REFERENCES books(id),stars INTEGER,body TEXT)",
  `INSERT INTO authors VALUES(1,'﻿Ada "\\\\ \u{1F600}\n',1,1767323045000,'{"tags":["x"]}',2.0,9223372036854775807,NULL),(2,'Bo',0,NULL,NULL,1e300,-9223372036854775808,NULL),(3,'Cy',1,-1,'{"tags":[]}',0.1,NULL,x'00ff')`,
  "INSERT INTO books VALUES(10,1,'first',0.5),(11,1,NULL,NULL),(12,2,'tab\there',3.0),(13,1,'third',1e-7),(20,3,'blob',NULL)",
  "INSERT INTO reviews VALUES(100,10,5,'good'),(101,10,NULL,NULL),(102,12,3,'ok'),(103,13,4,'fine'),(105,20,2,'blob')",
];
async function relationalClients() {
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
  for (const client of clients)
    for (const statement of relationalDdl) client.run(statement);
  return clients;
}
const relationalQueries = (db: ReturnType<typeof drizzle<typeof relationalSchema>>) => ({
  authors: db.query.authors.findMany({
    columns: { wide: false, avatar: false },
    where: (a, { lt }) => lt(a.id, 3),
    orderBy: (a, { asc }) => [asc(a.id)],
    extras: (a, { sql }) => ({ upper: sql<string>`upper(${a.name})`.as("upper") }),
    with: {
      books: {
        orderBy: (b, { desc }) => [desc(b.id)],
        extras: (b, { sql }) => ({
          doubled: sql<number>`${b.price} * 2`.mapWith(Number).as("doubled"),
        }),
      },
    },
  }),
  books: db.query.books.findMany({
    where: (b, { lt }) => lt(b.id, 20),
    orderBy: (b, { asc }) => [asc(b.id)],
    with: {
      reviews: { columns: { stars: true, body: true }, orderBy: (r, { asc }) => [asc(r.id)] },
      author: { columns: { name: true, active: true, born: true, profile: true, rating: true } },
    },
  }),
  page: db.query.authors.findMany({
    columns: { id: true },
    orderBy: (a, { asc }) => [asc(a.id)],
    limit: 2,
    offset: 1,
    with: { books: { columns: { id: true }, orderBy: (b, { asc }) => [asc(b.id)], limit: 1, offset: 1 } },
  }),
  first: db.query.reviews.findFirst({
    where: (r, { eq }) => eq(r.id, 102),
    with: { book: { columns: { author: false } } },
  }),
  missing: db.query.books.findFirst({ where: (b, { eq }) => eq(b.id, 99), with: { author: true } }),
  empty: db.query.books.findMany({ where: (b, { eq }) => eq(b.id, 99) }),
  noRelation: db.query.books.findMany({
    columns: { id: true },
    where: (b, { eq }) => eq(b.id, 11),
    with: { reviews: true },
  }),
});
/** A relation inside a relation passes a scalar subquery result to json_array. */
const deepRelationalQueries = (db: ReturnType<typeof drizzle<typeof relationalSchema>>) => ({
  tree: db.query.authors.findMany({
    columns: { id: true, name: true },
    where: (a, { lt }) => lt(a.id, 3),
    orderBy: (a, { asc }) => [asc(a.id)],
    with: {
      books: {
        columns: { id: true },
        orderBy: (b, { desc }) => [desc(b.id)],
        with: {
          reviews: { columns: { stars: true }, orderBy: (r, { asc }) => [asc(r.id)] },
          author: { columns: { born: true, profile: true } },
        },
      },
    },
  }),
  first: db.query.reviews.findFirst({
    where: (r, { eq }) => eq(r.id, 102),
    with: { book: { with: { author: { columns: { name: true } }, reviews: true } } },
  }),
});
async function referenceResults<T extends Record<string, unknown>>(
  queries: (db: never) => T,
): Promise<Record<string, unknown>> {
  const native = new DatabaseSync(":memory:");
  for (const statement of relationalDdl) native.exec(statement);
  // Drizzle's sqlite-proxy driver hands rows to its own relational mapper unchanged.
  const reference = proxyDrizzle(
    async (query, params, method) => {
      const statement = native.prepare(query);
      statement.setReturnArrays(true);
      return method === "get"
        ? { rows: statement.get(...(params as never[])) as unknown as unknown[] }
        : { rows: statement.all(...(params as never[])) as unknown as unknown[] };
    },
    { schema: relationalSchema },
  );
  const expected: Record<string, unknown> = {};
  try {
    for (const [name, query] of Object.entries(queries(reference as never)))
      expected[name] = await query;
  } finally {
    native.close();
  }
  return expected;
}
test("Drizzle relational queries match Drizzle's own mapper on native SQLite and agree on SQLike JS/Wasm", async () => {
  const expected = await referenceResults(relationalQueries);
  assert.deepEqual(expected.page, [
    { id: 2, books: [] },
    { id: 3, books: [] },
  ]);
  assert.equal(expected.missing, undefined);
  const clients = await relationalClients();
  try {
    for (const client of clients) {
      const db = drizzle(client, { schema: relationalSchema });
      const actual: Record<string, unknown> = {};
      for (const [name, query] of Object.entries(relationalQueries(db)))
        actual[name] = query.sync();
      assert.deepEqual(actual, expected, client.constructor.name);
      // Thenable, prepared and placeholder forms share the same mapper.
      assert.deepEqual(await relationalQueries(db).authors, expected.authors);
      const byAuthor = db.query.books
        .findMany({
          columns: { title: true },
          where: (b, { eq }) => eq(b.author, sql.placeholder("author")),
          orderBy: (b, { asc }) => [asc(b.id)],
          limit: sql.placeholder("limit"),
          with: { reviews: { columns: { id: true } } },
        })
        .prepare();
      assert.deepEqual(byAuthor.all({ author: 1, limit: 2 }), [
        { title: "first", reviews: [{ id: 100 }, { id: 101 }] },
        { title: null, reviews: [] },
      ]);
      assert.deepEqual(byAuthor.get({ author: 2, limit: 5 }), [
        { title: "tab\there", reviews: [{ id: 102 }] },
      ]);
      const one = db.query.authors
        .findFirst({ columns: { name: true }, where: (a, { eq }) => eq(a.id, sql.placeholder("id")) })
        .prepare();
      assert.deepEqual(one.all({ id: 2 }), { name: "Bo" });
      assert.equal(one.get({ id: 99 }), undefined);
    }
  } finally {
    for (const client of clients) client.close();
  }
});

test("relations inside relations decode either SQLite subtype result and stay rejected by SQLike", async () => {
  // SQLite 3.53.4 keeps the JSON subtype through the inner scalar subquery and
  // 3.54.1 embeds it as text; Drizzle's results are the same either way.
  const expected = await referenceResults(deepRelationalQueries);
  assert.deepEqual((expected.tree as { books: unknown[] }[])[0]!.books[0], {
    id: 13,
    reviews: [{ stars: 4 }],
    author: { born: new Date(1767323045000), profile: { tags: ["x"] } },
  });
  const clients = await relationalClients();
  try {
    for (const client of clients) {
      const db = drizzle(client, { schema: relationalSchema });
      for (const [name, query] of Object.entries(deepRelationalQueries(db))) {
        if (client instanceof MoonDatabase)
          // The reference versions disagree on the raw SQL result, so SQLike rejects it.
          assert.throws(() => query.sync(), /unsupported JSON subtype propagation/, name);
        else assert.deepEqual(query.sync(), expected[name], `${client.constructor.name}: ${name}`);
      }
    }
  } finally {
    for (const client of clients) client.close();
  }
});

test("Drizzle relational queries keep int64, BLOB and safe-number contracts in nested rows", async () => {
  const clients = await relationalClients();
  try {
    const observations = clients.map((client) => {
      const db = drizzle(client, { schema: relationalSchema });
      const wide = db.query.books
        .findMany({
          columns: { id: true },
          where: (b, { inArray }) => inArray(b.id, [10, 12]),
          orderBy: (b, { asc }) => [asc(b.id)],
          with: { author: { columns: { wide: true, rating: true } } },
        })
        .sync();
      assert.deepEqual(wide, [
        { id: 10, author: { wide: 9223372036854775807n, rating: 2 } },
        { id: 12, author: { wide: -9223372036854775808n, rating: 1e300 } },
      ]);
      assert.deepEqual(
        db.query.authors.findFirst({ columns: { avatar: true, born: true }, where: (a, { eq }) => eq(a.id, 3) }).sync(),
        { avatar: new Uint8Array([0, 255]), born: new Date(-1) },
      );
      // SQLite's JSON functions reject BLOB values, so a nested BLOB fails the query.
      assert.throws(
        () =>
          db.query.books
            .findMany({ where: (b, { eq }) => eq(b.author, 3), with: { author: true } })
            .sync(),
        /BLOB/,
      );
      assert.deepEqual(
        db.query.books
          .findMany({
            columns: { id: true },
            where: (b, { eq }) => eq(b.author, 3),
            with: { author: { columns: { avatar: false } } },
          })
          .sync(),
        [
          {
            id: 20,
            author: {
              id: 3,
              name: "Cy",
              active: true,
              born: new Date(-1),
              profile: { tags: [] },
              rating: 0.1,
              wide: null,
            },
          },
        ],
      );
      db.insert(reviews).values({ id: 104, book: 11, stars: sql`9007199254740993` }).run();
      assert.throws(
        () => db.query.reviews.findMany({ where: (r, { eq }) => eq(r.id, 104) }).sync(),
        /safe integer/,
      );
      assert.throws(
        () => db.query.books.findFirst({ where: (b, { eq }) => eq(b.id, 11), with: { reviews: true } }).sync(),
        /safe integer/,
      );
      // An extras JSON object keeps "__proto__" as data and its integers as INTEGER.
      const extra = db.query.books
        .findFirst({
          columns: { id: true },
          where: (b, { eq }) => eq(b.id, 10),
          with: {
            author: {
              columns: {},
              extras: { doc: sql`json_object('__proto__',1,'n',json_array(2.0,3))`.as("doc") },
            },
          },
        })
        .sync() as { author: { doc: Record<string, unknown> } };
      assert.equal(Object.getPrototypeOf(extra.author.doc), Object.prototype);
      assert.deepEqual(Object.entries(extra.author.doc), [
        ["__proto__", 1n],
        ["n", [2, 3n]],
      ]);
      // An extras key named "__proto__" stays an own field of top-level and nested rows.
      const proto = db.query.books
        .findFirst({
          columns: {},
          where: (b, { eq }) => eq(b.id, 10),
          extras: { ["__proto__"]: sql<string>`'top'`.as("p") },
          with: { author: { columns: {}, extras: { ["__proto__"]: sql<string>`'nested'`.as("p") } } },
        })
        .sync() as Record<string, unknown> & { author: Record<string, unknown> };
      for (const [row, value] of [[proto, "top"], [proto.author, "nested"]] as const) {
        assert.equal(Object.getPrototypeOf(row), Object.prototype);
        assert.equal(Object.getOwnPropertyDescriptor(row, "__proto__")?.value, value);
      }
      return extra;
    });
    for (const observation of observations.slice(1))
      assert.deepEqual(observation, observations[0]);
  } finally {
    for (const client of clients) client.close();
  }
});

test("Drizzle relational queries read inside transactions and unknown result mappers stay rejected", async () => {
  for (const client of await relationalClients()) {
    try {
      const db = drizzle(client, { schema: relationalSchema });
      const titles = (tx: typeof db) =>
        tx.query.authors
          .findFirst({
            columns: {},
            where: (a, { eq }) => eq(a.id, 2),
            with: { books: { columns: { title: true }, orderBy: (b, { asc }) => [asc(b.id)] } },
          })
          .sync();
      db.transaction((tx) => {
        tx.insert(books).values({ id: 14, author: 2, title: "kept" }).run();
        assert.throws(() =>
          tx.transaction((nested) => {
            nested.insert(books).values({ id: 15, author: 2, title: "rolled back" }).run();
            assert.deepEqual(titles(nested as never)?.books.length, 3);
            nested.rollback();
          }),
          TransactionRollbackError,
        );
        assert.deepEqual(titles(tx as never), {
          books: [{ title: "tab\there" }, { title: "kept" }],
        });
      });
      assert.deepEqual(titles(db), { books: [{ title: "tab\there" }, { title: "kept" }] });
      const session = (db as unknown as { session: DrizzleSession<never, never> }).session;
      assert.throws(
        () =>
          session.prepareQuery(
            { sql: "SELECT 1", params: [] },
            undefined,
            "all",
            true,
            (rows) => rows,
          ),
        /custom result mappers are supported only/,
      );
    } finally {
      client.close();
    }
  }
});
