import { test } from "node:test";
import assert from "node:assert/strict";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { buildCatalog } from "../scripts/aot-compiler.ts";
import { buildDefinedCatalog } from "../scripts/defined-compiler.ts";
import { openCompiled } from "../src/sqlike-runtime.ts";
import * as aot from "../_build/js/release/build/mizchi/sqlike/aot/aot.js";

// Named windows (WINDOW clause, OVER name, OVER (base …)) and EXCLUDE against
// SQLite, on plain SQL, portable AOT and binary defined builds (JS / Wasm).
// Named windows resolve while parsing; EXCLUDE is kept in the frame kind.
const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY,g TEXT,v INTEGER)",
  "CREATE VIEW running AS SELECT id,sum(v) OVER w AS s FROM t WINDOW w AS (PARTITION BY g ORDER BY id)",
];
const seed = [
  "INSERT INTO t VALUES(1,'a',10),(2,'a',20),(3,'a',20),(4,'b',30),(5,'b',NULL),(6,'b',30),(7,'c',-5)",
];

test("named windows match SQLite on six paths", async () => {
  await compareSixQueries(
    [
      "SELECT id,sum(v) OVER w,count(*) OVER w FROM t WINDOW w AS (PARTITION BY g ORDER BY id) ORDER BY id",
      "SELECT id,sum(v) OVER (w ROWS 1 PRECEDING) FROM t WINDOW w AS (PARTITION BY g ORDER BY id) ORDER BY id",
      "SELECT id,sum(v) OVER (w ORDER BY id) FROM t WINDOW w AS (PARTITION BY g) ORDER BY id",
      "SELECT id,sum(v) OVER (w) FROM t WINDOW w AS (PARTITION BY g) ORDER BY id",
      "SELECT id,sum(v) OVER w FROM t WINDOW w AS (ORDER BY id ROWS 1 PRECEDING) ORDER BY id",
      "SELECT id,sum(v) OVER W FROM t WINDOW w AS () ORDER BY id",
      "SELECT id,sum(v) OVER w2,max(v) OVER (w2 ROWS UNBOUNDED PRECEDING) FROM t WINDOW w1 AS (PARTITION BY g), w2 AS (w1 ORDER BY id) ORDER BY id",
      "SELECT id,sum(v) OVER (x ROWS 1 PRECEDING) FROM t WINDOW w AS (PARTITION BY g), x AS (w ORDER BY id) ORDER BY id",
      "SELECT id,count(*) FILTER (WHERE v>10) OVER w,row_number() OVER w,lag(v) OVER w FROM t WINDOW w AS (ORDER BY id) ORDER BY id",
      "SELECT id,rank() OVER w,dense_rank() OVER w FROM t WINDOW w AS (ORDER BY v ROWS 1 PRECEDING) ORDER BY id",
      "SELECT id,row_number() OVER w FROM t WINDOW w AS (ORDER BY id DESC) ORDER BY sum(v) OVER w,id",
      "SELECT g,sum(sum(v)) OVER w FROM t GROUP BY g HAVING count(*)>0 WINDOW w AS (ORDER BY g) ORDER BY g",
      "SELECT DISTINCT g,count(*) OVER w FROM t WINDOW w AS (PARTITION BY g) ORDER BY g",
      "SELECT id FROM t WINDOW w AS (ORDER BY nope), w AS (ORDER BY v) ORDER BY id",
      "SELECT * FROM (SELECT id,sum(v) OVER w AS s FROM t WINDOW w AS (ORDER BY id)) WHERE s>30 ORDER BY id",
      "WITH c AS (SELECT id,rank() OVER w AS r FROM t WINDOW w AS (ORDER BY v DESC)) SELECT id,r,(SELECT max(v) OVER w FROM t WINDOW w AS (ORDER BY id) LIMIT 1) FROM c ORDER BY id",
      "SELECT id,sum(v) OVER w FROM t WHERE id IN (SELECT id FROM t WINDOW w AS (ORDER BY id)) WINDOW w AS (ORDER BY id) ORDER BY id",
      "SELECT a.id,sum(a.v) OVER w FROM t AS window JOIN t AS a USING(id) WINDOW w AS (ORDER BY a.id) ORDER BY a.id",
      "SELECT window.id FROM t window WHERE window.id<3 ORDER BY 1",
      "SELECT id,rank() OVER w FROM t WINDOW w AS (ORDER BY id) UNION ALL SELECT id,row_number() OVER w FROM t WINDOW w AS (ORDER BY v,id) ORDER BY 1,2",
      "SELECT * FROM running ORDER BY id",
    ],
    schema,
    seed,
  );
});

test("EXCLUDE matches SQLite for ROWS, RANGE and GROUPS frames on six paths", async () => {
  const all = "BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING";
  await compareSixQueries(
    [
      `SELECT id,sum(v) OVER (ORDER BY v ROWS ${all} EXCLUDE CURRENT ROW),sum(v) OVER (ORDER BY v ROWS ${all} EXCLUDE GROUP),sum(v) OVER (ORDER BY v ROWS ${all} EXCLUDE TIES),sum(v) OVER (ORDER BY v ROWS ${all} EXCLUDE NO OTHERS) FROM t ORDER BY id`,
      "SELECT id,sum(v) OVER (ORDER BY v RANGE BETWEEN 10 PRECEDING AND 10 FOLLOWING EXCLUDE TIES),count(*) OVER (ORDER BY v RANGE BETWEEN 10 PRECEDING AND 10 FOLLOWING EXCLUDE GROUP) FROM t ORDER BY id",
      "SELECT id,count(*) OVER (ORDER BY v GROUPS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE GROUP),min(v) OVER (ORDER BY v GROUPS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE TIES) FROM t ORDER BY id",
      `SELECT id,count(*) OVER (ROWS ${all} EXCLUDE TIES),count(*) OVER (ROWS ${all} EXCLUDE GROUP),count(*) OVER (ROWS ${all} EXCLUDE CURRENT ROW) FROM t ORDER BY id`,
      "SELECT id,sum(v) OVER (PARTITION BY g ORDER BY id ROWS CURRENT ROW EXCLUDE CURRENT ROW),total(v) OVER (PARTITION BY g ORDER BY id ROWS CURRENT ROW EXCLUDE GROUP) FROM t ORDER BY id",
      `SELECT id,first_value(id) OVER (ORDER BY v,id ROWS ${all} EXCLUDE CURRENT ROW),last_value(id) OVER (ORDER BY v,id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW),nth_value(id,2) OVER (ORDER BY v,id ROWS ${all} EXCLUDE CURRENT ROW) FROM t ORDER BY id`,
      "SELECT id,row_number() OVER (ORDER BY v,id ROWS UNBOUNDED PRECEDING EXCLUDE CURRENT ROW),rank() OVER (ORDER BY v ROWS UNBOUNDED PRECEDING EXCLUDE GROUP),lag(id) OVER (ORDER BY v,id ROWS UNBOUNDED PRECEDING EXCLUDE CURRENT ROW) FROM t ORDER BY id",
      "SELECT id,count(*) FILTER (WHERE v>10) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW) FROM t ORDER BY id",
      "SELECT id,max(v) OVER (ORDER BY v DESC NULLS FIRST GROUPS BETWEEN CURRENT ROW AND 1 FOLLOWING EXCLUDE TIES),min(v) OVER (ORDER BY v RANGE BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING EXCLUDE GROUP) FROM t ORDER BY id",
      "SELECT id,avg(v) OVER (PARTITION BY g RANGE UNBOUNDED PRECEDING EXCLUDE TIES),total(v) OVER (ORDER BY g RANGE UNBOUNDED PRECEDING EXCLUDE CURRENT ROW) FROM t ORDER BY id",
      "SELECT id,count(v) OVER (PARTITION BY g GROUPS BETWEEN CURRENT ROW AND CURRENT ROW EXCLUDE TIES),sum(v) OVER (PARTITION BY g ORDER BY v RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE TIES) FROM t ORDER BY id",
      "SELECT id,sum(v) OVER (w ROWS UNBOUNDED PRECEDING EXCLUDE CURRENT ROW),sum(v) OVER x FROM t WINDOW w AS (ORDER BY id), x AS (ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE GROUP) ORDER BY id",
      "SELECT g,sum(sum(v)) OVER (ORDER BY g ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW) FROM t GROUP BY g ORDER BY g",
      "SELECT exclude FROM (SELECT 1 AS exclude)",
      // A RANGE offset may be any non-negative number; ROWS and GROUPS
      // offsets are integers after integer affinity.
      "SELECT id,count(*) OVER (ORDER BY v RANGE BETWEEN 0.5 PRECEDING AND 2.5 FOLLOWING),sum(v) OVER (ORDER BY v DESC RANGE BETWEEN 10.5 PRECEDING AND 0.25 FOLLOWING EXCLUDE TIES) FROM t ORDER BY id",
      "SELECT id,sum(v) OVER (ORDER BY v RANGE '10' PRECEDING),sum(v) OVER (ORDER BY id ROWS BETWEEN '1' PRECEDING AND 1.0 FOLLOWING),count(*) OVER (ORDER BY v GROUPS 2.0 PRECEDING) FROM t ORDER BY id",
      "SELECT id,count(*) OVER (ORDER BY id ROWS BETWEEN 5000000000 PRECEDING AND 5000000000 FOLLOWING) FROM t ORDER BY id",
    ],
    schema,
    seed,
  );
});

const message = (pattern: RegExp) => (error: unknown) =>
  error instanceof Error && pattern.test(error.message);

// Both engines reject these with the same message.
const sameErrors: [string, RegExp][] = [
  ["SELECT id,sum(v) OVER (w ORDER BY id) FROM t WINDOW w AS (PARTITION BY g ORDER BY v)", /^cannot override ORDER BY clause of window: w$/],
  ["SELECT id,sum(v) OVER (w PARTITION BY id) FROM t WINDOW w AS (ORDER BY v)", /^cannot override PARTITION clause of window: w$/],
  ["SELECT id,sum(v) OVER (w) FROM t WINDOW w AS (ORDER BY id ROWS 1 PRECEDING)", /^cannot override frame specification of window: w$/],
  ["SELECT id,sum(v) OVER (w ROWS 2 PRECEDING) FROM t WINDOW w AS (ORDER BY id RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)", /^cannot override frame specification of window: w$/],
  ["SELECT id,sum(v) OVER x FROM t WINDOW w AS (ORDER BY id)", /^no such window: x$/],
  ["SELECT id,sum(v) OVER w FROM t", /^no such window: w$/],
  ["SELECT id,(SELECT sum(v) OVER w FROM t AS i LIMIT 1) FROM t WINDOW w AS (ORDER BY id)", /^no such window: w$/],
  ["SELECT id,sum(v) OVER w FROM t WINDOW w AS (ORDER BY nope)", /^no such column: nope$/],
  // The override rules apply to a WINDOW entry even when nothing uses it.
  ["SELECT id FROM t WINDOW w AS (ORDER BY id), x AS (w PARTITION BY g)", /^cannot override PARTITION clause of window: w$/],
  ["SELECT id FROM t WINDOW w AS (PARTITION BY g ORDER BY id), x AS (w ORDER BY v)", /^cannot override ORDER BY clause of window: w$/],
  ["SELECT id FROM t WINDOW w AS (PARTITION BY g ROWS 1 PRECEDING), x AS (w ORDER BY id)", /^cannot override frame specification of window: w$/],
  ["SELECT id,sum(v) OVER (x) FROM t WINDOW w AS (PARTITION BY g), x AS (w ORDER BY id ROWS 1 PRECEDING)", /^cannot override frame specification of window: x$/],
  // A frame may not end before it starts by bound kind, used or not.
  ["SELECT id FROM t WINDOW w AS (ROWS 1 FOLLOWING EXCLUDE TIES)", /^unsupported frame specification$/],
  ["SELECT id FROM t WINDOW w AS (ROWS BETWEEN CURRENT ROW AND 1 PRECEDING)", /^unsupported frame specification$/],
  ["SELECT id,count(*) OVER (ROWS BETWEEN 1 FOLLOWING AND CURRENT ROW) FROM t WHERE 0", /^unsupported frame specification$/],
  ["SELECT id,count(*) OVER (ORDER BY id GROUPS BETWEEN 1 FOLLOWING AND 2 PRECEDING) FROM t", /^unsupported frame specification$/],
  // A RANGE offset needs exactly one ORDER BY term wherever it is used, even
  // for a built-in function that replaces the frame and on no rows.
  ["SELECT id,count(*) OVER (RANGE 1 PRECEDING) FROM t WHERE 0", /^RANGE with offset PRECEDING\/FOLLOWING requires one ORDER BY expression$/],
  ["SELECT id,row_number() OVER (ORDER BY id,v RANGE BETWEEN CURRENT ROW AND 1 FOLLOWING) FROM t", /^RANGE with offset PRECEDING\/FOLLOWING requires one ORDER BY expression$/],
  ["SELECT id,sum(v) OVER w FROM t WINDOW w AS (RANGE BETWEEN UNBOUNDED PRECEDING AND 1 FOLLOWING)", /^RANGE with offset PRECEDING\/FOLLOWING requires one ORDER BY expression$/],
];

// SQLite rejects these too, with other wording.
const otherErrors = [
  "SELECT id,sum(v) OVER (ORDER BY id EXCLUDE CURRENT ROW) FROM t",
  "SELECT id,sum(v) OVER (w EXCLUDE CURRENT ROW) FROM t WINDOW w AS (ORDER BY id)",
  "SELECT id,sum(v) OVER (ORDER BY v ROWS 1 PRECEDING EXCLUDE CURRENT) FROM t",
  "SELECT * FROM t WHERE sum(v) OVER w>0 WINDOW w AS ()",
  "SELECT g FROM t GROUP BY g HAVING sum(v) OVER w>0 WINDOW w AS ()",
  "UPDATE t SET v=sum(v) OVER w",
  "SELECT id FROM t ORDER BY id WINDOW w AS (ORDER BY id)",
  "SELECT id FROM t WINDOW w AS (ROWS UNBOUNDED FOLLOWING)",
  "SELECT id FROM t WINDOW w AS (ROWS BETWEEN CURRENT ROW AND UNBOUNDED PRECEDING)",
];

// SQLite accepts these; SQLike rejects them explicitly. SQLite matches quoted
// names as written and silently drops a base window that is not earlier.
const explicit: [string, RegExp][] = [
  ['SELECT sum(v) OVER "w" FROM t WINDOW "w" AS (ORDER BY id)', /^unsupported quoted window name: w$/],
  ['SELECT sum(v) OVER ("w" ROWS 1 PRECEDING) FROM t WINDOW "w" AS (ORDER BY id)', /^unsupported quoted window name: w$/],
  ["SELECT sum(v) OVER w FROM t WINDOW w AS (ORDER BY id), w AS (ORDER BY v)", /^unsupported duplicate WINDOW name: w$/],
  ["SELECT sum(v) OVER x FROM t WINDOW w AS (ORDER BY id), w AS (ORDER BY v), x AS (w ROWS 1 PRECEDING)", /^unsupported duplicate WINDOW name: w$/],
  ["SELECT sum(v) OVER w1 FROM t WINDOW w1 AS (w2 ORDER BY id), w2 AS (PARTITION BY g)", /^unsupported WINDOW base that is not an earlier window: w2$/],
  ["SELECT sum(v) OVER w1 FROM t WINDOW w1 AS (w1 ORDER BY id)", /^unsupported WINDOW base that is not an earlier window: w1$/],
  ["SELECT sum(v) OVER w1 FROM t WINDOW w1 AS (nope ORDER BY id)", /^unsupported WINDOW base that is not an earlier window: nope$/],
];

test("named window and EXCLUDE errors match SQLite or are explicit", async () => {
  const cases: [string, RegExp | null, boolean][] = [
    ...sameErrors.map(([sql, re]): [string, RegExp, boolean] => [sql, re, true]),
    ...otherErrors.map((sql): [string, null, boolean] => [sql, null, true]),
    ...explicit.map(([sql, re]): [string, RegExp, boolean] => [sql, re, false]),
  ];
  for (const [sql, expected, nativeFails] of cases) {
    const native = new NodeDatabase(":memory:"),
      moon = new MoonDatabase();
    try {
      for (const q of [...schema, ...seed]) {
        native.raw.exec(q);
        moon.run(q);
      }
      if (nativeFails) assert.throws(() => native.run(sql), expected ? message(expected) : Error, sql);
      else assert.doesNotThrow(() => native.run(sql), sql);
      assert.throws(() => moon.run(sql), expected ? message(expected) : Error, sql);
      assert.deepEqual(moon.values("SELECT * FROM t ORDER BY id"), nativeValues(native, "SELECT * FROM t ORDER BY id"), sql);
      assert.throws(() => buildCatalog({ schema, queries: [{ name: "q", sql }] }), sql);
      assert.throws(() => buildDefinedCatalog({ schema, queries: [{ name: "q", sql }] }), sql);
    } finally {
      native.close();
      moon.close();
    }
  }
});

// SQLite checks a frame offset when the first row reaches the window, so an
// empty input passes; the message names the bound and, for RANGE, a number.
test("frame offsets fail with SQLite's message when rows arrive", () => {
  const offsets = [
    "SELECT count(*) OVER (ORDER BY id ROWS -1 PRECEDING) FROM t",
    "SELECT count(*) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND -1 FOLLOWING) FROM t",
    "SELECT count(*) OVER (ORDER BY id ROWS 'a' PRECEDING) FROM t",
    "SELECT count(*) OVER (ORDER BY id ROWS 1.5 PRECEDING) FROM t",
    "SELECT count(*) OVER (ORDER BY id ROWS BETWEEN CURRENT ROW AND NULL FOLLOWING) FROM t",
    "SELECT count(*) OVER (ORDER BY v GROUPS 1.5 PRECEDING) FROM t",
    "SELECT count(*) OVER (ORDER BY v RANGE -1 PRECEDING) FROM t",
    "SELECT count(*) OVER (ORDER BY v RANGE BETWEEN CURRENT ROW AND 'a' FOLLOWING) FROM t",
    "SELECT count(*) OVER (ORDER BY v RANGE BETWEEN NULL PRECEDING AND CURRENT ROW) FROM t",
  ];
  const native = new NodeDatabase(":memory:"),
    moon = new MoonDatabase();
  try {
    for (const q of [...schema, ...seed]) {
      native.raw.exec(q);
      moon.run(q);
    }
    for (const sql of offsets) {
      let expected = "";
      try {
        native.run(sql);
      } catch (error) {
        expected = (error as Error).message;
      }
      assert.match(expected, /^frame (starting|ending) offset must be a non-negative (integer|number)$/, sql);
      assert.throws(() => moon.run(sql), message(new RegExp(`^${expected}$`)), sql);
      const empty = `${sql} WHERE 0`;
      assert.deepEqual(moon.values(empty), nativeValues(native, empty), empty);
    }
  } finally {
    native.close();
    moon.close();
  }
});

test("a reader rejects a frame kind it does not know instead of ignoring EXCLUDE", async () => {
  const catalog = {
    schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY,v INTEGER)"],
    queries: [
      { name: "seed", sql: "INSERT INTO t VALUES(1,10),(2,20),(3,30)" },
      { name: "q", sql: "SELECT id,sum(v) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW) FROM t ORDER BY id" },
    ],
  };
  const { artifact } = buildCatalog(catalog);
  assert.ok(artifact.includes('"rows exclude current row"'));
  const db = openCompiled(aot as any, artifact);
  await db.execute("seed");
  assert.deepEqual((await db.execute("q")).rows, [[1n, 20n], [2n, 40n], [3n, 20n]]);
  // A reader without EXCLUDE knows only rows / range / groups.
  assert.throws(
    () => openCompiled(aot as any, artifact.replace('"rows exclude current row"', '"rows exclude others"')),
    message(/^unsupported SQL window frame: rows exclude others$/),
  );
});

test("a reader rejects decoded frame bounds that SQLite's grammar refuses", async () => {
  const catalog = {
    schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY,v INTEGER)"],
    queries: [
      { name: "seed", sql: "INSERT INTO t VALUES(1,10),(2,20),(3,30)" },
      { name: "q", sql: "SELECT id,sum(v) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM t ORDER BY id" },
    ],
  };
  const { artifact } = buildCatalog(catalog);
  const one = '["Literal",["Integer","1"]]';
  const bounds = `"start":["Preceding",${one}],"end":"Current"`;
  assert.equal(artifact.split(bounds).length, 2);
  const db = openCompiled(aot as any, artifact);
  await db.execute("seed");
  assert.deepEqual((await db.execute("q")).rows, [[1n, 10n], [2n, 30n], [3n, 50n]]);
  // The same frames the parser refuses (sqlite3WindowAlloc), plus the two
  // unbounded bounds the grammar cannot place at the other end.
  for (const invalid of [
    `"start":"Current","end":["Preceding",${one}]`,
    `"start":["Following",${one}],"end":"Current"`,
    `"start":["Following",${one}],"end":["Preceding",${one}]`,
    `"start":"UnboundedFollowing","end":"UnboundedFollowing"`,
    `"start":"UnboundedPreceding","end":"UnboundedPreceding"`,
  ]) {
    assert.throws(
      () => openCompiled(aot as any, artifact.replace(bounds, invalid)),
      message(/^unsupported frame specification$/),
      invalid,
    );
  }
  // An accepted order still opens after the same rewrite.
  const reordered = openCompiled(aot as any, artifact.replace(bounds, `"start":"Current","end":["Following",${one}]`));
  await reordered.execute("seed");
  assert.deepEqual((await reordered.execute("q")).rows, [[1n, 30n], [2n, 50n], [3n, 30n]]);
});
