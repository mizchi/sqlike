// ALTER TABLE against native SQLite: the messages and their order, the SQL
// text that RENAME and DROP COLUMN leave in the schema, and the state after a
// failure. Each case runs on native SQLite and on the SQLike JS and Wasm
// builds; the observations must be identical.
import { test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { readFileSync } from "node:fs";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { aotValue } from "../src/aot-values.ts";
import type { Cell, Value } from "../src/contract.ts";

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

const nativeSide = (fk: boolean): Run => {
  const db = new DatabaseSync(":memory:", { enableForeignKeyConstraints: fk });
  return (query) => {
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
};
const sqlikeSide = (runtime: Runtime, fk: boolean): Run => {
  const db = runtime.database_open();
  const run: Run = (query) => {
    const out = JSON.parse(runtime.database_exec(db, query, "[]", false));
    if (out.error) return { error: String(out.error.message ?? out.error) };
    return ((out.rows ?? []) as Record<string, Cell>[]).map((row) => Object.values(row).map(aotValue));
  };
  run(`PRAGMA foreign_keys=${fk ? "ON" : "OFF"}`);
  return run;
};

/** The schema text, every table's columns and rows, and every view's rows. */
const observe = (run: Run) => {
  const result: Record<string, Out> = {};
  // SQLike has no sqlite_sequence table; that difference is not ALTER's.
  const schema = run(
    "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE name NOT LIKE 'sqlite_autoindex%' AND name <> 'sqlite_sequence' ORDER BY type, name",
  );
  result.schema = schema;
  for (const [type, name] of Array.isArray(schema) ? schema : []) {
    if (type !== "table" && type !== "view") continue;
    const quoted = `"${String(name).replaceAll('"', '""')}"`;
    if (type === "table") result[`info ${name}`] = run(`PRAGMA table_info(${quoted})`);
    result[`rows ${name}`] = run(`SELECT * FROM ${quoted}`);
  }
  return result;
};

type Case = { setup: string[]; alter: string[]; after?: string[]; fk?: boolean };
/**
 * Run the setup, each ALTER, then the queries after it, and observe the
 * database, on native SQLite and on both SQLike builds. Returns native's
 * ALTER outcomes.
 */
function compare({ setup, alter, after = [], fk = false }: Case) {
  const sides = { native: nativeSide(fk), js: sqlikeSide(js, fk), wasm: sqlikeSide(wasm, fk) };
  const seen = Object.fromEntries(
    Object.entries(sides).map(([side, run]) => {
      for (const query of setup) {
        const out = run(query);
        assert.ok(Array.isArray(out), `${side} setup ${query}: ${JSON.stringify(out)}`);
      }
      const alters = alter.map((query) => run(query));
      return [side, { alters, after: after.map((query) => run(query)), state: observe(run) }];
    }),
  );
  for (const side of ["js", "wasm"]) {
    for (const [i, query] of alter.entries())
      assert.deepEqual(seen[side]!.alters[i], seen.native!.alters[i], `${side}: ${query}`);
    for (const [i, query] of after.entries())
      assert.deepEqual(seen[side]!.after[i], seen.native!.after[i], `${side}: after ${query}`);
    assert.deepEqual(seen[side]!.state, seen.native!.state, `${side}: state`);
  }
  return seen.native!.alters.map((out) => (Array.isArray(out) ? "ok" : out.error));
}

test("RENAME checks the table, a clash, the reserved prefix and a view in native's order", () => {
  const setup = [
    "CREATE TABLE t(a, b)",
    "CREATE TABLE u(x)",
    "CREATE INDEX ix ON u(x)",
    "CREATE VIEW v AS SELECT a FROM t",
    "CREATE TRIGGER tr AFTER INSERT ON t BEGIN SELECT 1; END",
    "INSERT INTO t VALUES(1, 2)",
  ];
  assert.deepEqual(
    compare({
      setup,
      alter: [
        "ALTER TABLE nosuch RENAME TO x",
        "ALTER TABLE main.nosuch RENAME TO x",
        "ALTER TABLE sqlite_master RENAME TO x",
        "ALTER TABLE sqlite_schema ADD COLUMN c",
        "ALTER TABLE t RENAME TO u",
        "ALTER TABLE t RENAME TO IX",
        "ALTER TABLE t RENAME TO sqlite_x",
        "ALTER TABLE t RENAME TO sqlite_master",
        "ALTER TABLE v RENAME TO u",
        "ALTER TABLE v RENAME TO w",
        "ALTER TABLE v ADD COLUMN c",
        "ALTER TABLE v RENAME COLUMN a TO c",
        "ALTER TABLE v DROP COLUMN a",
        "ALTER TABLE t RENAME COLUMN a TO a",
        "ALTER TABLE t RENAME COLUMN a TO B",
        "ALTER TABLE t RENAME COLUMN nosuch TO c",
        "ALTER TABLE t RENAME TO tr",
      ],
    }),
    [
      "no such table: nosuch",
      "no such table: main.nosuch",
      "table sqlite_master may not be altered",
      "table sqlite_master may not be altered",
      "there is already another table or index with this name: u",
      "there is already another table or index with this name: IX",
      "object name reserved for internal use: sqlite_x",
      "there is already another table or index with this name: sqlite_master",
      "there is already another table or index with this name: u",
      "view v may not be altered",
      "Cannot add a column to a view",
      'cannot rename columns of view "v"',
      'cannot drop column from view "v"',
      "ok",
      "error in table t after rename: duplicate column name: b",
      'no such column: "nosuch"',
      "ok",
    ],
  );
});

test("RENAME rewrites views, triggers, indexes, CHECKs and foreign keys as native writes them", () => {
  const setup = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT CHECK(length(a) < 9), \"b c\", d DEFAULT 3)",
    "CREATE TABLE o(k INTEGER PRIMARY KEY, tid REFERENCES t(id), note)",
    "CREATE INDEX ta ON t(a) WHERE a IS NOT NULL",
    "CREATE INDEX te ON t(lower(a), \"b c\")",
    "CREATE VIEW v1 AS SELECT a, t.\"b c\", rowid FROM t WHERE t.a > '' ORDER BY a",
    "CREATE VIEW v2 AS SELECT x.a AS a, (SELECT count(*) FROM o WHERE o.tid = x.id) AS n FROM t AS x",
    "CREATE VIEW v3 AS WITH c(a) AS (SELECT a FROM t) SELECT a FROM c UNION SELECT note FROM o ORDER BY a",
    "CREATE VIEW v4 AS SELECT * FROM t JOIN o ON o.tid = t.id",
    "CREATE VIEW v5 AS SELECT a, sum(d) OVER (PARTITION BY a) AS s FROM t GROUP BY a, d HAVING d > 0",
    "CREATE TABLE log(m)",
    "CREATE TRIGGER ti AFTER INSERT ON t BEGIN INSERT INTO log VALUES(new.a || new.rowid); UPDATE o SET note = new.a WHERE o.tid = new.id; END",
    "CREATE TRIGGER tu AFTER UPDATE OF a ON t WHEN old.a <> new.a BEGIN DELETE FROM o WHERE tid = old.id; END",
    "INSERT INTO t VALUES(1, 'one', 'x', 4), (2, 'two', 'y', 5)",
    "INSERT INTO o VALUES(10, 1, 'n1'), (11, 2, 'n2')",
  ];
  const after = [
    "INSERT INTO t2(id, aa, \"b c\") VALUES(3, 'three', 'z')",
    "UPDATE t2 SET aa = 'uno' WHERE id = 1",
    "SELECT * FROM log",
    "SELECT * FROM v1",
    "SELECT * FROM v2",
    "SELECT * FROM v3",
    "SELECT * FROM v5",
  ];
  compare({
    setup,
    alter: ["ALTER TABLE t RENAME COLUMN a TO aa", "ALTER TABLE t RENAME TO t2", "ALTER TABLE o RENAME COLUMN tid TO \"T id\""],
    after,
  });
  // A double-quoted name that resolves nowhere fails on both sides, but native
  // adds "- should this be a string literal in single-quotes?"; so the index
  // on "b c" goes first.
  compare({ setup, alter: ["ALTER TABLE t DROP COLUMN d", "DROP INDEX te", "ALTER TABLE t DROP COLUMN \"b c\""] });
  compare({ setup, alter: ["ALTER TABLE o DROP COLUMN note", "ALTER TABLE t ADD COLUMN e INTEGER DEFAULT 7 CHECK(e > 0)"], fk: true });
});

test("renaming the INTEGER PRIMARY KEY also renames rowid references to that table", () => {
  compare({
    setup: [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a)",
      "CREATE TABLE u(a)",
      "CREATE VIEW v AS SELECT t.rowid, oid, _rowid_, u.rowid AS r FROM t, u",
      "CREATE TABLE log(m)",
      "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO log VALUES(new.rowid); END",
      "INSERT INTO t VALUES(5, 'x')",
      "INSERT INTO u VALUES('y')",
    ],
    alter: ["ALTER TABLE t RENAME COLUMN id TO key"],
    after: ["INSERT INTO t VALUES(6, 'z')", "SELECT * FROM log", "SELECT * FROM v"],
  });
});

test("a table rename renames excluded in a trigger upsert, and a USING view fails after it", () => {
  const upsert = [
    "CREATE TABLE t(k PRIMARY KEY, n)",
    "CREATE TABLE s(k, n)",
    "CREATE TRIGGER tr AFTER INSERT ON s BEGIN INSERT INTO t VALUES(new.k, new.n) ON CONFLICT(k) DO UPDATE SET n = excluded.n; END",
    "INSERT INTO s VALUES(1, 'a')",
  ];
  assert.deepEqual(compare({ setup: upsert, alter: ["ALTER TABLE t RENAME TO excluded2"] }), ["ok"]);
  assert.deepEqual(
    compare({
      setup: ["CREATE TABLE a(x, y)", "CREATE TABLE b(x, z)", "CREATE VIEW v AS SELECT * FROM a JOIN b USING(x)"],
      alter: ["ALTER TABLE a RENAME COLUMN x TO w", "ALTER TABLE b RENAME TO c"],
    }),
    ["error in view v after rename: cannot join using column x - column not present in both tables", "ok"],
  );
});

test("an UPDATE alias in a trigger body stops RENAME and DROP COLUMN on every table but not ADD COLUMN", () => {
  const results = compare({
    setup: [
      "CREATE TABLE t(a, b)",
      "CREATE TABLE o(c, d)",
      "CREATE TABLE other(z)",
      "CREATE TRIGGER au AFTER INSERT ON t BEGIN UPDATE o AS x SET d = x.d + 1 WHERE x.c = new.a; END",
    ],
    alter: [
      "ALTER TABLE other RENAME TO other2",
      "ALTER TABLE other RENAME COLUMN z TO y",
      "ALTER TABLE t DROP COLUMN b",
      "ALTER TABLE other ADD COLUMN q",
    ],
    after: ["INSERT INTO o VALUES(1, 1)", "INSERT INTO t VALUES(1, 2)", "SELECT * FROM o"],
  });
  assert.deepEqual(results, [
    "error in trigger au: no such column: x.d",
    "error in trigger au: no such column: x.d",
    "error in trigger au: no such column: x.d",
    "ok",
  ]);
});

test("a view or trigger that fails after RENAME rolls the schema back", () => {
  const results = compare({
    setup: [
      "CREATE TABLE t(a, b)",
      "CREATE TABLE u(a)",
      "CREATE VIEW v AS SELECT t.a, u.a AS ua FROM t, u WHERE t.b = u.a",
      "CREATE VIEW w AS SELECT b FROM nosuch",
      "INSERT INTO t VALUES(1, 2)",
      "INSERT INTO u VALUES(2)",
    ],
    alter: ["ALTER TABLE t RENAME COLUMN b TO a", "ALTER TABLE t RENAME TO t2", "DROP VIEW w", "ALTER TABLE t RENAME TO t2"],
    after: ["SELECT * FROM v", "INSERT INTO t2 VALUES(3, 2)", "SELECT * FROM v"],
  });
  assert.deepEqual(results, [
    "error in view w: no such table: main.nosuch",
    "error in view w: no such table: main.nosuch",
    "ok",
    "ok",
  ]);
  const triggers = compare({
    setup: [
      "CREATE TABLE t(a, b)",
      "CREATE TABLE log(m)",
      "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO log SELECT b FROM t WHERE a = new.a; END",
    ],
    alter: ["ALTER TABLE log RENAME COLUMN m TO n", "ALTER TABLE t DROP COLUMN b", "BEGIN", "ALTER TABLE t RENAME TO t2", "ROLLBACK"],
    after: ["INSERT INTO t VALUES(1, 2)", "SELECT * FROM log"],
  });
  assert.deepEqual(triggers, ["ok", "error in trigger tr after drop column: no such column: b", "ok", "ok", "ok"]);
});

test("ADD COLUMN checks the definition, then the rows, then a quick check", () => {
  const empty = ["CREATE TABLE t(a)"];
  const filled = ["CREATE TABLE t(a)", "INSERT INTO t VALUES(1), (2)"];
  const definitions = [
    "ALTER TABLE t ADD COLUMN A",
    "ALTER TABLE t ADD COLUMN b PRIMARY KEY",
    "ALTER TABLE t ADD COLUMN b UNIQUE",
    "ALTER TABLE t ADD COLUMN b REFERENCES t(a) DEFAULT 1",
    "ALTER TABLE t ADD COLUMN b NOT NULL",
    "ALTER TABLE t ADD COLUMN b DEFAULT (1 + 1)",
    "ALTER TABLE t ADD COLUMN b NOT NULL DEFAULT 0 CHECK(b > 0)",
    "ALTER TABLE t ADD COLUMN b AS (a * 2) NOT NULL",
  ];
  assert.deepEqual(compare({ setup: empty, alter: definitions, fk: true }), [
    "duplicate column name: A",
    "Cannot add a PRIMARY KEY column",
    "Cannot add a UNIQUE column",
    "ok",
    "duplicate column name: b",
    "duplicate column name: b",
    "duplicate column name: b",
    "duplicate column name: b",
  ]);
  const one = (alter: string, fk = false) => compare({ setup: filled, alter: [alter], fk })[0];
  assert.equal(one("ALTER TABLE t ADD COLUMN b REFERENCES t(a) DEFAULT 1", true), "Cannot add a REFERENCES column with non-NULL default value");
  assert.equal(one("ALTER TABLE t ADD COLUMN b REFERENCES t(a) DEFAULT 1"), "ok");
  assert.equal(one("ALTER TABLE t ADD COLUMN b NOT NULL"), "Cannot add a NOT NULL column with default value NULL");
  assert.equal(one("ALTER TABLE t ADD COLUMN b DEFAULT (1 + 1)"), "Cannot add a column with non-constant default");
  assert.equal(one("ALTER TABLE t ADD COLUMN b DEFAULT CURRENT_TIMESTAMP"), "Cannot add a column with non-constant default");
  assert.equal(one("ALTER TABLE t ADD COLUMN b DEFAULT (CAST('7' AS INTEGER))"), "ok");
  assert.equal(one("ALTER TABLE t ADD COLUMN b DEFAULT -1 CHECK(b > 0)"), "CHECK constraint failed");
  assert.equal(one("ALTER TABLE t ADD COLUMN b AS (a - 1) NOT NULL"), "ok");
  assert.equal(one("ALTER TABLE t ADD COLUMN b AS (nullif(a, 1)) NOT NULL"), "NOT NULL constraint failed");
  assert.equal(one("ALTER TABLE t ADD COLUMN b AS (a * 2) CHECK(b < 4)"), "CHECK constraint failed");
  // The definition's text goes into CREATE TABLE before its closing parenthesis.
  assert.equal(one("ALTER TABLE t ADD COLUMN b TEXT DEFAULT 'x' -- note"), "error in table t after add column: incomplete input");
  const strict = ["CREATE TABLE t(a INTEGER) STRICT", "INSERT INTO t VALUES(1)"];
  assert.deepEqual(
    compare({
      setup: strict,
      alter: [
        "ALTER TABLE t ADD COLUMN b",
        "ALTER TABLE t ADD COLUMN b WIDGET",
        "ALTER TABLE t ADD COLUMN b INTEGER DEFAULT 'x'",
        "ALTER TABLE t ADD COLUMN b INTEGER DEFAULT '5'",
      ],
      after: ["SELECT b, typeof(b) FROM t"],
    }),
    [
      "error in table t after add column: missing datatype for t.b",
      'error in table t after add column: unknown datatype for t.b: "WIDGET"',
      "type mismatch on DEFAULT",
      "ok",
    ],
  );
});

test("DROP COLUMN checks the column, its keys and the last column, then rewrites", () => {
  assert.deepEqual(
    compare({
      setup: [
        "CREATE TABLE t(a, b UNIQUE, c, d, PRIMARY KEY(c), UNIQUE(d))",
        "CREATE TABLE one(x CHECK(x > 0))",
        "CREATE TABLE g(a, b AS (a + 1), c AS (b * 2))",
        "CREATE INDEX ga ON g(a)",
        "INSERT INTO t VALUES(1, 2, 3, 4)",
        "INSERT INTO g(a) VALUES(1)",
      ],
      alter: [
        "ALTER TABLE t DROP COLUMN nosuch",
        "ALTER TABLE t DROP COLUMN C",
        "ALTER TABLE t DROP COLUMN b",
        "ALTER TABLE t DROP COLUMN d",
        "ALTER TABLE one DROP COLUMN x",
        "ALTER TABLE g DROP COLUMN b",
        "ALTER TABLE g DROP COLUMN c",
        "ALTER TABLE g DROP COLUMN a",
        "ALTER TABLE t DROP COLUMN a",
      ],
      after: ["SELECT * FROM g"],
    }),
    [
      'no such column: "nosuch"',
      'cannot drop PRIMARY KEY column: "C"',
      'cannot drop UNIQUE column: "b"',
      "error in table t after drop column: no such column: d",
      'cannot drop column "x": no other columns exist',
      "error in table g after drop column: no such column: b",
      "ok",
      "error in table g after drop column: must have at least one non-generated column",
      "ok",
    ],
  );
});

test("an index names a column the table lacks before anything else, and cannot read the rowid", () => {
  assert.deepEqual(
    compare({
      setup: ["CREATE TABLE t(a, b, c)", "CREATE INDEX lb ON t(b, lower(a))", "CREATE INDEX pc ON t(b) WHERE CASE WHEN c THEN a END"],
      alter: [
        "CREATE INDEX x ON t(random() + nosuch)",
        "CREATE INDEX x ON t(a) WHERE random() > nosuch",
        "CREATE INDEX x ON t(rowid)",
        "ALTER TABLE t DROP COLUMN a",
        "DROP INDEX lb",
        "ALTER TABLE t DROP COLUMN a",
        "DROP INDEX pc",
        "ALTER TABLE t DROP COLUMN a",
      ],
    }),
    [
      "no such column: nosuch",
      "no such column: nosuch",
      "no such column: rowid",
      "error in index lb after drop column: no such column: a",
      "ok",
      "error in index pc after drop column: no such column: a",
      "ok",
      "ok",
    ],
  );
});

test("the temp schema table and sqlite_sequence may not be altered, and a RENAME TO clash comes first", () => {
  assert.deepEqual(
    compare({
      setup: ["CREATE TABLE t(a)", "CREATE TABLE q(id INTEGER PRIMARY KEY AUTOINCREMENT)", "INSERT INTO q DEFAULT VALUES"],
      alter: [
        "ALTER TABLE sqlite_master RENAME TO t",
        "ALTER TABLE sqlite_master RENAME TO sqlite_temp_master",
        "ALTER TABLE sqlite_sequence ADD COLUMN b",
        "ALTER TABLE sqlite_sequence RENAME TO s",
        "ALTER TABLE sqlite_temp_master ADD COLUMN b",
        "ALTER TABLE sqlite_temp_schema RENAME COLUMN name TO x",
        "ALTER TABLE temp.sqlite_master DROP COLUMN name",
        "ALTER TABLE TEMP.sqlite_temp_master ADD COLUMN b",
        "ALTER TABLE main.sqlite_temp_master ADD COLUMN b",
        "ALTER TABLE temp.t ADD COLUMN b",
        "ALTER TABLE aux.t ADD COLUMN b",
        "ALTER TABLE sqlite_temp_master RENAME TO t",
        "ALTER TABLE sqlite_temp_master RENAME TO sqlite_master",
        "ALTER TABLE sqlite_temp_master RENAME TO SQLITE_TEMP_SCHEMA",
        "ALTER TABLE t RENAME TO sqlite_temp_master",
      ],
    }),
    [
      "there is already another table or index with this name: t",
      "table sqlite_master may not be altered",
      "table sqlite_sequence may not be altered",
      "table sqlite_sequence may not be altered",
      "table sqlite_temp_master may not be altered",
      "table sqlite_temp_master may not be altered",
      "table sqlite_temp_master may not be altered",
      "table sqlite_temp_master may not be altered",
      "no such table: main.sqlite_temp_master",
      "no such table: temp.t",
      "no such table: aux.t",
      "table sqlite_temp_master may not be altered",
      "there is already another table or index with this name: sqlite_master",
      "there is already another table or index with this name: SQLITE_TEMP_SCHEMA",
      "object name reserved for internal use: sqlite_temp_master",
    ],
  );
});

test("true and false that read a column are renamed with it, and an ORDER BY AS name under COLLATE is not", () => {
  assert.deepEqual(
    compare({
      setup: [
        'CREATE TABLE g(a, "true" AS (a + 1), b AS (true + 1))',
        "INSERT INTO g(a) VALUES(10)",
        'CREATE VIEW p AS SELECT true, false FROM g',
        'CREATE TABLE t(a, "true", "false" CHECK(false IS NOT 3), c)',
        "INSERT INTO t VALUES('B', 5, 7, 'a'), ('a', 6, 8, 'B')",
        "CREATE VIEW v AS SELECT true, false, c AS a FROM t ORDER BY a COLLATE nocase",
        "CREATE VIEW w AS SELECT c AS k FROM t ORDER BY a COLLATE nocase DESC",
        'CREATE TRIGGER tr AFTER UPDATE ON t WHEN new.true > 0 BEGIN UPDATE g SET a = a + 1 WHERE true > 0; END',
      ],
      alter: [
        'ALTER TABLE g RENAME COLUMN "true" TO x',
        'ALTER TABLE t RENAME COLUMN "true" TO y',
        'ALTER TABLE t RENAME COLUMN "false" TO z',
        "ALTER TABLE t RENAME COLUMN a TO n",
      ],
      after: ["UPDATE t SET c = c", "SELECT * FROM g"],
    }),
    ["ok", "ok", "ok", "ok"],
  );
});

test("keyword names and strings or quoted names holding ( ) , do not break the rewrite", () => {
  assert.deepEqual(
    compare({
      setup: [
        'CREATE TABLE "deferrable"(a PRIMARY KEY, b REFERENCES "deferrable"(a) NOT DEFERRABLE)',
        'CREATE TABLE p("initially" PRIMARY KEY)',
        'CREATE TABLE c(x REFERENCES p("initially") Deferrable Initially Deferred)',
        `CREATE TABLE s(a DEFAULT ')', "x)" DEFAULT '(', b DEFAULT ',', u DEFAULT 'unique', c)`,
        "INSERT INTO s(c) VALUES(1)",
      ],
      alter: [
        'ALTER TABLE "deferrable" RENAME TO d',
        'ALTER TABLE p RENAME COLUMN "initially" TO k',
        "ALTER TABLE s ADD COLUMN e DEFAULT 'e'",
        "ALTER TABLE s DROP COLUMN b",
        'ALTER TABLE s DROP COLUMN "x)"',
        "ALTER TABLE s DROP COLUMN u",
        'ALTER TABLE s RENAME COLUMN c TO "(c"',
        "ALTER TABLE s ADD COLUMN f",
      ],
    }),
    ["ok", "ok", "ok", "ok", "ok", "ok", "ok", "ok"],
  );
});

test("a CHECK reads the row's rowid on writes, an image restore and a delta", () => {
  const setup = ["CREATE TABLE t(a)", "INSERT INTO t VALUES(1), (2)"];
  const writes = ["INSERT INTO t(a) VALUES(3)", "UPDATE t SET a = a + 10", "INSERT INTO c VALUES(1)"];
  assert.deepEqual(
    compare({
      setup: [...setup, "CREATE TABLE c(a, CHECK(rowid > 0))", "CREATE TABLE n(a)", "INSERT INTO n(rowid, a) VALUES(-1, 1)"],
      alter: [
        "ALTER TABLE t ADD COLUMN b DEFAULT 1 CHECK(rowid > 0)",
        "ALTER TABLE n ADD COLUMN b DEFAULT 1 CHECK(rowid > 0)",
        ...writes,
      ],
      after: ["SELECT rowid, * FROM t", "SELECT rowid, * FROM c"],
    }),
    ["ok", "CHECK constraint failed", "ok", "ok", "ok"],
  );
  const native = nativeSide(false);
  for (const query of [...setup, "ALTER TABLE t ADD COLUMN b DEFAULT 1 CHECK(rowid > 0)", "CREATE TABLE c(a, CHECK(rowid > 0))", ...writes]) native(query);
  const expected = native("SELECT rowid, * FROM t");
  for (const [side, runtime] of [["js", js], ["wasm", wasm]] as const) {
    const exec = (db: unknown, query: string) => {
      const out = JSON.parse(runtime.database_exec(db as never, query, "[]", false));
      assert.ok(!out.error, `${side} ${query}: ${JSON.stringify(out.error)}`);
      return ((out.rows ?? []) as Record<string, Cell>[]).map((row) => Object.values(row).map(aotValue));
    };
    const db = runtime.database_open();
    for (const query of [...setup, "ALTER TABLE t ADD COLUMN b DEFAULT 1 CHECK(rowid > 0)", "CREATE TABLE c(a, CHECK(rowid > 0))"]) exec(db, query);
    const mirror = runtime.database_clone(db);
    assert.equal(runtime.database_ack_delta(db, runtime.database_serial(db)), "{}");
    for (const query of writes) exec(db, query);
    assert.equal(runtime.database_apply_delta(mirror, runtime.database_delta(db, false)), "{}", `${side}: delta`);
    const restored = runtime.database_open();
    assert.equal(runtime.database_restore(restored, runtime.database_dump(db)), "{}", `${side}: restore`);
    for (const target of [db, mirror, restored]) assert.deepEqual(exec(target, "SELECT rowid, * FROM t"), expected, side);
  }
});
