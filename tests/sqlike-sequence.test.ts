// SQLite's `sqlite_sequence` against native SQLite: the table the first
// AUTOINCREMENT table creates, the rows a statement writes when it succeeds
// (the counter it read at its start, the last table it counted first, a row
// of 0 for a table it counted but did not write), the values SQL writes to it
// and how the next rowid reads them, DROP TABLE and RENAME, the statements
// SQLite refuses on it, and the states saved before SQLike kept the table.
import { test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { pathToFileURL } from "node:url";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import * as runtime from "../_build/js/release/build/mizchi/litestream-example/runtime/runtime.js";
import * as compiler from "../_build/js/release/build/mizchi/sqlike/compiler/compiler.js";
import * as defined from "../_build/js/release/build/mizchi/sqlike/defined/defined.js";
import { buildCatalog } from "../scripts/aot-compiler.ts";
import { buildDefinedCatalog } from "../scripts/defined-compiler.ts";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { aotValue } from "../src/aot-values.ts";
import { pack } from "../src/protocol.ts";
import type { Cell, Value } from "../src/contract.ts";
import type { CatalogSource } from "../src/aot-contract.ts";
import { analyzeCatalogRequirements } from "../scripts/analyze-catalog.ts";
import { buildSqlikeRuntime } from "../scripts/build-sqlike-runtime.ts";
import { defineSqlike } from "../src/sqlike-features.ts";
import { openCompiled } from "../src/sqlike-runtime.ts";
import { createDefinedDatabase } from "../adapters/defined-database-core.ts";
import { definedWasm } from "../adapters/defined-wasm.ts";

type Runtime = typeof js;
const wasm = (
  await WebAssembly.instantiate(
    readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"),
    {},
    { builtins: ["js-string"], importedStringConstants: "_" },
  )
).instance.exports as unknown as Runtime;

type Out = Value[][] | { error: string };
type Run = (query: string) => Out;

const nativeSide = (db = new DatabaseSync(":memory:")): Run => (query) => {
  try {
    const stmt = db.prepare(query);
    stmt.setReadBigInts(true);
    stmt.setReturnArrays(true);
    if (stmt.columns().length === 0) {
      stmt.run();
      return [];
    }
    return stmt.all() as unknown as Value[][];
  } catch (error) {
    return { error: (error as Error).message };
  }
};
const sqlikeSide = (r: Runtime, db = r.database_open()): Run => (query) => {
  const out = JSON.parse(r.database_exec(db, query, "[]", false));
  if (out.error) return { error: String(out.error.message ?? out.error) };
  return ((out.rows ?? []) as Record<string, Cell>[]).map((row) => Object.values(row).map(aotValue));
};

const scripts: string[][] = [
  // Created after the first AUTOINCREMENT table; one row per table written.
  [
    "CREATE TABLE t(x)",
    "SELECT * FROM sqlite_sequence",
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "PRAGMA schema_version",
    "CREATE TABLE b(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "SELECT type, name, tbl_name, sql FROM sqlite_schema",
    "SELECT * FROM sqlite_sequence",
    "PRAGMA table_info(sqlite_sequence)",
    "PRAGMA table_xinfo(sqlite_sequence)",
    "PRAGMA index_list(sqlite_sequence)",
    "INSERT INTO b(v) VALUES(1)",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT rowid, name, seq, typeof(seq) FROM sqlite_sequence",
    "UPDATE sqlite_sequence SET seq = 100 WHERE name = 'a'",
    "INSERT INTO a(v) VALUES(2)",
    "SELECT * FROM a",
    "DELETE FROM sqlite_sequence",
    "INSERT INTO a(v) VALUES(3)",
    "SELECT * FROM a",
    "SELECT rowid, * FROM sqlite_sequence",
    "SELECT count(*) FROM sqlite_schema",
    "DROP TABLE a",
    "DROP TABLE b",
    "SELECT name FROM sqlite_schema",
    "SELECT * FROM sqlite_sequence",
  ],
  // The first row of the name counts; the value is read as CAST AS INTEGER.
  [
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "INSERT INTO sqlite_sequence VALUES('a', 50)",
    "INSERT INTO a(v) VALUES(1)",
    "INSERT INTO sqlite_sequence VALUES('a', 80)",
    "INSERT INTO a(v) VALUES(1)",
    "INSERT INTO sqlite_sequence VALUES('zz', 3)",
    "SELECT rowid, *, typeof(seq) FROM sqlite_sequence",
    "UPDATE sqlite_sequence SET seq = '12' WHERE rowid = 1",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT rowid, *, typeof(seq) FROM sqlite_sequence",
    "UPDATE sqlite_sequence SET seq = ' 120abc' WHERE rowid = 1",
    "INSERT INTO a(v) VALUES(1)",
    "UPDATE sqlite_sequence SET seq = 130.7 WHERE rowid = 1",
    "INSERT INTO a(v) VALUES(1)",
    "UPDATE sqlite_sequence SET seq = x'313735' WHERE rowid = 1",
    "INSERT INTO a(v) VALUES(1)",
    "UPDATE sqlite_sequence SET seq = '1e3' WHERE rowid = 1",
    "INSERT INTO a(v) VALUES(1)",
    "UPDATE sqlite_sequence SET seq = NULL WHERE rowid = 1",
    "INSERT INTO a(v) VALUES(1)",
    "UPDATE sqlite_sequence SET seq = 'abc' WHERE rowid = 1",
    "INSERT INTO a(v) VALUES(1)",
    "UPDATE sqlite_sequence SET seq = -5 WHERE rowid = 1",
    "DELETE FROM a",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT * FROM a",
    "SELECT rowid, *, typeof(seq) FROM sqlite_sequence",
    // A value the statement does not pass stays as written.
    "UPDATE sqlite_sequence SET seq = '600' WHERE rowid = 1",
    "INSERT INTO a(id, v) VALUES(300, 1)",
    "SELECT rowid, *, typeof(seq) FROM sqlite_sequence",
    "INSERT INTO a(id, v) VALUES(700, 1)",
    "SELECT rowid, *, typeof(seq) FROM sqlite_sequence",
    "UPDATE sqlite_sequence SET seq = 9223372036854775806",
    "INSERT INTO a(v) VALUES(1)",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT max(id) FROM a",
    "UPDATE sqlite_sequence SET seq = 1e300",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT rowid, * FROM sqlite_sequence",
  ],
  // Conflicts, upserts and REPLACE still take a rowid; UPDATE does not count.
  [
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v UNIQUE)",
    "INSERT INTO a(v) VALUES(1)",
    "UPDATE a SET id = 1000",
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT INTO a(v) VALUES(2)",
    "INSERT OR IGNORE INTO a(v) VALUES(2)",
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT OR REPLACE INTO a(v) VALUES(2)",
    "INSERT INTO a(v) VALUES(3), (3)",
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT INTO a(v) VALUES(9) ON CONFLICT(v) DO UPDATE SET v = 10",
    "INSERT INTO a(v) VALUES(9) ON CONFLICT(v) DO UPDATE SET v = 11",
    "INSERT INTO a(v) VALUES(11) ON CONFLICT(v) DO NOTHING",
    "SELECT * FROM a",
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT INTO a(v) VALUES(7) RETURNING id, (SELECT seq FROM sqlite_sequence)",
    "SELECT changes(), last_insert_rowid()",
    "SELECT * FROM sqlite_sequence JOIN a ON a.id = sqlite_sequence.seq",
  ],
  // A row of 0 for a table counted but not written; explicit rowids.
  [
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "INSERT INTO a(v) SELECT 1 WHERE 0",
    "SELECT rowid, * FROM sqlite_sequence",
    "DELETE FROM sqlite_sequence",
    "INSERT INTO a(id, v) VALUES(0, 1)",
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT INTO a(id, v) VALUES(-3, 1)",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT rowid, * FROM sqlite_sequence",
    "REPLACE INTO sqlite_sequence VALUES('a', 10)",
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT rowid, * FROM sqlite_sequence",
    "DELETE FROM sqlite_sequence WHERE rowid = 1",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT rowid, * FROM sqlite_sequence",
    "SELECT * FROM a",
    "INSERT INTO a(v) VALUES(1), (abs(-9223372036854775808))",
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT INTO a(id, v) VALUES(9223372036854775807, 1)",
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT rowid, * FROM sqlite_sequence",
  ],
  // The tables a statement's triggers can write, counted when it starts and
  // written the last first, even for a trigger whose WHEN is false.
  [
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TABLE b(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TRIGGER ta AFTER INSERT ON a BEGIN INSERT INTO b(v) VALUES(new.v); INSERT INTO c(v) VALUES(new.v); END",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT rowid, * FROM sqlite_sequence",
    "CREATE TABLE log(x)",
    "CREATE TRIGGER tl AFTER INSERT ON b BEGIN INSERT INTO log SELECT seq FROM sqlite_sequence WHERE name = 'b'; END",
    "INSERT INTO b(v) VALUES(2), (3)",
    "INSERT INTO a(v) SELECT seq FROM sqlite_sequence",
    "SELECT * FROM log",
    "SELECT rowid, * FROM sqlite_sequence",
    "CREATE TRIGGER td AFTER INSERT ON c BEGIN DELETE FROM sqlite_sequence; END",
    "INSERT INTO c(v) VALUES(5)",
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT INTO a(v) VALUES(6)",
    "SELECT rowid, * FROM sqlite_sequence",
  ],
  [
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TABLE t(x)",
    "CREATE TRIGGER tr AFTER INSERT ON t WHEN 0 BEGIN INSERT INTO a(v) VALUES(1); END",
    "INSERT INTO t VALUES(1)",
    "SELECT rowid, * FROM sqlite_sequence",
    "CREATE TABLE b(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TRIGGER tu AFTER UPDATE OF x ON t BEGIN INSERT INTO b(v) VALUES(1); END",
    "UPDATE t SET x = x",
    "SELECT rowid, * FROM sqlite_sequence",
    "CREATE TABLE c(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TRIGGER td AFTER DELETE ON t BEGIN INSERT INTO c(v) VALUES(1); END",
    "DELETE FROM t WHERE 0",
    "SELECT rowid, * FROM sqlite_sequence",
    "CREATE TABLE d(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TRIGGER tv AFTER UPDATE OF v ON a BEGIN INSERT INTO d(v) VALUES(1); END",
    "UPDATE a SET id = id WHERE 0",
    "SELECT rowid, * FROM sqlite_sequence",
    "UPDATE a SET v = 1 WHERE 0",
    "SELECT rowid, * FROM sqlite_sequence",
  ],
  // An upsert's UPDATE triggers count before the AFTER INSERT triggers, and
  // the newest trigger first.
  [
    "CREATE TABLE t(k UNIQUE, v)",
    "CREATE TABLE x(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TABLE y(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TRIGGER tu AFTER UPDATE ON t BEGIN INSERT INTO x(v) VALUES(1); END",
    "CREATE TRIGGER ti AFTER INSERT ON t BEGIN INSERT INTO y(v) VALUES(1); END",
    "INSERT INTO t VALUES(1, 1) ON CONFLICT(k) DO UPDATE SET v = 2",
    "SELECT rowid, * FROM sqlite_sequence",
  ],
  [
    "CREATE TABLE t(k UNIQUE, v)",
    "CREATE TABLE x(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TABLE y(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TRIGGER t1 AFTER UPDATE ON t BEGIN INSERT INTO x(v) VALUES(1); END",
    "CREATE TRIGGER t2 AFTER UPDATE ON t BEGIN INSERT INTO y(v) VALUES(1); END",
    "INSERT INTO t VALUES(1, 1)",
    "UPDATE t SET v = 3",
    "SELECT rowid, * FROM sqlite_sequence",
  ],
  [
    "CREATE TABLE t(k UNIQUE, v)",
    "CREATE TABLE x(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TABLE y(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TRIGGER td AFTER DELETE ON t BEGIN INSERT INTO x(v) VALUES(1); END",
    "CREATE TRIGGER ti AFTER INSERT ON t BEGIN INSERT INTO y(v) VALUES(1); END",
    "PRAGMA recursive_triggers = 1",
    "INSERT OR REPLACE INTO t VALUES(1, 1)",
    "SELECT rowid, * FROM sqlite_sequence",
  ],
  // Foreign key actions count after the triggers, also under DROP TABLE.
  [
    "PRAGMA foreign_keys = 1",
    "CREATE TABLE p(id INTEGER PRIMARY KEY)",
    "CREATE TABLE c(pid REFERENCES p ON DELETE CASCADE)",
    "CREATE TABLE x(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TABLE y(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TRIGGER tc AFTER DELETE ON c BEGIN INSERT INTO x(v) VALUES(old.pid); END",
    "CREATE TRIGGER tp AFTER DELETE ON p BEGIN INSERT INTO y(v) VALUES(old.id); END",
    "INSERT INTO p VALUES(1), (2), (3)",
    "INSERT INTO c VALUES(1), (2), (3)",
    "DELETE FROM p WHERE id = 1",
    "SELECT rowid, * FROM sqlite_sequence",
    "DROP TABLE p",
    "SELECT * FROM x",
    "SELECT * FROM y",
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT INTO x(v) VALUES(9)",
    "SELECT * FROM x",
  ],
  // DROP TABLE deletes the rows of its name, RENAME renames those of any
  // table, both comparing the name exactly.
  [
    "CREATE TABLE x(id INTEGER PRIMARY KEY, v)",
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TABLE b(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "INSERT INTO sqlite_sequence VALUES('x', 5)",
    "INSERT INTO b(v) VALUES(1)",
    "INSERT INTO a(v) VALUES(1)",
    "INSERT INTO sqlite_sequence VALUES('a', 50)",
    "ALTER TABLE x RENAME TO y",
    "SELECT rowid, * FROM sqlite_sequence",
    "DROP TABLE y",
    "DROP TABLE a",
    "SELECT rowid, * FROM sqlite_sequence",
    'ALTER TABLE b RENAME TO "B2"',
    "SELECT rowid, * FROM sqlite_sequence",
    "INSERT INTO b2(v) VALUES(2)",
    "SELECT * FROM b2",
    "SELECT rowid, * FROM sqlite_sequence",
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT * FROM a",
    "SELECT name FROM sqlite_schema",
  ],
  [
    "CREATE TABLE Aa(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "INSERT INTO aa(v) VALUES(1)",
    "UPDATE sqlite_sequence SET name = 'AA'",
    "INSERT INTO aa(v) VALUES(1)",
    "SELECT rowid, * FROM sqlite_sequence",
    "SELECT * FROM aa",
    "SELECT count(*) FROM sqlite_sequence WHERE name = 'aa'",
    "SELECT * FROM sqlite_sequence WHERE name = 'aa' COLLATE NOCASE",
    "DROP TABLE aa",
    "SELECT rowid, * FROM sqlite_sequence",
  ],
  // A transaction or savepoint rolls the table and its rows back.
  [
    "BEGIN",
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "SELECT name FROM sqlite_schema",
    "ROLLBACK",
    "SELECT name FROM sqlite_schema",
    "SELECT * FROM sqlite_sequence",
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "SAVEPOINT s",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT * FROM sqlite_sequence",
    "ROLLBACK TO s",
    "SELECT * FROM sqlite_sequence",
    "RELEASE s",
    "BEGIN",
    "INSERT INTO a(v) VALUES(1)",
    "UPDATE sqlite_sequence SET seq = 40",
    "COMMIT",
    "INSERT INTO a(v) VALUES(1)",
    "SELECT * FROM a",
    "SELECT rowid, * FROM sqlite_sequence",
  ],
  // What SQLite refuses, and what reads it like any table.
  [
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "INSERT INTO a(v) VALUES(1)",
    "DROP TABLE sqlite_sequence",
    "DROP TABLE IF EXISTS sqlite_sequence",
    "DROP VIEW sqlite_sequence",
    "DROP TABLE SQLITE_SEQUENCE",
    "CREATE INDEX i ON sqlite_sequence(name)",
    "CREATE INDEX IF NOT EXISTS sqlite_i ON sqlite_sequence(name)",
    "CREATE INDEX a ON sqlite_sequence(name)",
    "CREATE TRIGGER tr AFTER INSERT ON sqlite_sequence BEGIN SELECT 1; END",
    "CREATE TRIGGER sqlite_tr AFTER INSERT ON sqlite_sequence BEGIN SELECT 1; END",
    "ALTER TABLE sqlite_sequence ADD COLUMN z",
    "ALTER TABLE sqlite_sequence RENAME TO s",
    "ALTER TABLE a RENAME TO sqlite_sequence",
    "CREATE TABLE sqlite_sequence(name, seq)",
    "CREATE TABLE IF NOT EXISTS a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE VIEW v AS SELECT * FROM sqlite_sequence",
    "SELECT * FROM v",
    "CREATE TABLE z AS SELECT * FROM sqlite_sequence",
    "SELECT * FROM z",
    "SELECT sql FROM sqlite_schema WHERE name = 'z'",
    "DELETE FROM sqlite_sequence RETURNING *",
    "INSERT INTO sqlite_sequence(name, seq) VALUES('a', 3) RETURNING rowid, *",
    "UPDATE sqlite_sequence SET seq = seq + 1 RETURNING *",
    "INSERT INTO a(v) VALUES(1) RETURNING id",
  ],
  // DROP TABLE runs FK actions as it deletes, so its triggers count here.
  [
    "PRAGMA foreign_keys=ON",
    "CREATE TABLE p(x)",
    "CREATE TABLE c(x REFERENCES p(x) ON DELETE CASCADE)",
    "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TRIGGER tc AFTER DELETE ON c BEGIN INSERT INTO a(v) VALUES(old.x); END",
    "DROP TABLE p",
    "SELECT * FROM sqlite_sequence",
    "SELECT * FROM a",
    "CREATE TABLE p(x)",
    "INSERT INTO c VALUES(NULL)",
    "DROP TABLE p",
    "SELECT * FROM sqlite_sequence",
  ],
  // A trigger is counted once for each conflict policy it runs under: the
  // REPLACE that deletes a row and the IGNORE that does not, in either order.
  ...["INSERT OR IGNORE INTO mid VALUES(1)", "INSERT OR REPLACE INTO mid SELECT 2 WHERE 0"].map((first, i, all) => [
    "PRAGMA recursive_triggers=ON",
    "CREATE TABLE root(x)",
    "CREATE TABLE mid(x)",
    "CREATE TABLE victim(id INTEGER PRIMARY KEY)",
    "CREATE TABLE log(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TRIGGER vd AFTER DELETE ON victim BEGIN INSERT INTO log(v) VALUES(old.id); END",
    "CREATE TRIGGER mi AFTER INSERT ON mid BEGIN INSERT INTO victim VALUES(1); END",
    `CREATE TRIGGER ri AFTER INSERT ON root BEGIN ${first}; ${all[1 - i]}; END`,
    "INSERT INTO root VALUES(0)",
    "SELECT * FROM sqlite_sequence",
    "SELECT * FROM log",
  ]),
  // An FK action runs under ABORT whatever the statement's policy, so REPLACE
  // on the parent does not make the child's triggers delete.
  [
    "PRAGMA foreign_keys=ON",
    "PRAGMA recursive_triggers=ON",
    "CREATE TABLE p(id INTEGER PRIMARY KEY, v)",
    "CREATE TABLE c(pid REFERENCES p ON DELETE CASCADE, w)",
    "CREATE TABLE log(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
    "CREATE TABLE victim(id INTEGER PRIMARY KEY)",
    "CREATE TRIGGER vd AFTER DELETE ON victim BEGIN INSERT INTO log(v) VALUES(1); END",
    "CREATE TRIGGER cd AFTER DELETE ON c BEGIN INSERT INTO victim VALUES(1); END",
    "CREATE TABLE root(x)",
    "CREATE TRIGGER r1 AFTER INSERT ON root BEGIN INSERT OR IGNORE INTO p VALUES(1,'x'); INSERT OR REPLACE INTO p SELECT 1,'y' WHERE 0; END",
    "INSERT INTO root VALUES(0)",
    "SELECT * FROM sqlite_sequence",
  ],
];

test("sqlite_sequence matches SQLite on native, JS and Wasm SQL", () => {
  for (const script of scripts) {
    const native = nativeSide();
    const sides = [sqlikeSide(js), sqlikeSide(wasm)];
    for (const query of script) {
      const expected = native(query);
      for (const [i, side] of sides.entries())
        assert.deepEqual(side(query), expected, `${i ? "wasm" : "js"}: ${query}`);
    }
  }
});

test("sqlite_sequence: SQLite 3.53.4 and 3.54.1 agree on every script", async () => {
  const sqlite = await sqlite3InitModule();
  for (const script of scripts) {
    const native = nativeSide();
    const db = new sqlite.oo1.DB(":memory:");
    try {
      for (const query of script) {
        let official: Out;
        try {
          official = db.exec(query, { rowMode: "array", returnValue: "resultRows" }) as Value[][];
        } catch (error) {
          official = { error: (error as Error).message.replace(/^SQLITE_\w+: sqlite3 result code \d+: /, "") };
        }
        const expected = native(query);
        // sqlite-wasm returns numbers where node:sqlite returns safe bigints.
        const normal = (o: Out) =>
          JSON.stringify(o, (_k, v) =>
            typeof v === "bigint"
              ? Number.isSafeInteger(Number(v))
                ? Number(v)
                : v.toString()
              : v instanceof Uint8Array
                ? [...v]
                : v,
          );
        assert.equal(normal(official), normal(expected), query);
      }
    } finally {
      db.close();
    }
  }
});

// Catalog statements on every path: plain SQL, portable AOT and binary
// defined, each on JS and Wasm.
test("sqlite_sequence matches SQLite on six paths", async () => {
  await compareSixQueries(
    [
      "SELECT rowid, * FROM sqlite_sequence",
      "INSERT INTO a(v) VALUES(1), (2)",
      "INSERT INTO t VALUES(10)",
      "SELECT rowid, * FROM sqlite_sequence",
      "UPDATE sqlite_sequence SET seq = 100 WHERE name = 'a'",
      "INSERT INTO a(v) VALUES(3)",
      "INSERT OR IGNORE INTO a(v) VALUES(3)",
      "SELECT * FROM a",
      "SELECT rowid, name, seq, typeof(seq) FROM sqlite_sequence",
      "UPDATE sqlite_sequence SET seq = '7' WHERE name = 'b'",
      "INSERT INTO b(v) VALUES(1)",
      "DELETE FROM sqlite_sequence WHERE name = 'c'",
      "UPDATE t SET x = x",
      "SELECT rowid, * FROM sqlite_sequence",
      "INSERT INTO c(v) VALUES(5)",
      "SELECT * FROM c",
      "SELECT rowid, *, typeof(seq) FROM sqlite_sequence",
      "INSERT INTO sqlite_sequence VALUES('zz', 3) RETURNING rowid, *",
      "DELETE FROM sqlite_sequence WHERE name = 'a' RETURNING *",
      "INSERT INTO a(v) SELECT 9 WHERE 0",
      "SELECT rowid, * FROM sqlite_sequence",
      "INSERT INTO a(v) VALUES(4) RETURNING id",
    ],
    [
      "CREATE TABLE t(x)",
      "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v UNIQUE)",
      "CREATE TABLE b(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
      "CREATE TABLE c(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
      "CREATE TRIGGER tt AFTER INSERT ON t BEGIN INSERT INTO b(v) VALUES(new.x); INSERT INTO c(v) VALUES(new.x); END",
      "CREATE TRIGGER tw AFTER UPDATE OF x ON t WHEN 0 BEGIN INSERT INTO c(v) VALUES(1); END",
    ],
  );
});

const autoincrement = [
  "CREATE TABLE t(x)",
  "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
  "CREATE TABLE b(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
  "CREATE TABLE c(id INTEGER PRIMARY KEY AUTOINCREMENT, v)",
];

// A catalog leaves out the empty table, so its artifact and schemaId are those
// of the catalogs compiled before SQLike kept it; loading puts it back.
test("compiled catalogs leave out the empty sqlite_sequence", () => {
  const source = { schema: autoincrement, queries: [{ name: "q", sql: "SELECT * FROM sqlite_sequence" }] };
  const built = buildCatalog(source);
  assert.deepEqual(
    JSON.parse(built.artifact).schema.tables.map((t: { name: string }) => t.name),
    ["t", "a", "b", "c"],
  );
  const defined = buildDefinedCatalog(source);
  assert.ok(!Buffer.from(defined.schema).includes("sqlite_sequence"));
  const db = runtime.aot_open(built.artifact, "");
  const r = JSON.parse(runtime.aot_execute(db, "q", "[]"));
  assert.deepEqual(r.rows ?? r.error, []);
});

// States saved before SQLike kept the table carry each table's counter: the
// table is rebuilt from them after the first AUTOINCREMENT table.
test("images and deltas saved without sqlite_sequence gain it from their counters", () => {
  for (const r of [js, wasm]) {
    const db = r.database_open();
    const run = sqlikeSide(r, db);
    for (const q of [
      ...autoincrement,
      "INSERT INTO b(v) VALUES(1), (2), (3)",
      "INSERT INTO a(v) VALUES(1)",
      "DELETE FROM b WHERE id = 3",
    ])
      assert.deepEqual(run(q), []);
    const legacy = (state: { tables: { name: string }[] }) => {
      state.tables = state.tables.filter((t) => t.name !== "sqlite_sequence");
      return state;
    };
    const image = JSON.parse(r.database_dump(db));
    image.state = legacy(image.state);
    const restored = r.database_open();
    assert.equal(r.database_restore(restored, JSON.stringify(image)), "{}");
    const read = sqlikeSide(r, restored);
    assert.deepEqual(read("SELECT name FROM sqlite_schema"), [["t"], ["a"], ["sqlite_sequence"], ["b"], ["c"]]);
    assert.deepEqual(read("SELECT rowid, * FROM sqlite_sequence"), [
      [1n, "a", 1n],
      [2n, "b", 3n],
    ]);
    assert.deepEqual(read("INSERT INTO b(v) VALUES(4) RETURNING id"), [[4n]]);

    // A full flush state and a delta, both written without the table.
    const source = r.database_open();
    const write = sqlikeSide(r, source);
    for (const q of [...autoincrement, "INSERT INTO a(v) VALUES(1)"]) write(q);
    const full = JSON.parse(r.database_delta(source, true));
    r.database_ack_delta(source, full.serial);
    write("INSERT INTO c(v) VALUES(1), (2)");
    write("INSERT INTO a(v) VALUES(2)");
    const delta = JSON.parse(r.database_delta(source, false));
    assert.equal(delta.format, "sqlike-flush@2");
    full.state = legacy(full.state);
    const meta = JSON.parse(JSON.stringify(delta.meta));
    meta.sequences = meta.sequences.filter((s: [string]) => s[0] !== "sqlite_sequence");
    delta.meta = meta;
    delta.edits = delta.edits.filter((e: unknown[]) => e[1] !== "sqlite_sequence");
    const replica = r.database_open();
    assert.equal(r.database_apply_delta(replica, JSON.stringify(full)), "{}");
    assert.equal(r.database_apply_delta(replica, JSON.stringify(delta)), "{}");
    const check = sqlikeSide(r, replica);
    assert.deepEqual(check("SELECT rowid, * FROM sqlite_sequence"), [
      [1n, "a", 2n],
      [2n, "c", 2n],
    ]);
    assert.deepEqual(check("INSERT INTO c(v) VALUES(3) RETURNING id"), [[3n]]);
  }
});

// States the release before this one saved for an AUTOINCREMENT catalog: the
// compiled artifact, an AOT image, full and incremental AOT flushes and a
// defined snapshot. The artifact and programId are unchanged, so each loads,
// and the table is rebuilt from the counters they carry.
test("states saved before SQLike kept sqlite_sequence load with the same programId", async () => {
  const saved = JSON.parse(readFileSync("tests/fixtures/sqlike/pre-sequence-states.json", "utf8"));
  assert.equal(compiler.compile_program(JSON.stringify(saved.catalog)), saved.artifact);
  const aotWasm = (
    await WebAssembly.instantiate(
      readFileSync("_build/wasm-gc/release/build/mizchi/litestream-example/runtime/runtime.wasm"),
      {},
      { builtins: ["js-string"], importedStringConstants: "_" },
    )
  ).instance.exports as unknown as typeof runtime;
  const definedJsWasm = definedWasm(
    (
      await WebAssembly.instantiate(
        readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/defined/defined.wasm"),
        {},
        { builtins: ["js-string"], importedStringConstants: "_" },
      )
    ).instance.exports,
  );
  const text = (v: string) => JSON.stringify([{ t: "text", v }]);
  const ids = (out: string) => (JSON.parse(out).rows as Cell[][]).map((row) => row.map(aotValue));
  const counters = (dump: string) => {
    const tables = JSON.parse(dump).state.tables as { name: string; rows: { id: string; values: unknown[] }[] }[];
    assert.deepEqual(tables.map((t) => t.name), ["t", "a", "sqlite_sequence", "b"]);
    return tables.find((t) => t.name === "sqlite_sequence")!.rows.map((r) => [r.id, ...r.values]);
  };
  for (const r of [runtime, aotWasm]) {
    const db = r.aot_open(saved.artifact, saved.image);
    assert.equal(JSON.parse(r.aot_info(db)).programId, saved.programId);
    assert.equal(r.aot_execute(db, "addA", text("n")).includes("error"), false);
    assert.deepEqual(ids(r.aot_execute(db, "ids", "[]")), [[1n], [4n]]);
    assert.deepEqual(counters(r.aot_dump(db)), [
      ["1", ["Text", "a"], ["Integer", "4"]],
      ["2", ["Text", "b"], ["Integer", "1"]],
    ]);
    const open = r.aot_open(saved.artifact, "");
    assert.equal(r.aot_restore(open, saved.image), "{}");
    const replica = r.aot_open(saved.artifact, "");
    assert.equal(r.aot_apply_delta(replica, saved.full), "{}");
    assert.equal(r.aot_apply_delta(replica, saved.delta), "{}");
    assert.equal(r.aot_execute(replica, "addA", text("n")).includes("error"), false);
    assert.deepEqual(ids(r.aot_execute(replica, "ids", "[]")), [[1n], [5n]]);
    assert.deepEqual(counters(r.aot_dump(replica)), [
      ["1", ["Text", "a"], ["Integer", "5"]],
      ["2", ["Text", "b"], ["Integer", "1"]],
    ]);
  }
  const bytes = (s: string) => new Uint8Array(Buffer.from(s, "base64"));
  for (const engine of [defined, definedJsWasm]) {
    const db = engine.defined_open(bytes(saved.definedSchema), bytes(saved.definedStatements), bytes(saved.definedSnapshot));
    assert.equal(JSON.parse(engine.defined_info(db)).error, undefined);
    assert.equal(engine.defined_execute(db, "addA", text("n")).includes("error"), false);
    assert.deepEqual(ids(engine.defined_execute(db, "ids", "[]")), [[1n], [5n]]);
  }
});

// SQLite tries random rowids once the largest is taken, for the sequence row
// as for any row; SQLike refuses the write and keeps the state before it.
test("a sequence row past the largest rowid is refused like any row", () => {
  for (const r of [js, wasm]) {
    const run = sqlikeSide(r);
    for (const q of [
      "CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT)",
      "INSERT INTO sqlite_sequence(rowid, name, seq) VALUES(9223372036854775807, 'other', 3)",
      "CREATE TABLE o(x)",
      "INSERT INTO o(rowid, x) VALUES(9223372036854775807, 1)",
    ])
      assert.deepEqual(run(q), [], q);
    assert.deepEqual(run("INSERT INTO t DEFAULT VALUES"), { error: "rowid allocation limit" });
    assert.deepEqual(run("INSERT INTO o VALUES(2)"), { error: "rowid allocation limit" });
    assert.deepEqual(run("SELECT count(*) FROM t"), [[0n]]);
    assert.deepEqual(run("SELECT rowid, * FROM sqlite_sequence"), [[9223372036854775807n, "other", 3n]]);
  }
});

// An image whose sqlite_sequence is not the table SQLite creates is refused,
// even when its SQL text and columns agree.
test("images with another sqlite_sequence definition are refused", () => {
  type Saved = {
    sql: string;
    columns: { name: string; declared: string; not_null: boolean }[];
    rows: { values: unknown[] }[];
  };
  for (const r of [js, wasm]) {
    const db = r.database_open();
    const run = sqlikeSide(r, db);
    run("CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)");
    run("INSERT INTO a(v) VALUES(1)");
    const image = r.database_dump(db);
    for (const change of [
      (t: Saved) => {
        t.sql = "CREATE TABLE sqlite_sequence(name TEXT,seq)";
        t.columns[0]!.declared = "TEXT";
      },
      (t: Saved) => {
        t.sql = "CREATE TABLE sqlite_sequence(name NOT NULL,seq)";
        t.columns[0]!.not_null = true;
      },
      (t: Saved) => {
        t.sql = "CREATE TABLE sqlite_sequence(name,seq,x)";
        t.columns.push({ ...t.columns[1]!, name: "x" });
        for (const row of t.rows) row.values.push(["Null"]);
      },
    ]) {
      const bad = JSON.parse(image);
      change(bad.state.tables.find((t: { name: string }) => t.name === "sqlite_sequence"));
      const restored = r.database_open();
      const out = JSON.parse(r.database_restore(restored, JSON.stringify(bad)));
      assert.match(String(out.error?.message ?? out.error), /invalid sqlite_sequence definition/);
      assert.deepEqual(sqlikeSide(r, restored)("SELECT name FROM sqlite_schema"), []);
    }
    const restored = r.database_open();
    assert.equal(r.database_restore(restored, image), "{}");
  }
});

// The table is imported as it is, values SQL wrote included, and stays the
// one allocation reads; the SQLite a catalog exports holds its rows.
test("imported and exported sqlite_sequence rows are the table's", () => {
  const dir = mkdtempSync(join(tmpdir(), "sqlike-sequence-"));
  try {
    const path = join(dir, "a.db");
    const source = new DatabaseSync(path);
    source.exec(
      "CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v); CREATE TABLE b(id INTEGER PRIMARY KEY AUTOINCREMENT, v); INSERT INTO b(v) VALUES(1); INSERT INTO a(v) VALUES(1); UPDATE sqlite_sequence SET seq = '40' WHERE name = 'a'; INSERT INTO sqlite_sequence VALUES(NULL, x'00');",
    );
    source.close();
    const script = [
      "SELECT rowid, *, typeof(seq) FROM sqlite_sequence",
      "INSERT INTO a(v) VALUES(2)",
      "SELECT * FROM a",
      "UPDATE sqlite_sequence SET seq = 100 WHERE name = 'b'",
      "INSERT INTO b(v) VALUES(2)",
      "SELECT * FROM b",
      "SELECT rowid, *, typeof(seq) FROM sqlite_sequence",
    ];
    const bytes = readFileSync(path);
    for (const [i, r] of [js, wasm].entries()) {
      // The same file, written on by native SQLite and imported by SQLike.
      const copy = join(dir, `native-${i}.db`);
      writeFileSync(copy, bytes);
      const nativeDb = new DatabaseSync(copy);
      const expected = nativeSide(nativeDb);
      const db = r.database_open();
      assert.equal(r.database_import_sqlite_base64(db, bytes.toString("base64")), "{}");
      const run = sqlikeSide(r, db);
      for (const q of script) assert.deepEqual(run(q), expected(q), `${i ? "wasm" : "js"}: ${q}`);
      nativeDb.close();
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  const built = buildCatalog(
    {
      schema: ["CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, v)", "CREATE TABLE b(id INTEGER PRIMARY KEY AUTOINCREMENT, v)"],
      queries: [
        { name: "add", sql: "INSERT INTO b(v) VALUES(?)" },
        { name: "set", sql: "UPDATE sqlite_sequence SET seq = '12'" },
        { name: "tag", sql: "INSERT INTO sqlite_sequence VALUES('zz', 1.5)" },
      ],
    },
    { pageSize: 512 },
  );
  const db = runtime.aot_open(built.artifact, "");
  for (const [name, params] of [["add", [1n]], ["set", []], ["tag", []]] as [string, Value[]][]) {
    const r = JSON.parse(runtime.aot_execute(db, name, JSON.stringify(params.map(pack))));
    assert.equal(r.error, undefined);
  }
  const result = runtime.aot_export_sqlite(db);
  assert.equal(JSON.parse(runtime.sqlite_info(result)).error, undefined);
  const out = mkdtempSync(join(tmpdir(), "sqlike-sequence-export-"));
  try {
    const path = join(out, "data.sqlite");
    writeFileSync(path, runtime.sqlite_data(result));
    const native = new DatabaseSync(path, { readOnly: true });
    try {
      assert.deepEqual(native.prepare("PRAGMA integrity_check").all().map(Object.values), [["ok"]]);
      assert.deepEqual(
        native.prepare("SELECT rowid, name, seq, typeof(seq) FROM sqlite_sequence").all().map(Object.values),
        [
          [1, "b", "12", "text"],
          [2, "zz", 1.5, "real"],
        ],
      );
    } finally {
      native.close();
    }
  } finally {
    rmSync(out, { recursive: true, force: true });
  }
});

// Only a catalog with an AUTOINCREMENT table counts rowids in sqlite_sequence,
// so a runtime built for one without leaves the table's code out and rejects
// such a catalog at load; one built for it keeps the table as SQLite does.
test("autoincrement is inferred from the schema, removed without AUTOINCREMENT and validated at load", async () => {
  const parts = (schema: string[]) =>
    analyzeCatalogRequirements({ schema, queries: [{ name: "q", sql: "SELECT 1" }] }).queryParts;
  for (const ddl of ["CREATE TABLE t(id INTEGER PRIMARY KEY, v)", "CREATE TABLE t(v)"])
    assert.ok(!parts([ddl]).includes("autoincrement"), ddl);
  assert.ok(parts(["CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, v)"]).includes("autoincrement"));
  const writes = [
    { name: "seed", sql: "INSERT INTO t(v) VALUES('a'),('b')" },
    { name: "clear", sql: "DELETE FROM t" },
    { name: "add", sql: "INSERT INTO t(v) VALUES('c')" },
    { name: "ids", sql: "SELECT id FROM t" },
  ];
  const plain: CatalogSource = { schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY, v)"], queries: writes };
  const counted: CatalogSource = {
    schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, v)"],
    queries: [...writes, { name: "seq", sql: "SELECT * FROM sqlite_sequence" }],
  };
  const native = new DatabaseSync(":memory:");
  const expected: Record<string, Out> = {};
  for (const q of [...counted.schema]) native.exec(q);
  for (const { name, sql } of counted.queries) expected[name] = nativeSide(native)(sql);
  native.close();
  const dir = await mkdtemp(join(tmpdir(), "sqlike-sequence-"));
  try {
    for (const mode of ["aot", "defined"] as const)
      for (const [name, catalog] of [["plain", plain], ["counted", counted]] as const) {
        const built = await buildSqlikeRuntime(defineSqlike({ mode }), {
          catalog,
          outDir: join(dir, mode, name),
          minify: false,
        });
        const code = await readFile(join(built.directory, "runtime.js"), "utf8");
        const kept = code
          .split("\n")
          .some((line) => line.startsWith("function ") && line.includes("sequence__trigger__walk("));
        assert.equal(kept, name === "counted", `${mode}/${name}: sqlite_sequence`);
        const jsRuntime = await import(pathToFileURL(join(built.directory, "runtime.js")).href);
        const wasmRuntime = (
          await WebAssembly.instantiate(
            await readFile(join(built.directory, "runtime.wasm")),
            {},
            { builtins: ["js-string"], importedStringConstants: "_" },
          )
        ).instance.exports;
        for (const [i, raw] of [jsRuntime, wasmRuntime].entries()) {
          const open = async (source: CatalogSource) =>
            mode === "aot"
              ? openCompiled(raw, buildCatalog(source).artifact)
              : await createDefinedDatabase(i === 0 ? raw : definedWasm(raw)).memory(buildDefinedCatalog(source));
          if (name === "plain") {
            await assert.rejects(open(counted), /catalog capability disabled: query autoincrement/);
            continue;
          }
          const db = await open(counted);
          try {
            for (const { name: query } of counted.queries) {
              const rows = (await db.execute(query)).rows;
              assert.deepEqual(rows, expected[query], `${mode}/${i}/${query}`);
            }
          } finally {
            if ("close" in db && typeof db.close === "function") await db.close();
          }
        }
      }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
