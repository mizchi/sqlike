// SQLite counts foreign key violations as a statement writes rows
// (`OP_FkCounter`): a row that refers to a missing parent adds one, a deleted
// orphan or a new parent of orphans takes them away, and the statement fails
// only when its own count does not come back to zero. Violations made with
// foreign keys off, or a database opened with them, fail nothing that does not
// touch them. Deferred keys and `defer_foreign_keys` count until COMMIT, a
// savepoint keeps their count, and DROP TABLE deletes the table's rows first.
// Each sequence runs on SQLite and on SQLike's JS and Wasm engines, its writes
// dynamic and prepared.
import { test } from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { readFileSync } from "node:fs";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { aotValue } from "../src/aot-values.ts";
import type { Cell } from "../src/contract.ts";

type Engine = typeof js;
const wasm = (
  await WebAssembly.instantiate(
    readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"),
    {},
    { builtins: ["js-string"], importedStringConstants: "_" },
  )
).instance.exports as unknown as Engine;

const json = (value: unknown) => JSON.stringify(value, (_k, v) => (typeof v === "bigint" ? Number(v) : v));
const rows = (text: string) => {
  const out = JSON.parse(text);
  if (out.error) throw Error(String(out.error.message ?? out.error));
  return (out.rows as (Cell[] | Record<string, Cell>)[]).map((row) =>
    (Array.isArray(row) ? row : Object.values(row)).map(aotValue),
  );
};
const attempt = (run: () => string) => {
  try {
    return run();
  } catch (error) {
    return (error as Error).message;
  }
};

/** Rows written with foreign keys off (`setup`), then `steps` with them on. */
type Sequence = { setup?: string[]; steps: string[]; check?: string[]; native?: string[] };

/** The outcome of `sql` on SQLite, and whether it returns rows. */
const nativeRun = (db: DatabaseSync, sql: string): [string, boolean] => {
  let reads = false;
  const outcome = attempt(() => {
    const statement = db.prepare(sql);
    reads = statement.columns().length > 0;
    if (reads) return json(statement.all().map((row) => Object.values(row as object)));
    statement.run();
    return "ok";
  });
  return [outcome, reads];
};
const nativeStep = (db: DatabaseSync, sql: string) => nativeRun(db, sql)[0];

const writes = /^(INSERT|UPDATE|DELETE|REPLACE)\b/i;

function compare(name: string, { setup = [], steps, check = [], native: expected }: Sequence) {
  const native = new DatabaseSync(":memory:", { enableForeignKeyConstraints: false });
  try {
    for (const step of setup) native.exec(step);
    native.exec("PRAGMA foreign_keys = ON");
    const results = steps.map((step) => nativeRun(native, step));
    const outcomes = results.map(([outcome]) => outcome);
    if (expected !== undefined) assert.deepEqual(outcomes, expected, `${name}: SQLite`);
    const reads = results.map(([, reads]) => reads);
    const after = check.map((query) => nativeStep(native, query));
    for (const [engineName, engine] of [["js", js], ["wasm", wasm]] as const) {
      for (const prepared of [false, true]) {
        const label = `${name} (${engineName}${prepared ? ", prepared" : ""})`;
        const db = engine.database_open();
        for (const step of ["PRAGMA foreign_keys = OFF", ...setup, "PRAGMA foreign_keys = ON"]) {
          rows(engine.database_exec(db, step, "[]", false));
        }
        const got = steps.map((step, i) =>
          attempt(() => {
            const out = rows(
              prepared && writes.test(step)
                ? engine.database_prepared_exec(engine.database_prepare(db, step), "[]", false, true)
                : engine.database_exec(db, step, "[]", false),
            );
            return reads[i] ? json(out) : "ok";
          }),
        );
        assert.deepEqual(got, outcomes, label);
        const state = check.map((query) => attempt(() => json(rows(engine.database_query_values(db, query, "[]")))));
        assert.deepEqual(state, after, `${label}: ${check.join("; ")}`);
      }
    }
  } finally {
    native.close();
  }
}

const failed = "FOREIGN KEY constraint failed";
const parent = "CREATE TABLE p(id INTEGER PRIMARY KEY)";
const child = "CREATE TABLE c(x REFERENCES p, z)";
const deferredChild = "CREATE TABLE c(x REFERENCES p DEFERRABLE INITIALLY DEFERRED, z)";
const orphans = [parent, child, "INSERT INTO c VALUES(1, 0)", "INSERT INTO c VALUES(1, 1)", "CREATE TABLE o(a)"];
const both = ["SELECT * FROM c", "SELECT * FROM p"];
const onInsert = (body: string) => `CREATE TRIGGER tr AFTER INSERT ON o BEGIN ${body}; END`;

test("violations made with foreign keys off fail only the writes that add one", () => {
  const cases: Record<string, Sequence> = {
    "an unrelated insert": { setup: orphans, steps: ["INSERT INTO o VALUES(1)"], check: ["SELECT * FROM o"], native: ["ok"] },
    "a valid child": { setup: orphans, steps: ["INSERT INTO p VALUES(5)", "INSERT INTO c VALUES(5, 9)"], check: both, native: ["ok", "ok"] },
    "a new orphan": { setup: orphans, steps: ["INSERT INTO c VALUES(7, 9)"], check: both, native: [failed] },
    "an UPDATE of another column": { setup: orphans, steps: ["UPDATE c SET z = z + 10"], check: both, native: ["ok"] },
    "an orphan moved to another missing key": { setup: orphans, steps: ["UPDATE c SET x = 2 WHERE z = 0"], check: both, native: [failed] },
    "an orphan given a parent": {
      setup: orphans, steps: ["INSERT INTO p VALUES(5)", "UPDATE c SET x = 5 WHERE z = 0"], check: both, native: ["ok", "ok"] },
    "a deleted orphan": { setup: orphans, steps: ["DELETE FROM c WHERE z = 0", "DELETE FROM c"], check: both, native: ["ok", "ok"] },
    "the parent inserted, then deleted": {
      setup: orphans, steps: ["INSERT INTO p VALUES(1)", "DELETE FROM p"], check: both, native: ["ok", failed] },
    "parents inserted by one statement": { setup: orphans, steps: ["INSERT INTO p VALUES(1), (2)"], check: both, native: ["ok"] },
    "in a transaction": {
      setup: orphans, steps: ["BEGIN", "INSERT INTO o VALUES(1)", "UPDATE c SET z = 3", "COMMIT"], check: both,
      native: ["ok", "ok", "ok", "ok"] },
    "a key to a column without a key": {
      setup: ["CREATE TABLE p(id, k)", "CREATE TABLE c(x REFERENCES p(k), z)", "INSERT INTO c VALUES(1, 0)",
        "INSERT INTO p VALUES(1, 1)", "CREATE TABLE o(a)"],
      steps: ["INSERT INTO o VALUES(1)", "UPDATE p SET id = 2", "UPDATE c SET z = 5", "UPDATE c SET x = 2"], check: both,
      native: ["ok", "ok", "ok", 'foreign key mismatch - "c" referencing "p"'] },
    "a parent without a primary key": {
      setup: ["CREATE TABLE p(id, k)", "CREATE TABLE c(x REFERENCES p ON UPDATE CASCADE, z)", "INSERT INTO c VALUES(1, 0)",
        "INSERT INTO p VALUES(1, 1)"],
      steps: ["UPDATE p SET k = 2"], check: both, native: ["ok"] },
    "a view as parent": {
      setup: ["CREATE VIEW p AS SELECT 1 AS id", child, "INSERT INTO c VALUES(1, 0)", "CREATE TABLE o(a)"],
      steps: ["INSERT INTO o VALUES(1)", "UPDATE c SET z = 5"], check: ["SELECT * FROM c"], native: ["ok", "ok"] },
    "a missing parent table": {
      setup: [child, "INSERT INTO c VALUES(1, 0)", "CREATE TABLE o(a)"],
      steps: ["INSERT INTO o VALUES(1)", "UPDATE c SET z = 5", "BEGIN", "INSERT INTO o VALUES(2)", "COMMIT"],
      check: ["SELECT * FROM c", "SELECT * FROM o"], native: ["ok", "ok", "ok", "ok", "ok"] },
    "a self-reference, another column": {
      setup: ["CREATE TABLE t(id INTEGER PRIMARY KEY, up REFERENCES t, z)", "INSERT INTO t VALUES(1, 9, 0)"],
      steps: ["UPDATE t SET z = 1", "INSERT INTO t VALUES(2, 1, 0)", "INSERT INTO t VALUES(9, NULL, 0), (10, 11, 0)"],
      check: ["SELECT * FROM t"], native: ["ok", "ok", failed] },
    // SQLite checks a key to the table itself whenever an UPDATE changes any
    // key column, so the orphan fails an UPDATE of the other key.
    "a self-reference when another key changes": {
      setup: [parent, "CREATE TABLE t(id INTEGER PRIMARY KEY, up REFERENCES t, q REFERENCES p)", "INSERT INTO p VALUES(1)",
        "INSERT INTO t VALUES(2, 99, NULL)"],
      steps: ["UPDATE t SET q = 1"], check: ["SELECT * FROM t"], native: [failed] },
  };
  for (const [name, sequence] of Object.entries(cases)) compare(name, sequence);
});

test("a statement fails only when its own writes do not cancel out", () => {
  const two = [parent, child, "INSERT INTO c VALUES(1, 0)", "INSERT INTO c VALUES(1, 1)", "CREATE TABLE o(a)"];
  const one = [parent, child, "INSERT INTO c VALUES(1, 0)", "CREATE TABLE o(a)"];
  const cases: Record<string, Sequence> = {
    "an orphan, then its parent": {
      setup: [parent, child, "CREATE TABLE o(a)"],
      steps: [onInsert("INSERT INTO c VALUES(99, 0); INSERT INTO p VALUES(99)"), "INSERT INTO o VALUES(1)"], check: both,
      native: ["ok", "ok"] },
    "an orphan, then the parent of two": {
      setup: two, steps: [onInsert("INSERT INTO c VALUES(99, 0); INSERT INTO p VALUES(1)"), "INSERT INTO o VALUES(1)"],
      check: both, native: ["ok", failed] },
    "an orphan, then the parent of one": {
      setup: one, steps: [onInsert("INSERT INTO c VALUES(99, 0); INSERT INTO p VALUES(1)"), "INSERT INTO o VALUES(1)"],
      check: both, native: ["ok", "ok"] },
    "two orphans, then the parent of two": {
      setup: two,
      steps: [onInsert("INSERT INTO c VALUES(99, 0); INSERT INTO c VALUES(98, 0); INSERT INTO p VALUES(1)"),
        "INSERT INTO o VALUES(1)"],
      check: both, native: ["ok", "ok"] },
    "an orphan, the parent of one, another orphan": {
      setup: one,
      steps: [onInsert("INSERT INTO c VALUES(99, 0); INSERT INTO p VALUES(1); INSERT INTO c VALUES(98, 0)"),
        "INSERT INTO o VALUES(1)"],
      check: both, native: ["ok", failed] },
    "an orphan, then old orphans deleted": {
      setup: two, steps: [onInsert("INSERT INTO c VALUES(99, 0); DELETE FROM c WHERE x = 1"), "INSERT INTO o VALUES(1)"],
      check: both, native: ["ok", "ok"] },
    "an old orphan deleted first": {
      setup: two,
      steps: [onInsert("DELETE FROM c WHERE x = 1 AND z = 0; INSERT INTO c VALUES(99, 0)"), "INSERT INTO o VALUES(1)"],
      check: both, native: ["ok", failed] },
    "below zero, then the next statement": {
      setup: two,
      steps: [onInsert("INSERT INTO c VALUES(7, 0); INSERT INTO p VALUES(1)"), "INSERT INTO o VALUES(1)", "INSERT INTO p VALUES(9)"],
      check: both, native: ["ok", failed, "ok"] },
    "a parent key moved onto an orphan's": {
      setup: [...one, "INSERT INTO p VALUES(5)", "INSERT INTO c VALUES(5, 0)"], steps: ["UPDATE p SET id = 1"], check: both,
      native: ["ok"] },
    "a parent key moved onto two orphans'": {
      setup: [...two, "INSERT INTO p VALUES(5)", "INSERT INTO c VALUES(5, 0)"], steps: ["UPDATE p SET id = 1"], check: both,
      native: [failed] },
    "a parent deleted and inserted again": {
      setup: [parent, child, "CREATE TABLE o(a)", "INSERT INTO p VALUES(5)", "INSERT INTO c VALUES(5, 0)"],
      steps: [onInsert("DELETE FROM p; INSERT INTO p VALUES(5)"), "INSERT INTO o VALUES(1)", "REPLACE INTO p VALUES(5)"],
      check: both, native: ["ok", "ok", "ok"] },
    "ON DELETE CASCADE, SET NULL and ON UPDATE CASCADE with an orphan": {
      setup: [parent, "CREATE TABLE c(x REFERENCES p ON DELETE CASCADE ON UPDATE CASCADE, z)",
        "CREATE TABLE d(x REFERENCES p ON DELETE SET NULL ON UPDATE SET NULL, z)", "INSERT INTO p VALUES(5)", "INSERT INTO c VALUES(5, 0)",
        "INSERT INTO c VALUES(1, 0)", "INSERT INTO d VALUES(5, 0)", "INSERT INTO d VALUES(1, 0)"],
      steps: ["UPDATE p SET id = 3", "DELETE FROM p"], check: ["SELECT * FROM c", "SELECT * FROM d"], native: ["ok", "ok"] },
    "RESTRICT with an orphan": {
      setup: [parent, "CREATE TABLE c(x REFERENCES p ON DELETE RESTRICT, z)", "INSERT INTO p VALUES(5)", "INSERT INTO c VALUES(1, 0)"],
      steps: ["DELETE FROM p", "INSERT INTO p VALUES(5)", "INSERT INTO c VALUES(5, 0)", "DELETE FROM p"], check: both,
      native: ["ok", "ok", "ok", failed] },
    // Rows are deleted in rowid order: an orphan deleted after a parent takes
    // away the violation the parent made, but one deleted before it counts
    // nothing, as the count was still zero.
    "a self-reference deleted in rowid order": {
      setup: ["CREATE TABLE t(id INTEGER PRIMARY KEY, up REFERENCES t)", "INSERT INTO t VALUES(1, NULL)",
        "INSERT INTO t VALUES(2, 1)", "INSERT INTO t VALUES(3, 99)", "INSERT INTO t VALUES(4, 98)", "INSERT INTO t VALUES(5, NULL)",
        "INSERT INTO t VALUES(6, 5)"],
      steps: ["DELETE FROM t WHERE id IN (1, 3)", "DELETE FROM t WHERE id IN (5, 4)", "DELETE FROM t"], check: ["SELECT * FROM t"],
      native: ["ok", failed, "ok"] },
    "a self-reference to the row itself": {
      setup: ["CREATE TABLE t(id INTEGER PRIMARY KEY, up REFERENCES t)", "INSERT INTO t VALUES(1, 1)", "INSERT INTO t VALUES(2, 1)"],
      steps: ["DELETE FROM t WHERE id = 1", "INSERT INTO t VALUES(3, 3)", "UPDATE t SET id = 4, up = 4 WHERE id = 3", "DELETE FROM t"],
      check: ["SELECT * FROM t"], native: [failed, "ok", "ok", "ok"] },
    "a self-reference by a key that is not the rowid": {
      setup: ["CREATE TABLE t(k TEXT UNIQUE, up REFERENCES t(k))", "INSERT INTO t VALUES('a', 'a')", "INSERT INTO t VALUES('b', 'a')"],
      steps: ["UPDATE t SET k = 'c', up = 'c' WHERE k = 'a'", "UPDATE t SET up = k", "UPDATE t SET k = 'c', up = 'c' WHERE k = 'a'",
        "UPDATE t SET up = 'c'", "DELETE FROM t WHERE k = 'c'", "DELETE FROM t"],
      check: ["SELECT * FROM t"], native: [failed, "ok", "ok", "ok", failed, "ok"] },
    // One row inserted outside a trigger fails at once and does not count the
    // keys that reference its table; several writes count them.
    "one row that is the parent of an orphan": {
      setup: ["CREATE TABLE t(id INTEGER PRIMARY KEY, up REFERENCES t, u UNIQUE)", "INSERT INTO t VALUES(7, 5, 7)",
        "INSERT INTO t VALUES(8, 6, 8)", "INSERT INTO t VALUES(9, 4, 9)"],
      steps: ["INSERT INTO t VALUES(5, 99, 5)", "INSERT INTO t SELECT 5, 99, 5", "DELETE FROM t WHERE id = 5",
        "INSERT INTO t VALUES(6, 99, 6) ON CONFLICT(u) DO NOTHING",
        "INSERT INTO t VALUES(6, 99, 6) ON CONFLICT(u) DO UPDATE SET up = excluded.up",
        "INSERT INTO t VALUES(4, 99, 4) ON CONFLICT(u) DO UPDATE SET u = excluded.u", "INSERT INTO t VALUES(4, 99, 4) RETURNING id"],
      check: ["SELECT * FROM t"], native: [failed, "ok", failed, failed, "ok", failed, "[[4]]"] },
    "RETURNING before the check": {
      setup: [parent, child], steps: ["INSERT INTO c VALUES(7, 0) RETURNING *"], check: both, native: [failed] },
  };
  for (const [name, sequence] of Object.entries(cases)) compare(name, sequence);
});

test("deferred violations count until COMMIT, as savepoints and defer_foreign_keys keep them", () => {
  const deferred = [parent, deferredChild, "CREATE TABLE o(a)"];
  const two = [...deferred, "INSERT INTO c VALUES(1, 0)", "INSERT INTO c VALUES(1, 1)"];
  const immediate = [parent, child, "CREATE TABLE o(a)"];
  const cases: Record<string, Sequence> = {
    "COMMIT fails and keeps the transaction": {
      steps: [...deferred, "BEGIN", "INSERT INTO c VALUES(1, 0)", "COMMIT", "INSERT INTO p VALUES(1)", "COMMIT"], check: both,
      native: ["ok", "ok", "ok", "ok", "ok", failed, "ok", "ok"] },
    "outside a transaction": { steps: [...deferred, "INSERT INTO c VALUES(1, 0)"], check: both, native: ["ok", "ok", "ok", failed] },
    "old violations": {
      setup: two, steps: ["BEGIN", "INSERT INTO o VALUES(1)", "COMMIT", "INSERT INTO o VALUES(2)"], check: ["SELECT * FROM o"],
      native: ["ok", "ok", "ok", "ok"] },
    "a new one cancelled by the parent of an old one": {
      setup: [...deferred, "INSERT INTO c VALUES(1, 0)"], steps: ["BEGIN", "INSERT INTO c VALUES(7, 0)", "INSERT INTO p VALUES(1)", "COMMIT"], check: both,
      native: ["ok", "ok", "ok", "ok"] },
    // The parent of two old violations takes both away, so the count goes
    // below zero and COMMIT fails with no violation left.
    "below zero at COMMIT": {
      setup: two, steps: ["BEGIN", "INSERT INTO c VALUES(7, 0)", "INSERT INTO p VALUES(1)", "COMMIT", "ROLLBACK"], check: both,
      native: ["ok", "ok", "ok", failed, "ok"] },
    "below zero at COMMIT with none left": {
      setup: two,
      steps: ["BEGIN", "INSERT INTO c VALUES(7, 0)", "INSERT INTO p VALUES(1)", "INSERT INTO p VALUES(7)", "COMMIT", "ROLLBACK"],
      check: both, native: ["ok", "ok", "ok", "ok", failed, "ok"] },
    "an old one deleted before a new one": {
      setup: two, steps: ["BEGIN", "DELETE FROM c WHERE x = 1 AND z = 0", "INSERT INTO c VALUES(7, 0)", "COMMIT"], check: both,
      native: ["ok", "ok", "ok", failed] },
    "an old one deleted after a new one": {
      setup: two, steps: ["BEGIN", "INSERT INTO c VALUES(7, 0)", "DELETE FROM c WHERE x = 1 AND z = 0", "COMMIT"], check: both,
      native: ["ok", "ok", "ok", "ok"] },
    "ROLLBACK TO a savepoint": {
      steps: [...deferred, "BEGIN", "SAVEPOINT a", "INSERT INTO c VALUES(7, 0)", "ROLLBACK TO a", "COMMIT"], check: both,
      native: ["ok", "ok", "ok", "ok", "ok", "ok", "ok", "ok"] },
    "RELEASE of the outermost savepoint": {
      steps: [...deferred, "SAVEPOINT a", "INSERT INTO c VALUES(7, 0)", "RELEASE a", "ROLLBACK"], check: both,
      native: ["ok", "ok", "ok", "ok", "ok", failed, "ok"] },
    "a failed statement takes its count back": {
      steps: [...deferred, "CREATE TABLE u(a UNIQUE)", "INSERT INTO u VALUES(1)",
        "CREATE TRIGGER tr AFTER INSERT ON o BEGIN INSERT INTO c VALUES(new.a, 0); INSERT INTO u VALUES(1); END",
        "BEGIN", "INSERT INTO o VALUES(7)", "COMMIT"],
      check: both },
    "defer_foreign_keys defers an immediate key": {
      steps: [...immediate, "BEGIN", "PRAGMA defer_foreign_keys = ON", "INSERT INTO c VALUES(7, 0)", "COMMIT", "ROLLBACK",
        "PRAGMA defer_foreign_keys"],
      check: both },
    "defer_foreign_keys off forgets what it deferred": {
      steps: [...immediate, "BEGIN", "PRAGMA defer_foreign_keys = ON", "INSERT INTO c VALUES(7, 0)",
        "PRAGMA defer_foreign_keys = OFF", "INSERT INTO o VALUES(1)", "COMMIT"],
      check: both },
    "defer_foreign_keys off forgets the deferred keys too": {
      steps: [...deferred, "BEGIN", "INSERT INTO c VALUES(7, 0)", "PRAGMA defer_foreign_keys = OFF", "COMMIT"], check: both },
    "defer_foreign_keys resolved, then cleared by COMMIT": {
      steps: [...immediate, "BEGIN", "PRAGMA defer_foreign_keys = ON", "INSERT INTO c VALUES(7, 0)", "INSERT INTO p VALUES(7)",
        "COMMIT", "PRAGMA defer_foreign_keys", "INSERT INTO c VALUES(8, 0)"],
      check: both },
    "defer_foreign_keys outside a transaction": {
      steps: [...immediate, "PRAGMA defer_foreign_keys = ON", "PRAGMA defer_foreign_keys", "INSERT INTO c VALUES(7, 0)",
        "INSERT INTO c VALUES(NULL, 0)", "PRAGMA defer_foreign_keys"],
      check: both },
    // RESTRICT is left to the counters while defer_foreign_keys is on.
    "defer_foreign_keys and RESTRICT": {
      steps: [parent, "CREATE TABLE c(x REFERENCES p ON DELETE RESTRICT, z)", "INSERT INTO p VALUES(1)", "INSERT INTO c VALUES(1, 0)",
        "BEGIN", "PRAGMA defer_foreign_keys = ON", "DELETE FROM p", "INSERT INTO p VALUES(1)", "COMMIT"],
      check: both },
    "a negative count outside a transaction": {
      setup: two,
      steps: [onInsert("INSERT INTO c VALUES(7, 0); INSERT INTO p VALUES(1)"), "INSERT INTO o VALUES(1)", "INSERT INTO o VALUES(2)"],
      check: both },
  };
  for (const [name, sequence] of Object.entries(cases)) compare(name, sequence);
});

test("DROP TABLE deletes the table's rows first, with the actions of the keys that reference it", () => {
  const deferred = [parent, deferredChild, "CREATE TABLE o(a)"];
  const master = ["SELECT name FROM sqlite_master ORDER BY name"];
  const cases: Record<string, Sequence> = {
    "a parent with a child": {
      steps: [parent, child, "INSERT INTO p VALUES(1)", "INSERT INTO c VALUES(1, 0)", "DROP TABLE p"], check: master,
      native: ["ok", "ok", "ok", "ok", failed] },
    "a parent with orphans only": {
      setup: orphans, steps: ["DROP TABLE p", "INSERT INTO o VALUES(1)"], check: [...master, "SELECT * FROM c"], native: ["ok", "ok"] },
    "a parent with orphans and a child": {
      setup: orphans, steps: ["INSERT INTO p VALUES(5)", "INSERT INTO c VALUES(5, 5)", "DROP TABLE p"], check: master,
      native: ["ok", "ok", failed] },
    "a child with orphans": { setup: orphans, steps: ["DROP TABLE c", "INSERT INTO o VALUES(1)"], check: master, native: ["ok", "ok"] },
    "ON DELETE CASCADE and changes()": {
      steps: [parent, "CREATE TABLE c(x REFERENCES p ON DELETE CASCADE, z)", "INSERT INTO p VALUES(1), (2), (3)",
        "INSERT INTO c VALUES(1, 0)", "INSERT INTO c VALUES(2, 0)", "DROP TABLE p", "SELECT changes()"],
      check: [...master, "SELECT * FROM c"] },
    "ON DELETE SET NULL, with the child's triggers and without the table's": {
      steps: [parent, "CREATE TABLE c(x REFERENCES p ON DELETE SET NULL, z)", "CREATE TABLE log(m)",
        "CREATE TRIGGER tp AFTER DELETE ON p BEGIN INSERT INTO log VALUES('p' || old.id); END",
        "CREATE TRIGGER tc AFTER UPDATE ON c BEGIN INSERT INTO log VALUES('c' || coalesce(new.x, 'null')); END",
        "INSERT INTO p VALUES(1), (2)", "INSERT INTO c VALUES(1, 0), (2, 0)", "DROP TABLE p"],
      check: ["SELECT * FROM log", "SELECT * FROM c"] },
    "ON DELETE RESTRICT": {
      steps: [parent, "CREATE TABLE c(x REFERENCES p ON DELETE RESTRICT, z)", "INSERT INTO p VALUES(1)", "INSERT INTO c VALUES(1, 0)",
        "DROP TABLE p"],
      check: master, native: ["ok", "ok", "ok", "ok", failed] },
    "a parent without rows": {
      steps: [parent, child, "INSERT INTO p VALUES(1)", "DELETE FROM p", "DROP TABLE p", "INSERT INTO c VALUES(NULL, 1)",
        "INSERT INTO c VALUES(1, 1)"],
      check: master },
    "a parent referenced by a key it lacks": {
      steps: ["CREATE TABLE p(id, k)", "CREATE TABLE c(x REFERENCES p(k), z)", "INSERT INTO p VALUES(1, 1)", "DROP TABLE p"],
      check: master },
    // The DELETE that DROP runs skips a key without its parent key: no
    // action, RESTRICT or count. A write of an action still fails on one.
    ...Object.fromEntries(["CASCADE", "SET NULL", "SET DEFAULT", "RESTRICT"].map((action) => [
      `a parent referenced by a key it lacks, ON DELETE ${action}`, {
        setup: ["CREATE TABLE p(id, k)", `CREATE TABLE c(x REFERENCES p(k) ON DELETE ${action}, z)`, "CREATE TABLE log(m)",
          "CREATE TRIGGER tc AFTER UPDATE ON c BEGIN INSERT INTO log VALUES(1); END",
          "INSERT INTO p VALUES(1, 1)", "INSERT INTO c VALUES(1, 0)"],
        steps: ["DROP TABLE p", "SELECT changes()"],
        check: [...master, "SELECT * FROM c", "SELECT * FROM log"], native: ["ok", "[[1]]"] }])),
    "a key it lacks beside one it has, in the same child": {
      setup: ["CREATE TABLE q(id INTEGER PRIMARY KEY, k)", "CREATE TABLE c(x REFERENCES q ON DELETE CASCADE, y REFERENCES q(k))",
        "INSERT INTO q VALUES(1, 1)", "INSERT INTO c VALUES(1, 1)"],
      steps: ["DROP TABLE q"], check: [...master, "SELECT * FROM c"], native: ['foreign key mismatch - "c" referencing "q"'] },
    "a cascade that reaches a key its table lacks": {
      setup: [parent, "CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p ON DELETE CASCADE, k)",
        "CREATE TABLE d(y REFERENCES c(k) ON DELETE SET NULL)", "INSERT INTO p VALUES(1)", "INSERT INTO c VALUES(1, 1, 1)"],
      steps: ["DROP TABLE p"], check: [...master, "SELECT * FROM c"], native: ['foreign key mismatch - "d" referencing "c"'] },
    "a self-reference": {
      steps: ["CREATE TABLE t(id INTEGER PRIMARY KEY, up REFERENCES t)", "INSERT INTO t VALUES(1, NULL), (2, 1), (3, 2)", "DROP TABLE t"],
      check: master },
    "a deferred child with a parent, in a transaction": {
      steps: [...deferred, "INSERT INTO p VALUES(1)", "INSERT INTO c VALUES(1, 0)", "BEGIN", "DROP TABLE p", "COMMIT", "ROLLBACK"],
      check: master },
    "a deferred parent dropped and created again": {
      steps: [...deferred, "INSERT INTO p VALUES(1)", "INSERT INTO c VALUES(1, 0)", "BEGIN", "DROP TABLE p", parent, "COMMIT",
        "INSERT INTO p VALUES(1)", "COMMIT"],
      check: master },
    "a deferred child resolves its violations": {
      steps: [...deferred, "BEGIN", "INSERT INTO c VALUES(7, 0)", "DROP TABLE c", "COMMIT"], check: master },
    // A table that has no key and that no key references is dropped without
    // deleting its rows, so changes() keeps the last write's count.
    "a table without keys under defer_foreign_keys": {
      steps: [parent, child, "CREATE TABLE u(a)", "INSERT INTO u VALUES(1), (2), (3)", "BEGIN", "PRAGMA defer_foreign_keys = ON",
        "INSERT INTO c VALUES(7, 0)", "DROP TABLE u", "SELECT changes()", "ROLLBACK"],
      check: master },
    "an immediate child is not deleted": {
      steps: [parent, child, "BEGIN", "PRAGMA defer_foreign_keys = ON", "INSERT INTO c VALUES(7, 0)", "DROP TABLE c", "COMMIT"],
      check: master },
    // A missing parent table counts as empty, so its rows resolve violations
    // that are not theirs.
    "a deferred child of a missing table": {
      setup: ["CREATE TABLE c(x REFERENCES p DEFERRABLE INITIALLY DEFERRED, z)", "INSERT INTO c VALUES(7, 0)",
        "CREATE TABLE q(id INTEGER PRIMARY KEY)", "CREATE TABLE d(y REFERENCES q DEFERRABLE INITIALLY DEFERRED)"],
      steps: ["BEGIN", "INSERT INTO d VALUES(5)", "DROP TABLE c", "COMMIT", "ROLLBACK"], check: master },
  };
  for (const [name, sequence] of Object.entries(cases)) compare(name, sequence);
});

test("an UPDATE skips a target that its REPLACE deleted", () => {
  // The outer INSERT OR REPLACE gives the trigger's UPDATE its policy. Its
  // REPLACE deletes a conflicting row, whose cascade deletes the target, and
  // SQLite seeks the target again and skips it: no key check, no change and no
  // AFTER UPDATE trigger.
  const table = "CREATE TABLE t(id INTEGER PRIMARY KEY, up REFERENCES t ON DELETE CASCADE, u UNIQUE)";
  const fire = (body: string) => [
    "CREATE TABLE o(a)", "CREATE TABLE log(m)",
    "CREATE TRIGGER tt AFTER UPDATE ON t BEGIN INSERT INTO log VALUES('u' || new.id); END",
    `CREATE TRIGGER tr AFTER INSERT ON o BEGIN ${body}; INSERT INTO log VALUES(changes()); END`,
    "INSERT OR REPLACE INTO o VALUES(1)"];
  const check = ["SELECT * FROM t", "SELECT rowid, m FROM log"];
  const cases: Record<string, Sequence> = {
    "the target": { steps: [table, "INSERT INTO t VALUES(1, NULL, 1)", "INSERT INTO t VALUES(2, 1, 2)", ...fire("UPDATE t SET u = 1 WHERE id = 2")],
      check },
    "a later target": {
      steps: [table, "INSERT INTO t VALUES(1, NULL, 1)", "INSERT INTO t VALUES(2, 1, 2)", "INSERT INTO t VALUES(3, 2, 3)",
        ...fire("UPDATE t SET u = u - 1 WHERE id >= 2")],
      check },
    "a target that a cascade does not reach": {
      steps: [table, "INSERT INTO t VALUES(1, NULL, 1)", "INSERT INTO t VALUES(2, 1, 2)", "INSERT INTO t VALUES(3, NULL, 3)",
        ...fire("UPDATE t SET u = u - 1 WHERE id >= 2")],
      check },
    "a WITHOUT ROWID target": {
      steps: ["CREATE TABLE t(id INTEGER PRIMARY KEY, up REFERENCES t ON DELETE CASCADE, u UNIQUE) WITHOUT ROWID",
        "INSERT INTO t VALUES(1, NULL, 1)", "INSERT INTO t VALUES(2, 1, 2)", ...fire("UPDATE t SET u = 1 WHERE id = 2")],
      check },
    "a new rowid": { steps: [table, "INSERT INTO t VALUES(1, NULL, 1)", "INSERT INTO t VALUES(2, 1, 2)", ...fire("UPDATE t SET id = 1 WHERE id = 2")],
      check },
    "a target whose new key has no parent": {
      steps: [parent, "CREATE TABLE t(id INTEGER PRIMARY KEY, up REFERENCES t ON DELETE CASCADE, u UNIQUE, q REFERENCES p)",
        "INSERT INTO p VALUES(5)", "INSERT INTO t VALUES(1, NULL, 1, 5)", "INSERT INTO t VALUES(2, 1, 2, 5)",
        ...fire("UPDATE t SET u = 1, q = 99 WHERE id = 2")],
      check, native: ["ok", "ok", "ok", "ok", "ok", "ok", "ok", "ok", "ok", "ok"] },
    "a target with a RESTRICT child": {
      steps: [table, "CREATE TABLE k(x REFERENCES t(id) ON UPDATE RESTRICT)", "INSERT INTO t VALUES(1, NULL, 1)",
        "INSERT INTO t VALUES(2, 1, 2)", ...fire("UPDATE t SET u = 1, id = 5 WHERE id = 2")],
      check },
  };
  for (const [name, sequence] of Object.entries(cases)) compare(name, sequence);
});

test("children match their parent as SQLite compares them", () => {
  // A write looks its parent up with the parent's affinity and collation, a
  // parent counts its children as `parent = child` (both NUMERIC when either
  // column is), and an action matches `old.parent = child` with the child's
  // affinity and the parent's collation.
  const pairs: [string, string, string, string][] = [
    ["TEXT", "INTEGER", "1", "' 1'"],
    ["TEXT", "INTEGER", "1", "'1'"],
    ["TEXT", "INTEGER", "1", "'1.0'"],
    ["INTEGER", "TEXT", "'01'", "1"],
    ["", "INTEGER", "1", "' 1'"],
    ["INTEGER", "", "'1'", "1"],
    ["REAL", "TEXT", "'1'", "1.0"],
    ["TEXT", "TEXT COLLATE NOCASE", "'A'", "'a'"],
    ["TEXT COLLATE NOCASE", "TEXT", "'A'", "'a'"],
    ["TEXT COLLATE RTRIM", "TEXT", "'A'", "'A '"],
  ];
  for (const [childType, parentType, parentValue, childValue] of pairs) {
    const setup = (action: string) => [`CREATE TABLE p(k ${parentType} UNIQUE)`, `CREATE TABLE c(x ${childType} REFERENCES p(k) ${action}, z)`,
      `INSERT INTO p VALUES(${parentValue})`, `INSERT INTO c VALUES(${childValue}, 0)`];
    const name = `${childType || "untyped"} ${childValue} to ${parentType || "untyped"} ${parentValue}`;
    compare(`${name}: check and NO ACTION`, {
      setup: setup(""),
      steps: ["PRAGMA foreign_key_check", "BEGIN", "PRAGMA defer_foreign_keys = ON", "DELETE FROM p", "ROLLBACK", "DELETE FROM p",
        "DELETE FROM c", `INSERT INTO c VALUES(${childValue}, 1)`],
      check: both,
    });
    for (const action of ["ON DELETE CASCADE", "ON DELETE SET NULL", "ON DELETE RESTRICT", "ON UPDATE CASCADE"]) {
      compare(`${name}: ${action}`, {
        setup: setup(action),
        steps: ["BEGIN", "PRAGMA defer_foreign_keys = ON", action.includes("UPDATE") ? "UPDATE p SET k = 'zz'" : "DELETE FROM p",
          "SELECT * FROM c", "ROLLBACK", action.includes("UPDATE") ? "UPDATE p SET k = 'zz'" : "DELETE FROM p"],
        check: both,
      });
    }
  }
});

test("actions run for the newest key that references the table first", () => {
  compare("two keys of one child", {
    steps: [parent, "CREATE TABLE c(y REFERENCES p ON DELETE SET NULL, z REFERENCES p ON DELETE SET NULL)", "CREATE TABLE log(m)",
      "CREATE TRIGGER ty AFTER UPDATE OF y ON c BEGIN INSERT INTO log VALUES('y'); END",
      "CREATE TRIGGER tz AFTER UPDATE OF z ON c BEGIN INSERT INTO log VALUES('z'); END",
      "CREATE TABLE d(w REFERENCES p ON DELETE SET NULL)", "CREATE TRIGGER tw AFTER UPDATE ON d BEGIN INSERT INTO log VALUES('w'); END",
      "INSERT INTO p VALUES(1)", "INSERT INTO c VALUES(1, 1)", "INSERT INTO d VALUES(1)", "DELETE FROM p"],
    check: ["SELECT rowid, m FROM log"],
  });
});

test("a database opened or replayed with violations writes as SQLite does", () => {
  const setup = ["PRAGMA foreign_keys = OFF", ...orphans, "PRAGMA foreign_keys = ON"];
  const steps = ["INSERT INTO o VALUES(1)", "UPDATE c SET z = z + 1", "INSERT INTO c VALUES(7, 0)", "DELETE FROM c WHERE z = 1"];
  const native = new DatabaseSync(":memory:", { enableForeignKeyConstraints: false });
  for (const step of setup) native.exec(step);
  const expected = steps.map((step) => nativeStep(native, step));
  const state = nativeStep(native, "SELECT * FROM c");
  native.close();
  assert.deepEqual(expected, ["ok", "ok", failed, "ok"]);
  for (const [engineName, engine] of [["js", js], ["wasm", wasm]] as const) {
    const db = engine.database_open();
    for (const step of setup) rows(engine.database_exec(db, step, "[]", false));
    const restored = engine.database_open();
    assert.equal(engine.database_restore(restored, engine.database_dump(db)), "{}", `${engineName}: restore`);
    const mirror = engine.database_clone(db);
    assert.equal(engine.database_ack_delta(db, engine.database_serial(db)), "{}");
    for (const target of [db, restored]) {
      const got = steps.map((step) => attempt(() => (rows(engine.database_exec(target, step, "[]", false)), "ok")));
      assert.deepEqual(got, expected, engineName);
      assert.equal(json(rows(engine.database_query_values(target, "SELECT * FROM c", "[]"))), state, engineName);
    }
    assert.equal(engine.database_apply_delta(mirror, engine.database_delta(db, false)), "{}", `${engineName}: delta`);
    assert.equal(json(rows(engine.database_query_values(mirror, "SELECT * FROM c", "[]"))), state, `${engineName}: replayed`);
  }
});
