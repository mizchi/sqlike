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
// term, CASE WHEN, HAVING, FILTER, ON, a trigger's WHEN, CHECK, a partial
// index's WHERE) it stops at the first operand that settles it. A WHERE term
// that reads no column of the FROM is tested once before the scan; a single
// table scanned without an index tests the other terms in clause order. Where SQLite's plan decides the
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
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import * as aot from "../_build/js/release/build/mizchi/litestream-example/runtime/runtime.js";
import { buildCatalog } from "../scripts/aot-compiler.ts";
import { buildDefinedCatalog } from "../scripts/defined-compiler.ts";
import { DefinedDatabase } from "../adapters/defined-database.ts";
import { exportDefinedSQLite } from "../adapters/defined-sqlite.ts";
import { aotBindings } from "../src/aot-values.ts";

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
    // A HAVING term that reads only the GROUP BY key is a WHERE term, so the
    // group it rejects computes no aggregate. An EXISTS reads its groups in
    // key order up to the first it keeps.
    `SELECT k, sum(abs(n)) FROM g GROUP BY k HAVING k = 'json'`,
    `SELECT k AS j FROM g GROUP BY g.k HAVING j LIKE 'j%' AND sum(abs(n)) > 0`,
    `SELECT EXISTS (SELECT sum(abs(n)) FROM g GROUP BY k), EXISTS (SELECT 1 FROM g GROUP BY k ORDER BY sum(abs(n)))`,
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
// A partial index's WHERE is a condition wherever its rows are decided:
// admission, the same-key UNIQUE scan, the cached index and the SQLite export.
// Rows 1 and 4 are outside the index: k = 0 settles the WHERE before abs()
// overflows.
const partial = ["CREATE TABLE p(id INTEGER PRIMARY KEY, k, n, u)", "CREATE UNIQUE INDEX pu ON p(u) WHERE k = 1 AND abs(n) > 0"];
const partialRows = [
  [1n, 0n, -9223372036854775808n, 5n],
  [2n, 1n, 3n, 5n],
  [4n, 0n, -9223372036854775808n, 5n],
];
const indexed: Group = [
  [
    ...partialRows.map(([id, k, n, u]) => `INSERT INTO p VALUES(${id}, ${k}, ${n}, ${u})`),
    `UPDATE p SET u = 6 WHERE id = 1`,
    `UPDATE p SET n = 9 WHERE id = 2`,
    `INSERT INTO p VALUES(3, 1, 4, 6)`,
    `DELETE FROM p WHERE id = 4`,
    `SELECT * FROM p ORDER BY id`,
  ],
  partial,
  [],
];

// SQLite's constant propagation: in a SELECT, `column = constant` fixes the
// column in the other WHERE terms, and a term that then reads no column is
// tested once before the scan with the constant, computed only where the term
// reads the column. On a table with an index, whose terms are all tested on
// each row, it is not tested on the rows.
const propagated: Group = [
  [
    `SELECT id FROM q WHERE c = '{}' AND json(c) IS NOT NULL`,
    `SELECT id FROM q WHERE x = ${overflow} AND CASE WHEN 1 THEN 0 ELSE x END`,
    `SELECT c FROM q WHERE id = 2 AND x = ${overflow} AND coalesce(0, x)`,
    `SELECT id FROM q WHERE x = 1 AND abs(x) > 0`,
    `SELECT count(*) FROM q WHERE x = 1 AND abs(x) > 0`,
    `SELECT id FROM q WHERE c = '{}' AND x = 1 AND json(c) || abs(x) IS NOT NULL`,
    `SELECT (SELECT id FROM q WHERE x = 1 AND abs(x) > 0)`,
    `SELECT id FROM q WHERE c = '{}' AND x = c || '' AND abs(x) >= 0`,
  ],
  ["CREATE TABLE q(id INTEGER PRIMARY KEY, c TEXT, x INT)", "CREATE INDEX qc ON q(c)"],
  ["INSERT INTO q VALUES(1, 'bad', -9223372036854775808), (2, '{}', 1)"],
];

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
  [
    // havingToWhere: an AND term of HAVING that is not the integer 0 or FALSE
    // and reads only constants and GROUP BY terms of BINARY collation, through
    // deterministic functions, filters the rows. The parser makes `0 AND x`
    // the integer 0 when neither side calls a function.
    "a HAVING term that reads only GROUP BY keys filters the rows",
    [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, g, x, h)",
      "INSERT INTO t VALUES(1, 'a', -9223372036854775808, 1), (2, 'b', 1, 2)",
      "CREATE TABLE u(id INTEGER PRIMARY KEY, g COLLATE NOCASE, x)",
      "INSERT INTO u VALUES(1, 'a', -9223372036854775808), (2, 'b', 1)",
      `SELECT sum(abs(x)) FROM t GROUP BY g HAVING g = 'b'`,
      `SELECT g AS k, sum(abs(x)) FROM t GROUP BY t.g HAVING k GLOB 'b*' AND count(*) > 0`,
      `SELECT sum(abs(x)) FROM t GROUP BY g, h HAVING h + 0 = 2 OR g IN ('c')`,
      `SELECT sum(abs(x)) FROM t GROUP BY g HAVING -0`,
      `SELECT sum(abs(x)) FROM t GROUP BY g HAVING 0x0`,
      `SELECT sum(abs(x)) FROM t GROUP BY g HAVING FALSE`,
      `SELECT sum(abs(x)) FROM t GROUP BY g HAVING FALSE AND g = 'b'`,
      `SELECT sum(abs(x)) FROM t GROUP BY g HAVING 0 AND g = 'b'`,
      `SELECT sum(abs(x)) FROM t GROUP BY g HAVING 0 AND upper(g) = 'B'`,
      `SELECT sum(abs(x)) FROM t GROUP BY g HAVING g = (SELECT 'b')`,
      `SELECT sum(abs(x)) FROM t HAVING 0.0`,
      `SELECT sum(abs(x)) FROM u GROUP BY g HAVING g = 'b'`,
      `SELECT sum(abs(x)) FROM u GROUP BY g COLLATE BINARY HAVING g = 'b'`,
      `SELECT (SELECT sum(abs(t.x)) FROM t GROUP BY g HAVING g = o.g) FROM t AS o WHERE o.id = 2`,
      `SELECT EXISTS (SELECT sum(abs(x)) FROM t GROUP BY g HAVING g = 'b')`,
      // A subquery equals no GROUP BY term; TRUE and a USING name resolve
      // to their columns first.
      `SELECT sum(abs(x)) FROM t GROUP BY (SELECT g) HAVING (SELECT g) = 'b'`,
      'CREATE TABLE w(id INTEGER PRIMARY KEY, "true", x)',
      "INSERT INTO w VALUES(1, 0, -9223372036854775808), (2, 1, 1)",
      `SELECT sum(abs(x)) FROM w GROUP BY "true" HAVING TRUE`,
      // TRUE that names another column, also an outer one, stays in HAVING;
      // FALSE that names a GROUP BY term moves.
      'CREATE TABLE wm(k, "true", x)',
      "INSERT INTO wm VALUES(1, 1, 5), (1, 0, 7)",
      `SELECT k, max(x) FROM wm GROUP BY k HAVING TRUE`,
      'CREATE TABLE wo("true")',
      "INSERT INTO wo VALUES(0)",
      `SELECT (SELECT sum(abs(x)) FROM t GROUP BY g HAVING TRUE) FROM wo`,
      'CREATE TABLE wf(id INTEGER PRIMARY KEY, "false", x)',
      "INSERT INTO wf VALUES(1, 0, -9223372036854775808), (2, 1, 1)",
      `SELECT sum(abs(x)) FROM wf GROUP BY "false" HAVING FALSE`,
      "CREATE TABLE a(k, x)",
      "CREATE TABLE b(k, y)",
      "INSERT INTO a VALUES(1, -9223372036854775808), (2, 1)",
      "INSERT INTO b VALUES(1, 0), (2, 0), (3, 0)",
      `SELECT sum(abs(x)) FROM a FULL JOIN b USING (k) GROUP BY k HAVING k = 2`,
      `SELECT sum(abs(x)) FROM a FULL JOIN b USING (k) GROUP BY a.k HAVING a.k = 2`,
    ],
  ],
  [
    // An EXISTS computes every aggregate of the groups it reads, in key order
    // up to the first it keeps, and drops ORDER BY. An index or a WITHOUT
    // ROWID key can give SQLite another order, so every group is read.
    "an EXISTS reads its groups in key order, and an index can change the order",
    [
      "CREATE TABLE s(id INTEGER PRIMARY KEY, g, x)",
      "INSERT INTO s VALUES(1, 'b', -9223372036854775808), (2, 'a', 1), (3, 'b', 0)",
      `SELECT EXISTS (SELECT sum(abs(x)) FROM s GROUP BY g)`,
      `SELECT EXISTS (SELECT sum(abs(x)) FROM s GROUP BY g ORDER BY g DESC)`,
      `SELECT EXISTS (SELECT sum(abs(x)) FROM s GROUP BY g LIMIT 1 OFFSET 1)`,
      `SELECT EXISTS (SELECT sum(abs(x)) FROM s GROUP BY g HAVING count(*) > 1)`,
      `SELECT EXISTS (SELECT sum(abs(x)) FROM s WHERE g = 'b')`,
      `SELECT EXISTS (SELECT coalesce(sum(abs(x)), 0) FROM s GROUP BY -id)`,
      "CREATE TABLE d(id INTEGER PRIMARY KEY, g, x)",
      "CREATE INDEX dg ON d(g DESC)",
      "INSERT INTO d VALUES(1, 'b', -9223372036854775808), (2, 'a', 1)",
      `SELECT sum(abs(x)) FROM d GROUP BY g LIMIT 1`,
      `SELECT EXISTS (SELECT sum(abs(x)) FROM d GROUP BY g)`,
      "CREATE TABLE v(k TEXT, x, PRIMARY KEY(k DESC)) WITHOUT ROWID",
      "INSERT INTO v VALUES('b', -9223372036854775808), ('a', 1)",
      `SELECT sum(abs(x)) FROM v GROUP BY k LIMIT 1`,
    ],
  ],
  [
    // The UNIQUE check of a partial index skips a row its WHERE leaves out,
    // also when the index is created over rows that exist.
    "a partial index tests its WHERE as a condition",
    [
      ...partial,
      `INSERT INTO p VALUES(1, 0, -9223372036854775808, 5), (2, 1, 3, 5)`,
      `INSERT INTO p VALUES(3, 1, 4, 5)`,
      `INSERT INTO p VALUES(4, 0, -9223372036854775808, 5)`,
      `SELECT * FROM p ORDER BY id`,
      `CREATE TABLE q(id INTEGER PRIMARY KEY, k, n, u)`,
      `INSERT INTO q VALUES(1, 0, -9223372036854775808, 5), (2, 1, 3, 5)`,
      `CREATE UNIQUE INDEX qu ON q(u) WHERE k = 1 AND abs(n) > 0`,
      `INSERT INTO q VALUES(3, 1, 4, 5)`,
      `INSERT INTO q VALUES(4, 1, 4, 6), (5, 0, -9223372036854775808, 6)`,
      `CREATE TABLE r(id INTEGER PRIMARY KEY, k, n, u)`,
      `INSERT INTO r VALUES(1, 0, -9223372036854775808, 5), (2, 1, 3, 5), (3, 1, 4, 5)`,
      `CREATE UNIQUE INDEX ru ON r(u) WHERE k = 1 AND abs(n) > 0`,
      `CREATE INDEX rn ON r(u) WHERE k = 1 AND abs(n) > 0`,
      `SELECT * FROM q ORDER BY id`,
    ],
  ],
  [
    // Constant propagation needs a top-level `=` between a bare column and a
    // constant without affinity under BINARY, and repeats while it fixes a
    // column, so a constant may read a column it fixed. It gives the constant
    // the column's affinity, fixes a BLOB column only as a comparison operand,
    // computes a constant only for a term it tests, and runs in SELECT,
    // INSERT SELECT and a key lookup, not in UPDATE or DELETE.
    "a WHERE term that an equality fixes is tested before the rows",
    [
      "CREATE TABLE f(id INTEGER PRIMARY KEY, c TEXT, x INT, y, z TEXT COLLATE NOCASE)",
      "CREATE TABLE fe(id INTEGER PRIMARY KEY, c TEXT, x INT, y, z TEXT COLLATE NOCASE)",
      "INSERT INTO f VALUES(1, 'bad', 1, 1, 'bad')",
      `SELECT * FROM f WHERE c = 'x' AND json(c)`,
      `SELECT * FROM f WHERE json(c) AND 'x' = c`,
      `SELECT * FROM f WHERE c = '1' AND json(c)`,
      `SELECT * FROM fe WHERE c = 'x' AND json(c)`,
      `SELECT count(*) FROM f WHERE c = 'x' AND json(c)`,
      `SELECT * FROM f WHERE c = 'x' AND json(c) LIMIT 0`,
      `SELECT * FROM f WHERE c = 'x' AND c = 'y' AND json(c)`,
      `SELECT * FROM f WHERE c IS 'x' AND json(c)`,
      `SELECT * FROM f WHERE c = 'x' COLLATE NOCASE AND json(c)`,
      `SELECT * FROM f WHERE c COLLATE BINARY = 'x' AND json(c)`,
      `SELECT * FROM f WHERE z = 'x' AND json(z)`,
      `SELECT * FROM f WHERE z = 'x' COLLATE BINARY AND json(z)`,
      `SELECT * FROM f WHERE c = CAST('x' AS TEXT) AND json(c)`,
      `SELECT * FROM f WHERE c = upper('x') AND json(c)`,
      `SELECT * FROM f WHERE c = 'x' AND (json(c) OR 1)`,
      `SELECT * FROM f WHERE c = 'x' AND json(c || x)`,
      `SELECT * FROM f WHERE c = 'x' AND x = 1 AND json(c || x)`,
      `SELECT * FROM f WHERE x = '-9223372036854775808' AND abs(x)`,
      `SELECT * FROM f WHERE c = -9223372036854775808 AND abs(c)`,
      `SELECT * FROM f WHERE y = -9223372036854775808 AND abs(y)`,
      `SELECT * FROM f WHERE y = 'x' AND y > json('bad')`,
      `SELECT * FROM f WHERE id = -9223372036854775808 AND abs(rowid)`,
      `SELECT * FROM f WHERE id = 9 AND json('bad')`,
      `SELECT * FROM f WHERE 1 = 0 AND x = abs(-9223372036854775808) AND abs(x)`,
      `SELECT * FROM fe WHERE x = abs(-9223372036854775808) AND c = '1' AND json(c)`,
      `SELECT * FROM f WHERE c = 'x' AND x = c || '' AND json(x)`,
      `SELECT * FROM f WHERE x = c || '' AND c = 'x' AND json(x)`,
      `SELECT * FROM f WHERE c = 'x' AND x = likely(c) AND json(x)`,
      `SELECT * FROM f WHERE c = 'x' AND x = c AND json(x)`,
      `SELECT * FROM fe WHERE c = 'x' AND x = c || '' AND json(x)`,
      `SELECT * FROM f WHERE likely(c = 'x' AND json(c))`,
      'CREATE TABLE ft("true" TEXT)',
      "INSERT INTO ft VALUES('a')",
      `SELECT * FROM ft WHERE TRUE = 'x' AND json("true")`,
      `SELECT (SELECT 1 FROM f WHERE c = 'x' AND json(c))`,
      `INSERT INTO fe SELECT * FROM f WHERE c = 'x' AND json(c)`,
      `UPDATE f SET x = 2 WHERE c = 'x' AND json(c)`,
      `DELETE FROM f WHERE c = 'x' AND json(c)`,
      `SELECT * FROM f`,
    ],
  ],
  [
    // A fixed column's constant is computed when the term reads the column,
    // so CASE, AND/OR, coalesce, iif, IN and BETWEEN skip it as SQLite does.
    // Where its left operand reads nothing of the row, IN of at most two
    // values stops at the first match, and BETWEEN as a condition at the
    // bound that settles it; a longer IN list computes every value.
    "a fixed column's constant is computed only where the term reads it",
    [
      "CREATE TABLE fz(x INT, y INT)",
      "CREATE TABLE fy(x INT, y INT)",
      `SELECT * FROM fz WHERE x = ${overflow} AND CASE WHEN 1 THEN 1 ELSE x END`,
      `SELECT * FROM fz WHERE x = ${overflow} AND CASE WHEN 0 THEN 1 ELSE x END`,
      `SELECT * FROM fz WHERE x = ${overflow} AND coalesce(1, x)`,
      `SELECT * FROM fz WHERE x = ${overflow} AND iif(1, 1, x)`,
      `SELECT * FROM fz WHERE x = ${overflow} AND (1 OR x)`,
      `SELECT * FROM fz WHERE x = ${overflow} AND (0 OR x)`,
      `SELECT * FROM fz WHERE x = ${overflow} AND 1 IN (1, x)`,
      `SELECT * FROM fz WHERE x = ${overflow} AND 1 IN (2, x)`,
      `SELECT * FROM fz WHERE x = ${overflow} AND 1 IN (1, 2, x)`,
      `SELECT * FROM fz WHERE x = ${overflow} AND 5 BETWEEN 9 AND x`,
      `SELECT * FROM fz WHERE x = ${overflow} AND 5 BETWEEN x AND 9`,
      `SELECT * FROM fz WHERE x = 'a' AND y = x || 'b' AND json(CASE WHEN 1 THEN '1' ELSE y END)`,
      `SELECT * FROM fz WHERE x = 'a' AND y = x || 'b' AND json(CASE WHEN 0 THEN '1' ELSE y END)`,
      `INSERT INTO fy SELECT * FROM fz WHERE x = ${overflow} AND coalesce(1, x)`,
      `SELECT * FROM fz WHERE 1 IN (1, ${overflow})`,
      `SELECT * FROM fz WHERE 1 IN (1, 2, ${overflow})`,
      `SELECT * FROM fz WHERE 5 BETWEEN 9 AND ${overflow}`,
      `SELECT * FROM fz WHERE NULL NOT BETWEEN 1 AND ${overflow}`,
      `SELECT 1 IN (1, ${overflow}), NULL IN (1, 2), '1' IN (1, 2), 'a' COLLATE NOCASE IN ('b', 'A')`,
      `SELECT 5 BETWEEN 9 AND ${overflow}`,
      "INSERT INTO fz VALUES(1, -9223372036854775808)",
      `SELECT * FROM fz WHERE 1 IN (1, abs(y))`,
      `SELECT * FROM fz WHERE 5 BETWEEN 9 AND abs(y)`,
      `SELECT * FROM fz WHERE 5 NOT BETWEEN 9 AND abs(y)`,
      `SELECT * FROM fz WHERE 1 IN (2, abs(y))`,
      "CREATE TABLE fc(a, CHECK (1 IN (1, abs(a))))",
      "INSERT INTO fc VALUES(-9223372036854775808)",
      "SELECT * FROM fc",
    ],
  ],
  [
    // A group accumulates the aggregates that an IN list stops before or a
    // BETWEEN bound leaves unread, as SQLite steps every aggregate per row.
    "an aggregate in an IN list or a BETWEEN bound is computed for every group",
    [
      "CREATE TABLE ag(n INT, g INT)",
      "INSERT INTO ag VALUES(-9223372036854775807, 1), (-2, 1)",
      "SELECT 1 IN (1, sum(abs(n))) FROM ag",
      "SELECT 1 IN (1, sum(n)) FROM ag",
      "SELECT 1 IN (1, total(n) + sum(abs(n))) FROM ag",
      "SELECT count(*) FROM ag HAVING 1 IN (1, sum(abs(n)))",
      "SELECT count(*) FROM ag GROUP BY g HAVING 1 IN (1, sum(abs(n)))",
      "SELECT count(*) FROM ag ORDER BY 1 IN (1, sum(abs(n)))",
      "SELECT count(*) FROM ag HAVING NOT (5 BETWEEN 9 AND sum(abs(n)))",
      "SELECT count(*) FROM ag GROUP BY g HAVING 5 NOT BETWEEN 9 AND sum(abs(n))",
      "SELECT (SELECT 1 IN (1, sum(abs(n))) FROM ag)",
      "SELECT 1 IN (1, max(abs(n))), 1 IN (1, count(*)) FROM ag",
      "SELECT 1 IN (1, sum(abs(n))) FROM ag GROUP BY g LIMIT 0",
      "SELECT 1 IN (1, sum(abs(n))) FROM ag WHERE 0",
    ],
  ],
  [
    // TRUE and FALSE that name a column, of this SELECT or an outer one, are
    // that column: not a constant that fixes another column, and a BLOB column
    // on the right of a TEXT operand stays unfixed. Unbound ones are constants.
    "TRUE and FALSE that name a column are columns in constant propagation",
    [
      `CREATE TABLE tf("false", b TEXT, "true" TEXT, x INT)`,
      "CREATE TABLE tg(x INT, b TEXT)",
      `CREATE TABLE th("true" TEXT)`,
      "INSERT INTO th VALUES('bad')",
      `SELECT * FROM tf WHERE false = ${overflow} AND CAST('a' AS TEXT) = false`,
      `SELECT * FROM tf WHERE false = ${overflow} AND CAST('a' AS TEXT) IS false`,
      `SELECT * FROM tf WHERE false = ${overflow} AND CAST('a' AS TEXT) >= false`,
      `SELECT * FROM tf WHERE false = ${overflow} AND (CAST('a' AS TEXT) = false) = 0`,
      `SELECT * FROM tf WHERE false = ${overflow} AND 'a' = false`,
      "SELECT * FROM tf WHERE TRUE = 'bad' AND x = TRUE AND json(x)",
      "SELECT * FROM tf WHERE TRUE = 'bad' AND TRUE = x AND json(x)",
      `SELECT * FROM tf WHERE "true" = 'bad' AND x = "true" AND json(x)`,
      "SELECT (SELECT 1 FROM tg WHERE x = TRUE AND json(x)) FROM th",
      "SELECT (SELECT 1 FROM tg WHERE x = 1 AND b = TRUE AND json(b)) FROM th",
      "SELECT * FROM tg WHERE x = TRUE AND json(x || 'z')",
    ],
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

test("a partial index tests its WHERE as a condition on every path", async () => {
  await compareSixQueries(...indexed);
});

test("a WHERE term that an equality fixes is tested before the rows on every path", async () => {
  await compareSixQueries(...propagated);
});

test("a partial index exported to SQLite holds the rows its WHERE admits", async () => {
  const queries = [{ name: "add", sql: "INSERT INTO p VALUES(?, ?, ?, ?)" }];
  const images: [string, Uint8Array][] = [];
  const built = buildCatalog({ schema: partial, queries });
  const aotWasm = (
    await WebAssembly.instantiate(
      readFileSync("_build/wasm-gc/release/build/mizchi/litestream-example/runtime/runtime.wasm"),
      {},
      { builtins: ["js-string"], importedStringConstants: "_" },
    )
  ).instance.exports as unknown as typeof aot;
  for (const [label, engine] of [
    ["AOT JS", aot],
    ["AOT Wasm", aotWasm],
  ] as const) {
    const db = engine.aot_open(built.artifact, "");
    for (const row of partialRows)
      assert.equal(JSON.parse(engine.aot_execute(db, "add", aotBindings(row))).error, undefined, label);
    const result = engine.aot_export_sqlite(db);
    assert.equal(JSON.parse(engine.sqlite_info(result)).error, undefined, label);
    images.push([label, Uint8Array.from(Buffer.from(engine.sqlite_data_base64(result), "base64"))]);
  }
  const catalog = buildDefinedCatalog({ schema: partial, queries }, { sqliteExport: true });
  const defined = await DefinedDatabase.memory(catalog);
  try {
    for (const row of partialRows) await defined.execute("add", row);
    images.push(["defined", await exportDefinedSQLite(catalog, await defined.snapshot())]);
  } finally {
    await defined.close();
  }
  const directory = mkdtempSync(join(tmpdir(), "partial-index-"));
  try {
    for (const [label, image] of images) {
      const path = join(directory, `${label.replace(" ", "-")}.sqlite`);
      writeFileSync(path, image);
      const native = new NodeDatabase(path, true, true);
      try {
        assert.deepEqual(native.values("PRAGMA integrity_check"), [["ok"]], label);
        assert.deepEqual(native.values("SELECT id FROM p ORDER BY id"), [[1n], [2n], [4n]], label);
        assert.deepEqual(native.values("SELECT id FROM p INDEXED BY pu WHERE k = 1 AND abs(n) > 0"), [[2n]], label);
      } finally {
        native.close();
      }
    }
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

// Each column's constant is built once and read once for each test, however
// many fixed columns a constant reads. SQLite copies them into every term, so
// it is not run here: this chain takes it seconds.
test("a chain of fixed columns is planned and tested without exponential growth", () => {
  const n = 32;
  const columns = Array.from({ length: n }, (_, i) => `c${i} INT`).join(", ");
  for (const [label, runtime] of runtimes) {
    for (const step of ["coalesce(p, p)", "p + p"]) {
      const db = new MoonDatabase(undefined, undefined, runtime);
      db.values(`CREATE TABLE chain(${columns})`);
      const terms = ["c0 = 1"];
      for (let i = 1; i < n; i++) terms.push(`c${i} = ${step.replaceAll("p", `c${i - 1}`)}`);
      const value = (i: number) => (step === "p + p" ? 2 ** i : 1);
      // BETWEEN is tested as an AND, whose operands are searched for a subquery.
      terms.push(`c${n - 1} > 0`, `c${n - 1} BETWEEN 1 AND ${value(n - 1)}`);
      const sql = `SELECT c${n - 1} FROM chain WHERE ${terms.join(" AND ")}`;
      assert.deepEqual(db.values(sql), [], `${label}: ${step}`);
      db.values(`INSERT INTO chain VALUES(${Array.from({ length: n }, (_, i) => value(i)).join(", ")})`);
      assert.deepEqual(db.values(sql), [[BigInt(value(n - 1))]], `${label}: ${step}`);
    }
  }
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
    ...[operands, terms, rows, indexed, propagated].map(([queries, schema, seed]) => [...schema, ...seed, ...queries]),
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
