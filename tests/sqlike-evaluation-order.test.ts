// What SQLite leaves unread: the operands, terms and rows it never evaluates,
// so that a malformed JSON value or an integer overflow there raises nothing.
// SQLike used to compute every operand of AND/OR, every WHERE term and every
// row, and so failed statements SQLite answers. Compared with native SQLite on
// plain SQL (JS / Wasm), portable AOT (JS / Wasm) and binary defined
// (JS / Wasm), and on 3.53.4 and 3.54.1.
//
// AND/OR as a value computes both operands, except that an integer literal
// that fits 32 bits or TRUE/FALSE settles it alone, and an operand holding a
// subquery is skipped when the other one settles it. As a condition (a WHERE
// term, CASE WHEN, HAVING, FILTER, ON, a trigger's WHEN, CHECK) it stops at
// the first operand that settles it. A WHERE term that reads no column of the
// FROM is tested once before the scan; a single table scanned without an
// index tests the other terms in clause order. Where SQLite's plan decides the
// order (a join, an index, a term holding a subquery), SQLike tests every
// term, which reads at least what SQLite reads.
//
// LIMIT and OFFSET are computed before any row is read; LIMIT 0 reads nothing.
// A scan whose rows SQLite outputs as it reads them (one table without an
// index, no ORDER BY but the rowid's or the WITHOUT ROWID key's, no DISTINCT,
// aggregate or window) stops at the LIMIT and skips the OFFSET rows without
// their result columns. Groups stop the same way in key order; every
// aggregate of a group is still computed before HAVING. A scalar subquery
// reads one row, and UNION ALL arms share LIMIT and OFFSET. A join, a FROM
// subquery, a view, a sorter, DISTINCT or a window reads every row.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";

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

// Queries, schema and seed rows, as `compareSixQueries` takes them.
type Group = [string[], string[], string[]];

// Row 2 holds malformed JSON and the smallest integer, whose abs() overflows.
const schema = ["CREATE TABLE g(id INTEGER PRIMARY KEY, body, n, k)", "CREATE TABLE e(id INTEGER PRIMARY KEY, body)"];
const seed = ["INSERT INTO g VALUES(1, '{\"a\":1}', 1, 'json'), (2, 'bad', -9223372036854775808, 'text')"];
const bad = "json('bad')";
const overflow = "abs(-9223372036854775808)";

const operands: Group = [
  [
    // A literal settles AND/OR alone, also nested; the other side is skipped.
    `SELECT ${bad} AND 0, 0 AND ${bad}, ${bad} OR 1, TRUE OR ${bad}, (${bad} AND 0) OR 0`,
    `SELECT ${bad} AND 2147483647 OR 1, ${bad} OR 0x7fffffff, (${bad} OR 1) AND 1`,
    // An operand holding a subquery is skipped when the other settles it.
    `SELECT (1 = 0) AND (SELECT ${bad}), (SELECT ${bad}) AND (1 = 0), (1 = 1) OR (SELECT ${bad})`,
    `SELECT (1 = 0) AND EXISTS (SELECT 1 WHERE ${bad}), (1 = 0) AND 1 IN (SELECT ${bad})`,
    `SELECT (SELECT 0) AND (SELECT ${bad}), (SELECT 1) AND 0.0, typeof((SELECT 1) AND 0.0)`,
    `SELECT n > 1 AND (SELECT json(body)) FROM g`,
    `UPDATE g SET k = k WHERE id = 3 RETURNING n > 1 AND (SELECT json(body))`,
    // A condition stops at the first operand that settles it.
    `SELECT CASE WHEN k = 'text' OR json(body) THEN 1 ELSE 2 END FROM g`,
    `SELECT CASE WHEN NULL AND json(body) THEN 1 ELSE 2 END FROM g`,
    `SELECT iif(k = 'json' AND json_valid(body) AND json(body) IS NOT NULL, 1, 0) FROM g`,
    `SELECT count(*) FILTER (WHERE k = 'json' AND json(body) IS NOT NULL) FROM g`,
    `SELECT k FROM g GROUP BY k HAVING k = 'json' AND json(max(body)) IS NOT NULL`,
    `SELECT id FROM g WHERE NOT (k = 'text' OR json(body) IS NULL)`,
    `SELECT id FROM g WHERE (k = 'text' OR json(body) IS NULL) IS FALSE`,
    `SELECT id FROM g WHERE (k = 'json' AND json(body) IS NOT NULL) IS NOT TRUE`,
    `SELECT id FROM g WHERE likely(k = 'json' AND json(body) IS NOT NULL)`,
  ],
  schema,
  seed,
];

const terms: Group = [
  [
    // One table without an index: the terms in clause order.
    `SELECT id FROM g WHERE k = 'json' AND json(body) IS NOT NULL`,
    `SELECT id FROM g WHERE k = 'json' AND ${overflow.replace("-9223372036854775808", "n")} > 0`,
    `SELECT count(*), sum(n) FROM g WHERE k = 'json' AND json(body) IS NOT NULL`,
    `SELECT id, (SELECT count(*) FROM g AS i WHERE i.k = 'x' AND json(i.body)) FROM g AS o`,
    // A term that reads no column of the FROM is tested once, first.
    `SELECT id FROM g WHERE json(body) AND 1 = 0`,
    `SELECT id FROM g WHERE json(body) AND 0`,
    `SELECT count(*) FROM e WHERE 0 AND ${overflow}`,
    // UPDATE and DELETE test their WHERE the same way.
    `UPDATE g SET k = k WHERE k = 'none' AND json(body) RETURNING id`,
    `DELETE FROM g WHERE k = 'none' AND json(body) RETURNING id`,
    `UPDATE g SET n = 2 WHERE k = 'json' AND json(body) IS NOT NULL RETURNING id, n`,
    // An outer join's ON keeps its literal operands.
    `SELECT a.id, b.id FROM g AS a LEFT JOIN g AS b ON a.id = b.id AND (b.n = 1 OR 1)`,
  ],
  schema,
  seed,
];

const rows: Group = [
  [
    // LIMIT stops the scan and OFFSET skips rows without their result columns,
    // in rowid order, or in key order on a WITHOUT ROWID table.
    `SELECT json(body) FROM g LIMIT 1`,
    `SELECT json(body) FROM g LIMIT 0`,
    `SELECT json(body) FROM g ORDER BY id DESC LIMIT 1 OFFSET 1`,
    `SELECT id, json(body) FROM g WHERE k = 'json' OR json(body) LIMIT 1`,
    `SELECT json(body) FROM w ORDER BY k LIMIT 1`,
    `SELECT json(body) FROM w ORDER BY k DESC LIMIT 1 OFFSET 1`,
    `SELECT ${bad} LIMIT 1 OFFSET 1`,
    // A scalar subquery reads one row.
    `SELECT (SELECT json(body) FROM g), (SELECT abs(n) FROM g ORDER BY id)`,
    `SELECT (SELECT json(body) FROM g ORDER BY id DESC LIMIT 5 OFFSET 1)`,
    `SELECT id, (SELECT json(i.body) FROM g AS i WHERE i.id <= o.id) FROM g AS o`,
    `SELECT (SELECT json(body) FROM g LIMIT 'x'), (SELECT json(body) FROM g LIMIT 0)`,
    // LIMIT <> 0 gives the 0 NUMERIC affinity: text that looks like 0 is 0.
    `SELECT (SELECT json(body) FROM g LIMIT '0'), EXISTS (SELECT 1 FROM g LIMIT ' 0'), (SELECT 7 LIMIT x'00')`,
    `SELECT (SELECT 1 LIMIT -1), (SELECT json(body) FROM g LIMIT 1 - 1), EXISTS (SELECT 1 FROM g LIMIT 2 - 2)`,
    `UPDATE g SET body = (SELECT json(i.body) FROM g AS i) WHERE id = 1 RETURNING body`,
    // Groups are read in key order up to the LIMIT; the OFFSET skips the
    // result columns of an aggregate.
    `SELECT sum(abs(n)) FROM g GROUP BY id LIMIT 1`,
    `SELECT k, json(max(body)) FROM g GROUP BY k LIMIT 1`,
    `SELECT abs(min(n)) FROM g LIMIT 1 OFFSET 1`,
    // UNION ALL arms share LIMIT and OFFSET.
    `SELECT 1 UNION ALL SELECT ${bad} LIMIT 1`,
    `SELECT ${bad} UNION ALL SELECT 1 LIMIT 1 OFFSET 1`,
    `SELECT 1 UNION ALL SELECT abs(min(n)) FROM g LIMIT 1 OFFSET 2`,
    `SELECT json(body) FROM g WHERE id = 1 UNION ALL SELECT json(body) FROM g LIMIT 2`,
    `SELECT 1 UNION SELECT 2 UNION ALL SELECT ${bad} LIMIT 1 OFFSET 1`,
    // INSERT SELECT reads as SELECT does.
    `INSERT INTO e SELECT id, json(body) FROM g LIMIT 1`,
    `INSERT INTO e SELECT id + 10, json(body) FROM g ORDER BY id DESC LIMIT 1 OFFSET 1`,
    `SELECT * FROM e`,
  ],
  [...schema, "CREATE TABLE w(k TEXT PRIMARY KEY, body) WITHOUT ROWID"],
  [...seed, "INSERT INTO w VALUES('b', 'bad'), ('a', '{}')"],
];

// Statements whose outcome, a failure included, is compared on JS and Wasm.
const cases: [string, string[]][] = [
  [
    "a literal that does not fit 32 bits, -0, 0.0 or '0' settles nothing",
    [...schema, ...seed].concat([
      `SELECT ${bad} OR 2147483648`,
      `SELECT ${bad} OR 0x80000000`,
      `SELECT ${bad} AND -0`,
      `SELECT ${bad} AND 0.0`,
      `SELECT ${bad} AND '0'`,
      `SELECT NULL AND (SELECT ${bad})`,
      `SELECT (SELECT ${bad}) AND (SELECT 0)`,
    ]),
  ],
  [
    "a term that reads no column is tested before the rows, even on an empty table",
    [...schema, ...seed].concat([
      `SELECT id FROM e WHERE ${overflow}`,
      `SELECT count(*) FROM e WHERE ${overflow}`,
      `SELECT id FROM g WHERE n > 5 AND ${overflow} > 0`,
      `SELECT id FROM g WHERE ${bad} AND 0`,
      `SELECT 1 WHERE ${bad} AND (SELECT 0)`,
      `DELETE FROM e WHERE ${overflow}`,
    ]),
  ],
  [
    "LIMIT is computed first, and OFFSET unless LIMIT is 0",
    [...schema, ...seed].concat([
      `SELECT json(body) FROM g LIMIT 'x'`,
      `SELECT json(body) FROM g LIMIT 1 OFFSET 'x'`,
      `SELECT json(body) FROM g LIMIT 0 OFFSET 'x'`,
      `SELECT 1 LIMIT NULL`,
      `SELECT 1 LIMIT 0.5`,
      `SELECT 1 LIMIT '0'`,
      // A scalar subquery and EXISTS take LIMIT as LIMIT <> 0.
      `SELECT (SELECT 1 LIMIT 'x'), (SELECT 1 LIMIT 0.5), EXISTS (SELECT 1 LIMIT 0)`,
      `SELECT (SELECT 7 LIMIT '0'), EXISTS (SELECT 7 LIMIT ' 0'), (SELECT 7 LIMIT '0.0'), (SELECT 7 LIMIT x'00')`,
    ]),
  ],
  [
    // A condition tests the other operand first when only the left one holds
    // a subquery. A window's FILTER is a value, whose AND computes both.
    "an operand holding a subquery is tested after the other one",
    [...schema, ...seed].concat([
      `SELECT CASE WHEN (SELECT 0) AND ${bad} THEN 1 ELSE 2 END`,
      `SELECT CASE WHEN (SELECT 1) OR ${bad} THEN 1 ELSE 2 END`,
      `SELECT iif((SELECT 0) AND ${bad}, 1, 2)`,
      `SELECT count(*) FILTER (WHERE (SELECT 0) AND json(body)) FROM g`,
      `SELECT count(*) FILTER (WHERE k = 'json' AND json(body)) OVER () FROM g`,
      `SELECT count(*) FILTER (WHERE 0 AND json(body)) OVER () FROM g`,
    ]),
  ],
  [
    "every aggregate of a group is computed, also one an operand or the OFFSET skips",
    [...schema, ...seed].concat([
      `SELECT 0 AND sum(abs(n)) FROM g`,
      `SELECT sum(abs(n)) AND 0 FROM g`,
      `SELECT 1 OR max(abs(n)) FROM g`,
      `SELECT (1 = 0) AND (sum(abs(n)) + (SELECT 0)) FROM g`,
      `SELECT CASE WHEN 1 THEN 0 ELSE sum(abs(n)) END FROM g`,
      `SELECT coalesce(1, sum(abs(n))), iif(1, 0, sum(abs(n))) FROM g`,
      `SELECT 1 FROM g GROUP BY n HAVING 1 OR sum(abs(n))`,
      // The aggregate a scalar subquery lifts into the outer SELECT.
      `SELECT (SELECT sum(abs(g.n))) FROM g LIMIT 1 OFFSET 1`,
      // An EXISTS reads its groups in key order: -2 comes first.
      `SELECT EXISTS (SELECT 1 FROM g GROUP BY -id HAVING max(id) = 1 OR abs(sum(n)) > 0)`,
      `SELECT 0 AND count(*), 1 OR max(n) FROM g`,
      `SELECT k, 0 AND sum(n) FROM g GROUP BY k LIMIT 1 OFFSET 1`,
    ]),
  ],
  [
    "the rows SQLite reads still raise their errors",
    [...schema, ...seed].concat([
      `SELECT json(body) FROM g LIMIT 2`,
      `SELECT json(body) FROM g ORDER BY id DESC LIMIT 1`,
      `SELECT (SELECT json(body) FROM g LIMIT 1 OFFSET 1)`,
      `SELECT abs(min(n)) FROM g LIMIT 1`,
      // Every aggregate of a group is computed before HAVING.
      `SELECT sum(abs(n)) FROM g GROUP BY k HAVING count(*) > 5`,
      `SELECT 1 UNION ALL SELECT ${bad} LIMIT 2`,
      `SELECT 1 UNION ALL SELECT abs(min(n)) FROM g LIMIT 1 OFFSET 1`,
      `SELECT ${bad} UNION SELECT 1 LIMIT 1 OFFSET 1`,
      `SELECT DISTINCT k FROM g UNION ALL SELECT ${bad} LIMIT 1 OFFSET 2`,
    ]),
  ],
  [
    // SQLite tests such a term last when its subquery reads an outer column;
    // SQLike tests every term of a WHERE that holds a subquery.
    "a term holding a subquery leaves every term tested",
    [...schema, ...seed].concat([
      `SELECT id FROM g AS o WHERE EXISTS (SELECT 1 WHERE o.id = 3) AND json(o.body)`,
      `SELECT id FROM g AS o WHERE (SELECT o.id = 3) AND json(o.body)`,
      `SELECT id FROM g WHERE json(body) AND (SELECT 0)`,
      `SELECT id FROM g AS o WHERE json(o.body) AND EXISTS (SELECT 1 WHERE o.id = 3)`,
    ]),
  ],
];

test("AND, OR and conditions compute only the operands SQLite computes", async () => {
  await compareSixQueries(...operands);
});

test("WHERE tests its terms in SQLite's order", async () => {
  await compareSixQueries(...terms);
});

const outcome = (run: () => unknown) => {
  try {
    return { rows: run() };
  } catch (e) {
    // The official SQLite WASM puts the result code in front of the message.
    return { error: (e as Error).message.replace(/^SQLITE_\w+: sqlite3 result code \d+: /, "") };
  }
};

for (const [name, statements] of cases) {
  test(`${name}, as in SQLite`, () => {
    const native = new NodeDatabase(":memory:");
    const expected = statements.map((sql) => outcome(() => nativeValues(native, sql)));
    native.close();
    for (const [label, runtime] of runtimes) {
      const db = new MoonDatabase(undefined, undefined, runtime);
      statements.forEach((sql, i) => {
        assert.deepEqual(outcome(() => db.values(sql)), expected[i], `${label}: ${sql}`);
      });
    }
  });
}

test("LIMIT and OFFSET leave unread the rows SQLite does not read", async () => {
  await compareSixQueries(...rows);
});

test("UNION ALL arms that share the LIMIT keep the 100,000-row result limit", () => {
  const c = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 60000) ";
  const both = `${c}SELECT x FROM c UNION ALL SELECT x FROM c`;
  for (const [label, runtime] of runtimes) {
    const db = new MoonDatabase(undefined, undefined, runtime);
    assert.throws(() => db.values(`${both} LIMIT 120000`), /SQL result resource limit/, label);
    const rows = db.values(`${both} LIMIT 100000`);
    assert.equal(rows.length, 100000, label);
    assert.deepEqual(rows.at(-1), [40000n], label);
  }
});

test("SQLite 3.53.4 and 3.54.1 agree on every statement", async () => {
  const sqlite = await sqlite3InitModule();
  const groups = [
    ...[operands, terms, rows].map(([queries, schema, seed]) => [...schema, ...seed, ...queries]),
    ...cases.map(([, statements]) => statements),
  ];
  for (const statements of groups) {
    const native = new NodeDatabase(":memory:"),
      official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
    try {
      for (const sql of statements)
        assert.deepEqual(
          outcome(() => official.values(sql)),
          outcome(() => nativeValues(native, sql)),
          sql,
        );
    } finally {
      native.close();
      official.raw.close();
    }
  }
});
