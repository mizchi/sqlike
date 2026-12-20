// The order SQLite scans a WITHOUT ROWID table in: its PRIMARY KEY index, with
// the key's collations and the DESC of a column or table constraint. A table
// constraint `PRIMARY KEY(a DESC, b)` keeps its directions without changing
// which INTEGER key is the rowid of a rowid table or is created last in a
// WITHOUT ROWID one. A UNIQUE constraint on the same columns created before
// the key becomes the key's index, which is ascending. Compared with native
// SQLite on plain SQL (JS / Wasm), portable AOT (JS / Wasm) and binary defined
// (JS / Wasm).
import { test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";

const wasm = (
  await WebAssembly.instantiate(
    readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"),
    {},
    { builtins: ["js-string"], importedStringConstants: "_" },
  )
).instance.exports as unknown as typeof js;
const runtimes = [
  ["JS", js],
  ["Wasm", wasm],
] as const;

const schema = [
  "CREATE TABLE w(a, b, c, PRIMARY KEY(a DESC, b)) WITHOUT ROWID",
  "CREATE TABLE wb(a, b, c, PRIMARY KEY(a, b DESC)) WITHOUT ROWID",
  "CREATE TABLE wn(a TEXT COLLATE NOCASE, b, c, PRIMARY KEY(a DESC, b DESC)) WITHOUT ROWID",
  // An INTEGER table-constraint key is created after the UNIQUE constraints.
  "CREATE TABLE wi(a INTEGER, b, c, PRIMARY KEY(a DESC), UNIQUE(b)) WITHOUT ROWID",
  "CREATE TABLE wc(a INTEGER PRIMARY KEY DESC, b UNIQUE, c) WITHOUT ROWID",
  // The UNIQUE index created first is the key's, ascending.
  "CREATE TABLE wu(a, b, c, UNIQUE(a), PRIMARY KEY(a DESC)) WITHOUT ROWID",
  "CREATE TABLE wv(a, b, c, PRIMARY KEY(a DESC), UNIQUE(a)) WITHOUT ROWID",
  "CREATE TABLE wl(a INTEGER, b, c, PRIMARY KEY(a DESC), UNIQUE(a)) WITHOUT ROWID",
  "CREATE TABLE wd(a, b, c, PRIMARY KEY(a DESC, a)) WITHOUT ROWID",
  `CREATE TABLE wq("x""y" /* key */, [b c], c, PRIMARY  KEY ( -- list
    "x""y" DESC , "b c" desc )) WITHOUT ROWID`,
  "CREATE TABLE wk(desc, key, c, PRIMARY KEY(desc DESC, key)) WITHOUT ROWID",
  // A UNIQUE index that covers the result is read instead (S05), so no query
  // here reads only a UNIQUE column.
  "CREATE TABLE wt(a DEFAULT 'desc' UNIQUE, b CHECK (b != 'primary key(a desc)'), c, PRIMARY KEY(b DESC)) WITHOUT ROWID",
  // An INTEGER table-constraint key of a rowid table is still the rowid.
  "CREATE TABLE rr(a INTEGER, b, c, PRIMARY KEY(a DESC))",
  "CREATE TABLE log(v)",
];
const small = "VALUES(2, 'x', 1), (1, 'y', 2), (3, 'z', 3)";
const seed = [
  "INSERT INTO w VALUES(2, 'x', 1), (1, 'y', 2), (3, 'x', 3), (2, 'a', 4), (1, 'b', 5), (3, 'z', 6), ('t', 'q', 8), (x'01', 'r', 9), (2.5, 'm', 10)",
  "INSERT INTO wb VALUES(2, 'x', 1), (1, 'y', 2), (3, 'x', 3), (2, 'a', 4), (1, 'b', 5), (3, 'z', 6)",
  "INSERT INTO wn VALUES('b', 1, 1), ('A', 2, 2), ('a', 3, 3), ('C', 1, 4), ('B', 2, 5), ('c', 3, 6)",
  ...["wi", "wc", "wu", "wv", "wl", "wd", "wq", "wk", "rr"].map((t) => `INSERT INTO ${t} ${small}`),
  "INSERT INTO wt VALUES(2, 'x', 1), (1, 'y', 2), (3, 'z', 3)",
];
const tables = ["w", "wb", "wn", "wi", "wc", "wu", "wv", "wl", "wd", "wq", "wk", "wt", "rr"];
const scans = tables.flatMap((t) => [
  `SELECT * FROM ${t}`,
  `SELECT c FROM ${t} LIMIT 2 OFFSET 1`,
  `SELECT group_concat(c) FROM ${t}`,
]);
const queries = [
  ...scans,
  "SELECT a, b FROM w WHERE a > 1",
  "SELECT a, b FROM w WHERE a < 3",
  "SELECT * FROM w WHERE b = 'x'",
  "SELECT * FROM w WHERE a IN (1, 2)",
  "SELECT * FROM wb WHERE a = 2",
  "SELECT json_group_array(c) FROM w",
  "SELECT group_concat(a || b) FROM wn",
  "SELECT * FROM w ORDER BY c",
  "SELECT * FROM w ORDER BY b",
  "SELECT * FROM wn ORDER BY b",
  "SELECT * FROM wn ORDER BY a DESC",
  "SELECT DISTINCT a FROM w",
  "SELECT DISTINCT a FROM wn",
  "SELECT max(a), min(a) FROM wn",
  "SELECT c, row_number() OVER () FROM w",
  "SELECT x.c AS p, y.c AS q FROM w x, w y WHERE x.c < 3 AND y.c < 3",
  "SELECT c FROM wn UNION ALL SELECT c FROM wc",
  "SELECT (SELECT c FROM w), (SELECT \"b c\" FROM wq)",
  "SELECT c FROM (SELECT * FROM wb)",
  "SELECT rowid, a FROM rr",
  "INSERT INTO log SELECT c FROM w",
  "INSERT INTO log SELECT c FROM wn",
  "SELECT rowid, v FROM log",
];
// A repeated key column (`wd`) is not deduplicated in SQLike's metadata.
const metadata = tables.filter((t) => t !== "wd").flatMap((t) => [`PRAGMA index_list(${t})`, `PRAGMA index_xinfo(${t})`, `PRAGMA index_info(${t})`]).concat(
  ["w_1", "wb_1", "wn_1", "wi_1", "wi_2", "wc_1", "wc_2", "wu_1", "wv_1", "wl_1", "wt_1", "wt_2", "rr_1"].map(
    (name) => `PRAGMA index_xinfo(sqlite_autoindex_${name})`,
  ),
);

test("WITHOUT ROWID scans follow the PRIMARY KEY index on six paths", async () => {
  await compareSixQueries(queries, schema, seed);
});

test("PRIMARY KEY index metadata reports the key's directions on six paths", async () => {
  await compareSixQueries(metadata, schema, seed);
});

/** Each of `checks` on native SQLite after `setup`, and on `moon`. */
const compare = (setup: string[], checks: string[], moon: MoonDatabase, prepared = false) => {
  const native = new NodeDatabase(":memory:");
  try {
    for (const q of setup) {
      native.raw.exec(q);
      if (!prepared) moon.run(q);
    }
    for (const q of checks) assert.deepEqual(moon.values(q), nativeValues(native, q), q);
  } finally {
    native.close();
  }
};

test("PRIMARY KEY and UNIQUE constraints in either order keep SQLite's index order and names", () => {
  const ddls = [
    "CREATE TABLE t(a UNIQUE PRIMARY KEY DESC, b, c) WITHOUT ROWID",
    "CREATE TABLE t(a PRIMARY KEY DESC UNIQUE, b, c) WITHOUT ROWID",
    "CREATE TABLE t(a INTEGER UNIQUE, b, c, PRIMARY KEY(a DESC)) WITHOUT ROWID",
    "CREATE TABLE t(a, b, c, UNIQUE(b, a), PRIMARY KEY(a DESC, b)) WITHOUT ROWID",
    "CREATE TABLE t(a, b, c, UNIQUE(a, b), PRIMARY KEY(a DESC, b DESC)) WITHOUT ROWID",
    "CREATE TABLE t(a COLLATE NOCASE, b, c, UNIQUE(a), PRIMARY KEY(a DESC)) WITHOUT ROWID",
    "CREATE TABLE t(a, b, c, UNIQUE(c), PRIMARY KEY(b DESC), UNIQUE(a)) WITHOUT ROWID",
    "CREATE TABLE t(a INTEGER, b, c, UNIQUE(c), PRIMARY KEY(a), UNIQUE(b)) WITHOUT ROWID",
    "CREATE TABLE t(a, b, c, UNIQUE(c), PRIMARY KEY(a), UNIQUE(b)) WITHOUT ROWID",
    "CREATE TABLE t(a, b, c, UNIQUE(a), PRIMARY KEY(a DESC))",
    "CREATE TABLE t(a, b, c, PRIMARY KEY(a DESC), UNIQUE(a))",
    "CREATE TABLE t(a, b, c, UNIQUE(c), PRIMARY KEY(b DESC), UNIQUE(a))",
    "CREATE TABLE t(a TEXT PRIMARY KEY DESC, b, c)",
  ];
  for (const [, runtime] of runtimes)
    for (const ddl of ddls) {
      const native = new DatabaseSync(":memory:");
      native.exec(ddl);
      const names = (native.prepare("PRAGMA index_list(t)").all() as { name: string }[]).map((r) => r.name);
      native.close();
      compare(
        [ddl, `INSERT INTO t ${small}`],
        [
          "SELECT * FROM t",
          "PRAGMA index_list(t)",
          "PRAGMA index_xinfo(t)",
          ...names.flatMap((n) => [`PRAGMA index_xinfo(${n})`, `PRAGMA index_info(${n})`]),
        ],
        new MoonDatabase(undefined, undefined, runtime),
      );
    }
});

test("a SQLite file with DESC keys imports in its index order, and its image restores", () => {
  const setup = [
    schema[0]!,
    schema[2]!,
    schema[4]!,
    schema[5]!,
    "CREATE TABLE r(a, b, c, PRIMARY KEY(a DESC, b))",
    seed[0]!,
    seed[2]!,
    `INSERT INTO wc ${small}`,
    `INSERT INTO wu ${small}`,
    `INSERT INTO r ${small}`,
  ];
  const checks = [
    "SELECT * FROM w",
    "SELECT * FROM wn",
    "SELECT * FROM wc",
    "SELECT * FROM wu",
    "SELECT * FROM r",
    "PRAGMA index_xinfo(w)",
    "PRAGMA index_xinfo(sqlite_autoindex_r_1)",
  ];
  const dir = mkdtempSync(join(tmpdir(), "sqlike-pk-order-"));
  try {
    const file = join(dir, "db.sqlite");
    const created = new DatabaseSync(file);
    setup.forEach((q) => created.exec(q));
    created.close();
    const image = readFileSync(file);
    for (const [label, runtime] of runtimes) {
      const imported = new MoonDatabase(undefined, undefined, runtime);
      const connection = (imported as unknown as { connection: unknown }).connection;
      const loaded = JSON.parse(runtime.database_import_sqlite_base64(connection, image.toString("base64")));
      assert.deepEqual(loaded, {}, label);
      const restored = new MoonDatabase(imported.dump(), undefined, runtime);
      for (const moon of [imported, restored]) {
        compare(setup, checks, moon, true);
        // Later writes keep the index order.
        moon.run("INSERT INTO w VALUES(0, 'n', 0), (9, 'n', 0)");
        assert.deepEqual(moon.values("SELECT a FROM w WHERE c = 0"), [[9n], [0n]], label);
      }
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("SQLite 3.53.4 and 3.54.1 agree on every query", async () => {
  const sqlite = await sqlite3InitModule();
  const native = new NodeDatabase(":memory:"),
    official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  try {
    for (const q of [...schema, ...seed]) {
      native.raw.exec(q);
      official.raw.exec(q);
    }
    for (const sql of [...queries, ...metadata]) {
      if (sql.startsWith("INSERT")) {
        native.raw.exec(sql);
        official.raw.exec(sql);
      } else assert.deepEqual(official.values(sql), nativeValues(native, sql), sql);
    }
  } finally {
    native.close();
    official.raw.close();
  }
});
