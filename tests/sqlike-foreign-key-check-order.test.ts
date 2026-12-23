// PRAGMA foreign_key_check lists rows in native SQLite's order: the tables of
// the schema hash in iteration order, each table's rows in scan order, and a
// row's foreign keys by fkid. The hash order follows the schema's history
// (creation, drops, reloads), so these tests replay histories on both sides.
import { test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import * as sql from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { aotValue, sha256 } from "../src/aot-values.ts";
import { sixPaths } from "./compatibility/six-paths.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { drizzle } from "../adapters/drizzle.ts";
import { migrate } from "../adapters/drizzle-migrator.ts";
import { openSql } from "../src/sqlike-runtime.ts";
import type { Cell, Value } from "../src/contract.ts";

const nativeRows = (db: DatabaseSync, query: string) => {
  const stmt = db.prepare(query);
  stmt.setReadBigInts(true);
  stmt.setReturnArrays(true);
  return stmt.all() as unknown as Value[][];
};
type Engine = ReturnType<typeof sql.database_open>;
const sqlikeExec = (db: Engine, query: string) => {
  const out = JSON.parse(sql.database_exec(db, query, "[]", false));
  if (out.error) throw Error(String(out.error.message ?? out.error));
  return (out.rows as Record<string, Cell>[]).map((row) => Object.values(row).map(aotValue));
};
const outcome = (run: () => unknown) => {
  try {
    run();
    return "ok";
  } catch {
    return "error";
  }
};

type Rows = Value[][] | string;
const read = (run: () => Value[][]): Rows => {
  try {
    return run();
  } catch (error) {
    return (error as Error).message;
  }
};

/**
 * Run the steps on native SQLite and on SQLike, neither enforcing foreign
 * keys, then the queries. With `reopen`, both reopen the file (SQLike imports
 * it) and run `after` first.
 */
function replay(steps: string[], queries: string[], reopen?: { after: string[] }) {
  const dir = mkdtempSync(join(tmpdir(), "sqlike-fkcheck-"));
  const file = join(dir, "db.sqlite");
  let native = new DatabaseSync(file, { enableForeignKeyConstraints: false });
  let engine = sql.database_open();
  sqlikeExec(engine, "PRAGMA foreign_keys=OFF");
  const run = (list: string[]) => {
    for (const step of list)
      assert.equal(
        outcome(() => sqlikeExec(engine, step)),
        outcome(() => native.exec(step)),
        step,
      );
  };
  try {
    run(steps);
    if (reopen) {
      native.close();
      native = new DatabaseSync(file, { enableForeignKeyConstraints: false });
      engine = sql.database_open();
      const imported = JSON.parse(sql.database_import_sqlite(engine, readFileSync(file)));
      assert.equal(imported.error, undefined);
      sqlikeExec(engine, "PRAGMA foreign_keys=OFF");
      run(reopen.after);
    }
    return queries.map((query) => ({
      native: read(() => nativeRows(native, query)),
      sqlike: read(() => sqlikeExec(engine, query)),
    }));
  } finally {
    native.close();
    rmSync(dir, { recursive: true, force: true });
  }
}
const check = (steps: string[], reopen?: { after: string[] }) => {
  const [result] = replay(steps, ["PRAGMA foreign_key_check"], reopen);
  assert.deepEqual(result!.sqlike, result!.native);
  return result!.native as Value[][];
};
const tableOrder = (rows: Value[][]) => [...new Set(rows.map((row) => row[0]))];

const parent = ["CREATE TABLE p(id INTEGER PRIMARY KEY, u UNIQUE)", "INSERT INTO p VALUES(1, 1)"];

test("a row's violations come together, by fkid, with the parent named as REFERENCES wrote it", () => {
  const queries = ["PRAGMA foreign_key_check", "PRAGMA foreign_key_check(c)", "PRAGMA foreign_key_check(C)"];
  const results = replay([
    ...parent,
    "CREATE TABLE c(a REFERENCES p, b REFERENCES P(id), c REFERENCES p(u), d REFERENCES nosuch(id))",
    "INSERT INTO c(rowid, a, b, c, d) VALUES(9, 5, 5, 5, NULL), (3, 6, NULL, 6, 1), (5, 1, 7, 7, NULL)",
  ], queries);
  for (const [i, { native, sqlike }] of results.entries()) {
    assert.deepEqual(sqlike, native, queries[i]);
    assert.deepEqual(native, [
      ["c", 3n, "nosuch", 0n], ["c", 3n, "p", 1n], ["c", 3n, "p", 3n],
      ["c", 5n, "p", 1n], ["c", 5n, "P", 2n],
      ["c", 9n, "p", 1n], ["c", 9n, "P", 2n], ["c", 9n, "p", 3n],
    ]);
  }
});

test("a view or the schema table reads no rows and a missing table fails", () => {
  const results = replay(
    [...parent, "CREATE TABLE c(a REFERENCES p)", "INSERT INTO c VALUES(5)", "CREATE VIEW vw AS SELECT 1"],
    ["PRAGMA foreign_key_check(vw)", "PRAGMA foreign_key_check(sqlite_master)", "PRAGMA foreign_key_check(sqlite_schema)", "PRAGMA foreign_key_check(nosuch)"],
  );
  assert.deepEqual(results.slice(0, 3), Array(3).fill({ native: [], sqlike: [] }));
  assert.match(String(results[3]!.native), /no such table: nosuch/);
  assert.match(String(results[3]!.sqlike), /no such table: nosuch/);
});

test("a view as the parent has no key, and a missing parent fails every complete key", () => {
  const results = replay(
    [...parent, "CREATE VIEW pv AS SELECT 1 AS id", "CREATE TABLE c(a REFERENCES pv)", "INSERT INTO c VALUES(1)",
      "CREATE TABLE m(a, b, FOREIGN KEY(a, b) REFERENCES gone(x, y))", "INSERT INTO m VALUES(1, 2), (1, NULL), (NULL, NULL)"],
    ["PRAGMA foreign_key_check", "PRAGMA foreign_key_check(c)", "PRAGMA foreign_key_check(m)"],
  );
  for (const { native, sqlike } of results.slice(0, 2)) {
    assert.match(String(native), /foreign key mismatch/);
    assert.match(String(sqlike), /foreign key mismatch/);
  }
  assert.deepEqual(results[2], { native: [["m", 1n, "gone", 0n]], sqlike: [["m", 1n, "gone", 0n]] });
});

test("WITHOUT ROWID rows come in PRIMARY KEY order with its collations and DESC", () => {
  const results = replay([
    ...parent,
    "CREATE TABLE w(k TEXT PRIMARY KEY COLLATE NOCASE, x REFERENCES p, y REFERENCES p) WITHOUT ROWID",
    "INSERT INTO w VALUES('b', 1, 2), ('C', 2, 2), ('a', 3, 1)",
    "CREATE TABLE d(k INTEGER PRIMARY KEY DESC, x REFERENCES p, y REFERENCES p) WITHOUT ROWID",
    "INSERT INTO d VALUES(1, 5, 1), (3, 1, 6), (2, 7, 7)",
    "CREATE TABLE e(a TEXT COLLATE NOCASE, b INTEGER, x REFERENCES p, y REFERENCES p, PRIMARY KEY(b, a)) WITHOUT ROWID",
    "INSERT INTO e VALUES('B', 1, 5, 1), ('a', 1, 1, 6), ('c', 0, 7, 7)",
  ], ["w", "d", "e"].map((table) => `PRAGMA foreign_key_check(${table})`));
  for (const { native, sqlike } of results) assert.deepEqual(sqlike, native);
  // NOCASE puts 'a' (x fails) before 'b' (y fails) before 'C' (both fail).
  assert.deepEqual((results[0]!.native as Value[][]).map((row) => row[3]), [1n, 0n, 0n, 1n]);
  // DESC puts 3 (y fails) before 2 (both fail) before 1 (x fails).
  assert.deepEqual((results[1]!.native as Value[][]).map((row) => row[3]), [0n, 0n, 1n, 1n]);
});

for (const count of [3, 4, 5, 14, 15, 29, 30, 31, 63, 64, 127, 128, 200]) {
  test(`${count} child tables keep the hash order, created in the session and imported`, () => {
    const steps = [...parent];
    const rows: string[] = [];
    for (let i = 0; i < count; i++) {
      steps.push(`CREATE TABLE "t${i}"(a REFERENCES p)`);
      if (i % 7 === 3) steps.push(`CREATE VIEW "v${i}" AS SELECT 1`);
      if (i === 2) steps.push("CREATE TABLE seq(id INTEGER PRIMARY KEY AUTOINCREMENT, a REFERENCES p)");
      rows.push(`INSERT INTO "t${i}" VALUES(9)`);
    }
    const session = check([...steps, ...rows]);
    check(steps, { after: rows });
    if (count >= 5) assert.notDeepEqual(tableOrder(session), rows.map((_, i) => `t${i}`).reverse());
  });
}

test("names hash by their UTF-8 bytes with ASCII case folded", () => {
  const steps = [...parent];
  const rows: string[] = [];
  ["Alpha", "beta", "ÄÖ", "日本", "x y", "MixedCase", "z", "Ω"].forEach((name, i) => {
    steps.push(`CREATE TABLE "${name}"(a REFERENCES p)`, `CREATE VIEW "v${i}" AS SELECT 1`);
    rows.push(`INSERT INTO "${name}" VALUES(${i + 5})`);
  });
  check([...steps, ...rows]);
  check(steps, {
    after: [...rows, "CREATE TABLE late(a REFERENCES p)", "INSERT INTO late VALUES(8)", "DROP VIEW v2", "ALTER TABLE beta ADD COLUMN q"],
  });
});

test("a dropped parent leaves rows with NULL keys valid, and the database restores", () => {
  // SQLite drops a parent whose children have only NULL keys, then fails just
  // the statements that write the child's key (`no such table`); the file
  // opens. The other cases are in sqlike-foreign-key-writes.test.ts.
  const dir = mkdtempSync(join(tmpdir(), "sqlike-fkcheck-"));
  const file = join(dir, "db.sqlite");
  const native = new DatabaseSync(file, { enableForeignKeyConstraints: true });
  const engine = sql.database_open();
  try {
    const steps = [
      "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p, z)", "CREATE TABLE o(y)",
      "INSERT INTO c VALUES(NULL, 0)", "DROP TABLE p", "INSERT INTO o VALUES(1)", "DELETE FROM o",
      "INSERT INTO o VALUES(2)", "UPDATE c SET z = 1", "INSERT INTO c(x) VALUES(NULL)", "DELETE FROM c",
      "INSERT INTO c(x) VALUES(5)",
    ];
    const outcomes = steps.map((step) => ({
      step,
      native: outcome(() => native.exec(step)),
      sqlike: outcome(() => sqlikeExec(engine, step)),
    }));
    assert.deepEqual(outcomes.map((o) => o.sqlike), outcomes.map((o) => o.native));
    assert.deepEqual(outcomes.slice(-3).map((o) => o.native), ["error", "error", "error"]);
    for (const query of ["SELECT * FROM o", "SELECT * FROM c", "PRAGMA foreign_key_check"])
      assert.deepEqual(sqlikeExec(engine, query), nativeRows(native, query), query);
    const restored = sql.database_open();
    assert.equal(JSON.parse(sql.database_restore(restored, sql.database_dump(engine))).error, undefined);
    assert.deepEqual(sqlikeExec(restored, "SELECT * FROM c"), [[null, 1n]]);
    native.close();
    const imported = sql.database_open();
    assert.equal(JSON.parse(sql.database_import_sqlite(imported, readFileSync(file))).error, undefined);
    assert.deepEqual(sqlikeExec(imported, "SELECT * FROM o"), [[2n]]);
  } finally {
    if (native.isOpen) native.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("SQLike's publication gates refuse to commit a foreign key to a missing table", async () => {
  // SQLite and the engine admit the dropped parent above. A runtime from before
  // could not reopen that database, so the gates keep refusing to publish it.
  const setup = [
    "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p, z)", "CREATE TABLE o(y)",
    "INSERT INTO c VALUES(NULL, 0)",
  ];
  const images: string[] = [];
  const connections = [
    ["MoonDatabase", new MoonDatabase(undefined, (image) => { images.push(image); })],
    ["openSql", openSql(sql)],
  ] as const;
  for (const [name, db] of connections) {
    const write = (statement: string) => db.transaction(() => db.run(statement));
    for (const statement of setup) write(statement);
    const published = images.length;
    assert.throws(() => write("DROP TABLE p"), /^Error: FOREIGN KEY constraint failed: "c" references missing table "p"$/, name);
    assert.deepEqual(db.values("SELECT count(*) FROM p"), [[0n]], name);
    assert.equal(images.length, published, name);
    assert.throws(() => write("CREATE TABLE e(x REFERENCES nosuch)"), /"e" references missing table "nosuch"/, name);
    // A child may name a parent that the same transaction creates later.
    db.transaction(() => {
      db.run('CREATE TABLE d(x REFERENCES "Q")');
      db.run("CREATE TABLE q(id INTEGER PRIMARY KEY)");
    });
    // With foreign keys off nothing is checked, and enabling them is refused.
    write("PRAGMA foreign_keys=OFF");
    write("DROP TABLE p");
    assert.throws(() => write("PRAGMA foreign_keys=ON"), /"c" references missing table "p"/, name);
    assert.deepEqual(db.values("PRAGMA foreign_keys"), [[0n]], name);
  }
  // An opened database keeps its schema: writes that leave it unchanged commit.
  const engine = sql.database_open();
  for (const statement of [...setup, "DROP TABLE p"]) sqlikeExec(engine, statement);
  const reopened = new MoonDatabase(sql.database_dump(engine), () => {});
  reopened.run("INSERT INTO o VALUES(1)");
  assert.throws(() => reopened.run("CREATE TABLE z(a)"), /"c" references missing table "p"/);
  assert.deepEqual(reopened.values("SELECT name FROM sqlite_schema ORDER BY name"), [["c"], ["o"]]);
  // A Drizzle migration that drops the parent is rolled back with its history.
  const client = new MoonDatabase(undefined, () => {});
  const migration = async (statements: string[], folderMillis: number) => ({
    sql: statements, bps: true, folderMillis, hash: await sha256(statements.join("--> statement-breakpoint")),
  });
  const migrations = [await migration(setup.slice(0, 3), 1), await migration(["DROP TABLE p"], 2)];
  await migrate(drizzle(client), migrations.slice(0, 1));
  client.run("INSERT INTO c VALUES(NULL, 0)");
  await assert.rejects(migrate(drizzle(client), migrations), /"c" references missing table "p"/);
  assert.deepEqual(client.values("SELECT hash FROM __drizzle_migrations"), [[migrations[0]!.hash]]);
  assert.deepEqual(client.values("SELECT count(*) FROM p"), [[0n]]);
});

// Histories over 40 schema objects, so the hash has grown past both resizes.
// The drops leave the session's hash apart from a reloaded one.
const base = [...parent];
const dropped = new Set<number>();
for (let i = 0; i < 40; i++) {
  base.push(`CREATE TABLE t${i}(id INTEGER PRIMARY KEY, x REFERENCES p)`);
  if (i % 9 === 4) base.push(`CREATE VIEW v${i} AS SELECT 1`);
  if (i > 2 && i % 7 === 0) {
    base.push(`DROP TABLE t${i - 3}`);
    dropped.add(i - 3);
  }
}
const baseRows = Array.from({ length: 40 }, (_, i) => i)
  .filter((i) => !dropped.has(i))
  .map((i) => `INSERT INTO t${i} VALUES(1, 9)`);
/** The rows native SQLite lists after the steps, and after a reload too. */
function nativeReload(steps: string[]) {
  const db = new DatabaseSync(":memory:", { enableForeignKeyConstraints: false });
  try {
    for (const step of steps)
      try {
        db.exec(step);
      } catch {}
    const before = nativeRows(db, "PRAGMA foreign_key_check");
    db.exec("ALTER TABLE p ADD COLUMN reloaded");
    return { before, after: nativeRows(db, "PRAGMA foreign_key_check") };
  } finally {
    db.close();
  }
}
test("the base history's hash differs from a reloaded one", () => {
  const { before, after } = nativeReload([...base, ...baseRows]);
  assert.notDeepEqual(tableOrder(before), tableOrder(after));
});
// Each history ends with SQLite's schema either reloaded or as the session
// built it.
const histories: [string, string[], "reloaded" | "kept"][] = [
  ["ALTER TABLE ADD COLUMN reloads", ["ALTER TABLE t3 ADD COLUMN y"], "reloaded"],
  ["ALTER TABLE RENAME COLUMN reloads", ["ALTER TABLE t3 RENAME COLUMN x TO y"], "reloaded"],
  ["ALTER TABLE RENAME reloads", ["ALTER TABLE t3 RENAME TO renamed"], "reloaded"],
  ["ALTER TABLE DROP COLUMN reloads", ["ALTER TABLE t3 ADD COLUMN y", "ALTER TABLE t3 DROP COLUMN y"], "reloaded"],
  ["a RENAME to a taken name fails before it", ["ALTER TABLE t3 RENAME TO p"], "kept"],
  // An ALTER TABLE that fails once SQLite has rewritten sqlite_master leaves
  // the schema reloaded; one that fails its checks before does not.
  ["ADD COLUMN without a STRICT type fails after the reload", ["CREATE TABLE st(a INTEGER) STRICT", "ALTER TABLE st ADD COLUMN b"], "reloaded"],
  ["ADD COLUMN of a mismatched STRICT DEFAULT fails after the reload", ["CREATE TABLE st(a INTEGER) STRICT", "INSERT INTO st VALUES(1)", "ALTER TABLE st ADD COLUMN b INTEGER DEFAULT 'x'"], "reloaded"],
  ["ADD COLUMN of a duplicate name fails before it", ["ALTER TABLE t3 ADD COLUMN x"], "kept"],
  ["ADD COLUMN NOT NULL without a default fails before it", ["ALTER TABLE t3 ADD COLUMN b NOT NULL"], "kept"],
  ["RENAME COLUMN to a taken name fails after the reload", ["ALTER TABLE t3 RENAME COLUMN x TO id"], "reloaded"],
  ["RENAME COLUMN of a missing column fails before it", ["ALTER TABLE t3 RENAME COLUMN nosuch TO b"], "kept"],
  ["DROP COLUMN of an indexed column fails after the reload", ["CREATE TABLE k(a, b)", "CREATE INDEX kb ON k(b)", "ALTER TABLE k DROP COLUMN b"], "reloaded"],
  ["DROP COLUMN of a column a view reads fails after the reload", ["CREATE TABLE k(a, b)", "CREATE VIEW kv AS SELECT b FROM k", "ALTER TABLE k DROP COLUMN b"], "reloaded"],
  ["DROP COLUMN of a PRIMARY KEY fails before it", ["ALTER TABLE t3 DROP COLUMN id"], "kept"],
  ["ROLLBACK after DDL reloads", ["BEGIN", "CREATE TABLE zz(a)", "ROLLBACK"], "reloaded"],
  ["ROLLBACK after DML keeps the hash", ["BEGIN", "INSERT INTO p VALUES(99, 99)", "ROLLBACK"], "kept"],
  // DDL that changes nothing does not mark the transaction's schema changed.
  ["ROLLBACK after DDL that changes nothing keeps the hash", ["CREATE INDEX zi ON p(id)", "CREATE TRIGGER zt AFTER INSERT ON p BEGIN SELECT 1; END", "BEGIN", "CREATE TABLE IF NOT EXISTS p(x)", "DROP TABLE IF EXISTS nosuch", "CREATE VIEW IF NOT EXISTS v4 AS SELECT 2", "DROP VIEW IF EXISTS nov", "CREATE INDEX IF NOT EXISTS zi ON p(id)", "DROP INDEX IF EXISTS noix", "CREATE TRIGGER IF NOT EXISTS zt AFTER INSERT ON p BEGIN SELECT 2; END", "DROP TRIGGER IF EXISTS notr", "ROLLBACK"], "kept"],
  ["ROLLBACK TO after DDL that changes nothing keeps the hash", ["CREATE INDEX zi ON p(id)", "CREATE TRIGGER zt AFTER INSERT ON p BEGIN SELECT 1; END", "BEGIN", "SAVEPOINT s", "CREATE TABLE IF NOT EXISTS p(x)", "DROP TABLE IF EXISTS nosuch", "CREATE VIEW IF NOT EXISTS v4 AS SELECT 2", "DROP VIEW IF EXISTS nov", "CREATE INDEX IF NOT EXISTS zi ON p(id)", "DROP INDEX IF EXISTS noix", "CREATE TRIGGER IF NOT EXISTS zt AFTER INSERT ON p BEGIN SELECT 2; END", "DROP TRIGGER IF EXISTS notr", "ROLLBACK TO s", "COMMIT"], "kept"],
  ["ROLLBACK TO after DDL reloads", ["BEGIN", "SAVEPOINT s", "CREATE INDEX zi ON p(id)", "ROLLBACK TO s", "COMMIT"], "reloaded"],
  ["a trigger created in the transaction reloads at ROLLBACK", ["BEGIN", "CREATE TRIGGER zt AFTER INSERT ON p BEGIN SELECT 1; END", "ROLLBACK"], "reloaded"],
  ["DDL before the savepoint still reloads at ROLLBACK TO", ["BEGIN", "CREATE INDEX zi ON p(id)", "DROP INDEX zi", "SAVEPOINT s", "ROLLBACK TO s", "COMMIT"], "reloaded"],
  ["ROLLBACK TO without DDL keeps the hash", ["BEGIN", "SAVEPOINT s", "INSERT INTO p VALUES(98, 98)", "ROLLBACK TO s", "COMMIT"], "kept"],
  ["COMMIT of DDL keeps the hash", ["BEGIN", "CREATE INDEX zi ON p(id)", "COMMIT"], "kept"],
  ["a commit ends the schema change", ["BEGIN", "CREATE INDEX zi ON p(id)", "COMMIT", "BEGIN", "SAVEPOINT s", "ROLLBACK TO s", "COMMIT"], "kept"],
  ["RELEASE of the outer savepoint commits", ["SAVEPOINT a", "CREATE INDEX zi ON p(id)", "RELEASE a", "BEGIN", "ROLLBACK"], "kept"],
  ["ROLLBACK after a failed STRICT ADD COLUMN and DDL reloads", [
    "CREATE TABLE st(a INTEGER) STRICT", "INSERT INTO st VALUES(1)", "DROP TABLE t5", "CREATE TABLE late(a REFERENCES p)",
    "INSERT INTO late VALUES(7)", "BEGIN", "ALTER TABLE st ADD COLUMN b INTEGER DEFAULT 'x'", "CREATE TABLE more(a REFERENCES p)", "ROLLBACK",
  ], "reloaded"],
  ["ROLLBACK TO after a failed ALTER and DDL reloads", ["CREATE TABLE k(a, b)", "CREATE INDEX kb ON k(b)", "DROP TABLE t7", "BEGIN", "SAVEPOINT s", "ALTER TABLE k DROP COLUMN b", "CREATE TABLE late(a REFERENCES p)", "INSERT INTO late VALUES(7)", "ROLLBACK TO s", "COMMIT"], "reloaded"],
  ["a failed CREATE UNIQUE INDEX keeps the hash", ["CREATE TABLE du(a)", "INSERT INTO du VALUES(1), (1)", "CREATE UNIQUE INDEX dui ON du(a)"], "kept"],
  ["AUTOINCREMENT puts sqlite_sequence in the hash before its table", ["CREATE TABLE s1(id INTEGER PRIMARY KEY AUTOINCREMENT, x REFERENCES p)", "INSERT INTO s1 VALUES(1, 9)", "CREATE TABLE s2(id INTEGER PRIMARY KEY AUTOINCREMENT, x REFERENCES p)", "INSERT INTO s2 VALUES(1, 9)", "DROP TABLE s1"], "kept"],
  ["drops leave their bucket to the next element", ["DROP TABLE t0", "DROP VIEW v4", "DROP TABLE t39", "CREATE TABLE t0(id INTEGER PRIMARY KEY, x REFERENCES p)", "INSERT INTO t0 VALUES(1, 9)"], "kept"],
];
for (const [label, history, schema] of histories)
  test(`${label}, as native SQLite does`, () => {
    const steps = [...base, ...baseRows, ...history];
    const rows = check(steps);
    const { before, after } = nativeReload(steps);
    assert.deepEqual(rows, before);
    if (schema === "reloaded") assert.deepEqual(before, after);
    else assert.notDeepEqual(before, after);
  });

test("a restored image loads tables as stored, then views", () => {
  // Native SQLite loads the records in creation order; with the views last it
  // is the order SQLike restores, keeping tables apart from views.
  const steps = [...parent];
  for (let i = 0; i < 40; i++) {
    steps.push(`CREATE TABLE t${i}(id INTEGER PRIMARY KEY, x REFERENCES p)`, `INSERT INTO t${i} VALUES(1, 9)`);
    if (i >= 3 && i % 5 === 0) steps.push(`DROP TABLE t${i - 3}`);
  }
  steps.push("CREATE VIEW late AS SELECT 1");
  const engine = sql.database_open();
  sqlikeExec(engine, "PRAGMA foreign_keys=OFF");
  steps.forEach((step) => sqlikeExec(engine, step));
  const restored = sql.database_open();
  const out = JSON.parse(sql.database_restore(restored, sql.database_dump(engine)));
  assert.equal(out.error, undefined);
  const { after } = nativeReload(steps);
  assert.deepEqual(sqlikeExec(restored, "PRAGMA foreign_key_check"), after);
  assert.notDeepEqual(sqlikeExec(engine, "PRAGMA foreign_key_check"), after);
});

test("random schema histories list the same rows in the same order", () => {
  // mulberry32
  let seed = 11;
  const rand = (n: number) => {
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) % n;
  };
  for (let trial = 0; trial < 200; trial++) {
    const steps = ["CREATE TABLE p(id INTEGER PRIMARY KEY)", "INSERT INTO p VALUES(1)", "CREATE TABLE P2(id INTEGER PRIMARY KEY)"];
    const live: string[] = [];
    const views: string[] = [];
    let k = 0;
    let open = false;
    const length = 5 + rand(60);
    for (let i = 0; i < length; i++) {
      const r = rand(20);
      if (r < 2 && live.length > 2) steps.push(`DROP TABLE ${live.splice(rand(live.length), 1)[0]}`);
      else if (r < 3 && views.length) steps.push(`DROP VIEW ${views.splice(rand(views.length), 1)[0]}`);
      else if (r < 5) {
        views.push(`v${k}`);
        steps.push(`CREATE VIEW v${k++} AS SELECT 1`);
      } else if (r < 6 && live.length) {
        const t = live[rand(live.length)]!;
        const op = rand(4);
        if (op === 0) steps.push(`ALTER TABLE ${t} ADD COLUMN extra${k++}`);
        else if (op === 1) steps.push(`ALTER TABLE ${t} RENAME COLUMN x TO xx`, `ALTER TABLE ${t} RENAME COLUMN xx TO x`);
        else if (op === 2) {
          live[live.indexOf(t)] = `r${k}`;
          steps.push(`ALTER TABLE ${t} RENAME TO r${k++}`);
        } else steps.push(`ALTER TABLE ${t} ADD COLUMN dropme${k}`, `ALTER TABLE ${t} DROP COLUMN dropme${k++}`);
      } else if (r < 7) {
        if (!open) steps.push("BEGIN");
        else {
          const end = rand(4);
          steps.push(["COMMIT", "ROLLBACK", "SAVEPOINT s", "ROLLBACK TO s"][end]!);
          if (end <= 1) open = false;
          else continue;
        }
        open = !open;
      } else if (r < 8) {
        steps.push(`CREATE TABLE st${k}(a INTEGER) STRICT`, `INSERT INTO st${k} VALUES(1)`, `ALTER TABLE st${k} ADD COLUMN b INTEGER DEFAULT 'x'`);
        live.push(`st${k++}`);
      } else {
        const name = `${rand(3) === 0 ? "T" : "t"}${k++}`;
        const columns = Array.from({ length: 1 + rand(3) }, (_, j) => `${j ? `y${j}` : "x"} REFERENCES ${rand(2) ? "P" : "p2"}`);
        if (rand(5) === 0) columns.push("z REFERENCES nosuch(id)");
        steps.push(`CREATE TABLE ${name}(id INTEGER PRIMARY KEY${rand(6) === 0 ? " AUTOINCREMENT" : ""}, ${columns.join(", ")})`);
        const values = () => columns.map(() => ["1", "5", "NULL"][rand(3)]).join(", ");
        steps.push(`INSERT INTO ${name} VALUES(${3 + rand(5)}, ${values()})`, `INSERT INTO ${name} VALUES(${1 + rand(2)}, ${values()})`);
        live.push(name);
      }
    }
    const [result] = replay(steps, ["PRAGMA foreign_key_check"]);
    assert.deepEqual(result!.sqlike, result!.native, steps.join(";\n"));
  }
});

test("the six paths list foreign_key_check rows as native SQLite loads the schema", async () => {
  // Views come last: a restored image keeps tables apart from views, so this
  // schema loads the same either way.
  const deferred = "DEFERRABLE INITIALLY DEFERRED";
  const schema = ["CREATE TABLE p(id INTEGER PRIMARY KEY)"];
  const seed = ["BEGIN"];
  for (let i = 0; i < 40; i++) {
    const auto = i === 3 ? " AUTOINCREMENT" : "";
    schema.push(`CREATE TABLE c${i}(id INTEGER PRIMARY KEY${auto}, a INTEGER REFERENCES p ${deferred}, b INTEGER REFERENCES p ${deferred})`);
    seed.push(`INSERT INTO c${i} VALUES(2, 7, NULL), (1, ${i % 2 ? 1 : 8}, 9)`);
  }
  schema.push("CREATE VIEW va AS SELECT 1", "CREATE VIEW vb AS SELECT 2");
  seed.push("INSERT INTO p VALUES(1)");
  const steps = [
    ...seed.map((sql, i) => ({ name: `s${i}`, sql, write: true })),
    { name: "check", sql: "PRAGMA foreign_key_check" },
    { name: "rollback", sql: "ROLLBACK", write: true },
  ];
  const dir = mkdtempSync(join(tmpdir(), "sqlike-fkcheck-"));
  const file = join(dir, "db.sqlite");
  const created = new DatabaseSync(file);
  const paths = await sixPaths(schema, steps);
  try {
    schema.forEach((s) => created.exec(s));
    created.close();
    // In the session the hash keeps its insertion history; a reopened
    // database loads the records in rowid order.
    const session = new DatabaseSync(":memory:");
    schema.forEach((s) => session.exec(s));
    const reopened = new DatabaseSync(file);
    const expected: Value[][][] = [];
    for (const db of [session, reopened]) {
      seed.forEach((s) => db.exec(s));
      expected.push(nativeRows(db, "PRAGMA foreign_key_check"));
      db.exec("ROLLBACK");
      db.close();
    }
    const names = schema.filter((s) => s.startsWith("CREATE TABLE c")).map((s) => s.slice(13, s.indexOf("(")));
    assert.notDeepEqual(tableOrder(expected[0]!), names);
    assert.notDeepEqual(tableOrder(expected[0]!), [...names].reverse());
    for (const [i, path] of paths.entries()) {
      for (const [s] of seed.entries()) await path.execute(`s${s}`);
      // Paths 0 and 1 run the schema in the session; the others load images.
      assert.deepEqual(await path.execute("check"), expected[i < 2 ? 0 : 1], `path ${i}`);
      await path.execute("rollback");
    }
  } finally {
    await Promise.all(paths.map((p) => p.close()));
    rmSync(dir, { recursive: true, force: true });
  }
});
