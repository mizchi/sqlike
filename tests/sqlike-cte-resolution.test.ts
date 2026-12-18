import { test } from "node:test";
import assert from "node:assert/strict";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { compareSixQueries, sixPaths } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";

const message = (pattern: RegExp) => (error: unknown) =>
  error instanceof Error && pattern.test(error.message);
const escape = (text: string) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

const schema = [
  "CREATE TABLE t(a INTEGER PRIMARY KEY, b INTEGER)",
  "CREATE TABLE u(x INTEGER)",
  "CREATE TABLE d(v INTEGER)",
];
const seed = [
  "INSERT INTO t VALUES(1,10),(2,20),(3,30)",
  "INSERT INTO u VALUES(1),(2),(3)",
  "INSERT INTO d VALUES(7)",
];

async function pinnedAgree(sql: string[], expectError: boolean) {
  const native = new NodeDatabase(":memory:");
  const sqlite = await sqlite3InitModule();
  const official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  const errors: string[] = [];
  try {
    for (const s of [...schema, ...seed]) {
      native.raw.exec(s);
      official.raw.exec(s);
    }
    for (const q of sql) {
      if (!expectError) {
        assert.deepEqual(official.values(q), nativeValues(native, q), q);
        continue;
      }
      let expected = "";
      try {
        native.raw.exec(q);
      } catch (error) {
        expected = (error as Error).message;
      }
      assert.notEqual(expected, "", q);
      assert.throws(() => official.raw.exec(q), message(new RegExp(escape(expected))), q);
      errors.push(expected);
    }
  } finally {
    native.close();
    official.raw.close();
  }
  return errors;
}

// Forward references, recursion without RECURSIVE, unused CTEs, shadowing,
// recursive seeds of several arms and LIMIT/OFFSET subqueries over CTEs.
const queries = [
  "WITH c AS (SELECT * FROM e), e AS (SELECT 1 AS v) SELECT * FROM c",
  "WITH c AS (SELECT 1 AS v), e AS (SELECT * FROM f), f AS (SELECT v+1 AS v FROM c) SELECT * FROM e",
  "WITH c AS (SELECT * FROM d), d AS (SELECT a AS v FROM t) SELECT count(*) FROM c",
  "WITH k AS (SELECT 1 AS v) SELECT (WITH b AS (SELECT * FROM c), c AS (SELECT v FROM k) SELECT * FROM b)",
  "WITH e AS (WITH c AS (SELECT 2 AS v) SELECT * FROM c), c AS (SELECT * FROM e) SELECT * FROM c",
  "WITH b AS (SELECT * FROM b) SELECT 1",
  "WITH b AS (SELECT * FROM c), c AS (SELECT * FROM b) SELECT a FROM t ORDER BY a",
  "WITH c AS (SELECT abs(-9223372036854775808)) SELECT 1",
  "WITH c AS (SELECT nocol) SELECT 2",
  "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c",
  "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c AS x, c AS y WHERE x.n=y.n ORDER BY 1",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3 UNION ALL SELECT n+10 FROM c WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 INTERSECT SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT 1 UNION SELECT n+1 FROM c WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM t JOIN c ON t.a=c.n WHERE n<3) SELECT * FROM c",
  // LIMIT, then OFFSET, are computed before the seed; LIMIT 0 stops there.
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT abs(-9223372036854775808) UNION ALL SELECT n+1 FROM c WHERE n<3 LIMIT 0) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT abs(-9223372036854775808) UNION ALL SELECT n+1 FROM c WHERE n<3 LIMIT 0 OFFSET 'x') SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT n+1 FROM c WHERE n<3 LIMIT 3 OFFSET 1) SELECT * FROM c",
  "WITH c AS (SELECT 2 AS v) SELECT x FROM u ORDER BY x LIMIT (SELECT v FROM c)",
  "WITH c AS (SELECT 1 AS v), e AS (SELECT v FROM c) SELECT x FROM u ORDER BY x LIMIT 1 OFFSET (SELECT v FROM e)",
  "SELECT a,(WITH c AS (SELECT a AS v) SELECT v FROM c LIMIT (SELECT 1)) FROM t ORDER BY a",
  "SELECT a,(WITH c AS (SELECT 2 AS v), e AS (SELECT a AS w) SELECT w FROM e LIMIT (SELECT v FROM c)) FROM t ORDER BY a",
  "SELECT a,(SELECT x FROM u ORDER BY x LIMIT (SELECT count(*) FROM t AS z WHERE z.a<2)) FROM t ORDER BY a",
  "SELECT a FROM t WHERE a=(SELECT x FROM u WHERE x=t.a LIMIT 1 OFFSET (SELECT 0)) ORDER BY a",
  "SELECT x FROM u ORDER BY x LIMIT true",
  // A recursive body's own WITH is seen by the seed, the recursive arms,
  // LIMIT and OFFSET, ahead of a table of the same name (d holds 7).
  "WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT 2) SELECT v FROM d UNION ALL SELECT n+v FROM c, d WHERE n<7) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT 5) SELECT 1 UNION ALL SELECT n+(SELECT v FROM d) FROM c WHERE n<12) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT 3) SELECT 1 UNION ALL SELECT n+v FROM c JOIN d ON d.v>0 WHERE n<9) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT 1), w(v) AS (SELECT v+1 FROM d) SELECT v FROM w UNION ALL SELECT n+v FROM c, w WHERE n<7) SELECT * FROM c",
  "WITH e(x) AS (SELECT 3), c(n) AS (WITH d(v) AS (SELECT x FROM e) SELECT 1 UNION ALL SELECT n+v FROM c, d WHERE n<9) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT 1) SELECT v FROM d UNION SELECT n+v FROM c, d WHERE n<3 UNION SELECT n*10 FROM c, d WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH RECURSIVE k(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM k WHERE i<2) SELECT 1 UNION ALL SELECT n+i FROM c, k WHERE n<4) SELECT * FROM c ORDER BY n",
  "WITH RECURSIVE c(n) AS (WITH c(n) AS (SELECT 5) SELECT n FROM c UNION ALL SELECT n+1 FROM c WHERE n<7) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT 2) SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<9 LIMIT (SELECT v FROM d)) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT 2) SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<9 LIMIT 3 OFFSET (SELECT v FROM d)) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT 2) SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<9 LIMIT (WITH d(v) AS (SELECT 4) SELECT v FROM d)) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT abs(-9223372036854775808)) SELECT v FROM d UNION ALL SELECT n+1 FROM c WHERE n<3 LIMIT 0) SELECT * FROM c",
  // LIMIT reads only its own CTEs, and those they read, before it stops.
  "WITH RECURSIVE c(n) AS (WITH stop(v) AS (VALUES(0)), bad(v) AS (SELECT abs(-9223372036854775808)) SELECT v FROM bad UNION ALL SELECT n+1 FROM c WHERE n<3 LIMIT (SELECT v FROM stop)) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH stop(v) AS (SELECT w FROM z), z(w) AS (VALUES(0)), bad(v) AS (SELECT abs(-9223372036854775808)) SELECT v FROM bad UNION ALL SELECT n+1 FROM c WHERE n<3 LIMIT (SELECT v FROM stop) OFFSET (SELECT v FROM bad)) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH stop(v) AS (VALUES(5)), bad(v) AS (SELECT abs(-9223372036854775808)), ok(v) AS (SELECT 1) SELECT v FROM ok UNION ALL SELECT n+1 FROM c WHERE n<3 LIMIT (SELECT v FROM stop)) SELECT * FROM c",
  "SELECT * FROM (WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT 3) SELECT 1 UNION ALL SELECT n+v FROM c, d WHERE n<9) SELECT * FROM c)",
  "SELECT x,(WITH RECURSIVE c(n) AS (WITH d(v) AS (SELECT x) SELECT v FROM d UNION ALL SELECT n+v FROM c, d WHERE n<9) SELECT max(n) FROM c) FROM u ORDER BY x",
];

const errors = [
  "SELECT a,(SELECT x FROM u LIMIT a) FROM t",
  "SELECT a,(SELECT x FROM u LIMIT 1 OFFSET a) FROM t",
  "SELECT a,(SELECT x FROM u ORDER BY x LIMIT t.a) FROM t",
  "SELECT a,(SELECT count(*) FROM (SELECT x FROM u LIMIT a)) FROM t",
  "SELECT a FROM t WHERE a IN (SELECT x FROM u LIMIT a)",
  "SELECT a FROM t WHERE EXISTS (SELECT 1 FROM u LIMIT a-1)",
  "SELECT a,(SELECT x FROM u LIMIT (SELECT a)) FROM t",
  "SELECT a,(SELECT x FROM u LIMIT (SELECT b FROM t AS z WHERE z.a=t.a)) FROM t",
  "SELECT a,(SELECT x FROM u LIMIT 1 OFFSET (SELECT max(a) FROM t AS q WHERE q.a<t.a)) FROM t",
  "SELECT a,(WITH c AS (SELECT a AS v) SELECT x FROM u LIMIT (SELECT v FROM c)) FROM t",
  "SELECT x FROM u LIMIT x",
  "SELECT x AS y FROM u LIMIT y",
  "SELECT x FROM u ORDER BY x LIMIT 2 OFFSET x",
  "SELECT x FROM u LIMIT rowid",
  "UPDATE t SET b=(SELECT x FROM u LIMIT a)",
  "DELETE FROM t WHERE b=(SELECT x FROM u LIMIT 1 OFFSET a)",
  "INSERT INTO t(b) SELECT (SELECT x FROM u LIMIT a) FROM t",
  "WITH c AS (SELECT * FROM c) SELECT * FROM c",
  "WITH t AS (SELECT * FROM t) SELECT * FROM t",
  "WITH u AS (SELECT x*10 AS x FROM u) SELECT * FROM u",
  "WITH c AS (SELECT * FROM e), e AS (SELECT * FROM c) SELECT * FROM c",
  "WITH c AS (SELECT * FROM e), e AS (SELECT * FROM c) SELECT * FROM e",
  "WITH c AS (SELECT (SELECT count(*) FROM c)) SELECT * FROM c",
  "WITH e AS (SELECT * FROM g) SELECT * FROM e",
  "WITH c AS (SELECT 1), c AS (SELECT 2) SELECT * FROM c",
  "WITH c AS (SELECT 1), C AS (SELECT 2) SELECT 3",
  "WITH k AS (SELECT 1 AS v) SELECT (WITH c AS (SELECT v+1 AS v FROM c) SELECT v FROM c) FROM k",
  "WITH RECURSIVE c AS (SELECT * FROM c) SELECT * FROM c",
  "WITH c(n) AS (SELECT 1 UNION ALL SELECT (SELECT max(n) FROM c) LIMIT 3) SELECT * FROM c",
  "WITH c(n) AS (SELECT n FROM c UNION ALL SELECT 1) SELECT * FROM c",
  "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n IN (SELECT n FROM c) LIMIT 3) SELECT * FROM c",
  "WITH k AS (SELECT nocol FROM t), b AS (SELECT * FROM b) SELECT * FROM k, b",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3 UNION ALL SELECT 7) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION SELECT n+1 FROM c WHERE n<3 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT x.n+1 FROM c AS x, c AS y WHERE x.n<3) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 INTERSECT SELECT n FROM c) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM (SELECT n FROM c) WHERE n<3) SELECT * FROM c",
  // SQLite names the first cycle it meets: the compound arms from the last to
  // the first, FROM subqueries where they stand, ON after WHERE, ORDER BY
  // before LIMIT.
  ...[
    "SELECT * FROM c UNION ALL SELECT * FROM a",
    "SELECT 1 FROM c UNION ALL SELECT 2 LIMIT (SELECT 1 FROM a)",
    "SELECT 1 ORDER BY (SELECT 1 FROM c) LIMIT (SELECT 1 FROM a)",
    "SELECT * FROM a JOIN (SELECT * FROM c)",
    "SELECT (SELECT 1 FROM c) FROM (SELECT 1) JOIN (SELECT 1) ON (SELECT 1 FROM a)",
    "SELECT 1 FROM (SELECT 1) JOIN (SELECT 1) ON (SELECT 1 FROM a) WHERE (SELECT 1 FROM c)",
    "SELECT 1 FROM (SELECT 1) JOIN (SELECT 1) ON (SELECT 1 FROM a) GROUP BY (SELECT 1 FROM c)",
  ].map((q) => `WITH a AS (SELECT * FROM b), b AS (SELECT * FROM a), c AS (SELECT * FROM d), d AS (SELECT * FROM c) ${q}`),
  "WITH a AS (SELECT * FROM b), b AS (SELECT 1 FROM c UNION ALL SELECT 1 FROM a), c AS (SELECT * FROM b) SELECT * FROM a",
  "WITH RECURSIVE c(n) AS (WITH stop(v) AS (VALUES(1)), bad(v) AS (SELECT abs(-9223372036854775808)) SELECT v FROM bad UNION ALL SELECT n+1 FROM c WHERE n<3 LIMIT (SELECT v FROM stop)) SELECT * FROM c",
  "WITH RECURSIVE c(n) AS (WITH stop(v) AS (SELECT w FROM z), z(w) AS (VALUES(2)), bad(v) AS (SELECT abs(-9223372036854775808)) SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3 LIMIT (SELECT v FROM stop) OFFSET (SELECT 1 FROM bad)) SELECT * FROM c",
];

test("CTE forward references, unused CTEs, implicit recursion and LIMIT scopes match native SQLite on six paths", async () => {
  await pinnedAgree(queries, false);
  await compareSixQueries(queries, schema, seed);
});

test("self references, cycles, duplicates and LIMIT/OFFSET outer columns fail with SQLite's message before any write", async () => {
  const expected = await pinnedAgree(errors, true);
  const native = new NodeDatabase(":memory:");
  const db = new MoonDatabase();
  try {
    for (const s of [...schema, ...seed]) {
      native.raw.exec(s);
      db.run(s);
    }
    for (const [i, sql] of errors.entries())
      assert.throws(() => db.run(sql), message(new RegExp(`^${escape(expected[i]!)}$`)), sql);
    for (const table of ["t", "u", "d"]) {
      const read = `SELECT * FROM ${table} ORDER BY 1`;
      assert.deepEqual(db.values(read), nativeValues(native, read), table);
    }
  } finally {
    db.close();
    native.close();
  }
  // Catalogs reject the same statements when they are built.
  for (const sql of ["UPDATE t SET b=(SELECT x FROM u LIMIT a)", errors[17]!]) {
    await assert.rejects(
      sixPaths(schema, [{ name: "bad", sql, write: sql.startsWith("UPDATE") }]),
      message(/no such column: a|circular reference: c/),
      sql,
    );
  }
});
