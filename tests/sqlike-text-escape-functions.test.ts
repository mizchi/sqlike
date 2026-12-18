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

const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY, s TEXT COLLATE NOCASE, n INTEGER, r REAL, b BLOB)",
  "CREATE TABLE g(id INTEGER PRIMARY KEY, h TEXT, x BLOB AS (unhex(h, ' ')), u TEXT AS (unistr(h)), q AS (unistr_quote(h)), l AS (likely(h)))",
  "CREATE INDEX g_u ON g(unistr(h))",
  "CREATE INDEX g_l ON g(likely(h))",
];
const seed = [
  "INSERT INTO t VALUES(1,'a',1,2.0,x'41'),(2,'B',NULL,-0.5,NULL),(3,NULL,3,NULL,x'00ff')",
  "INSERT INTO g(id,h) VALUES(1,'41 42'),(2,'\\u00e9'),(3,'a\\\\b'),(4,NULL),(5,'Z')",
];

// Both pinned SQLite versions must agree before SQLike claims a result.
async function assertPinnedVersionsAgree(queries: string[]) {
  const native = new NodeDatabase(":memory:");
  const sqlite = await sqlite3InitModule();
  const official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  try {
    for (const sql of [...schema, ...seed]) {
      native.raw.exec(sql);
      official.raw.exec(sql);
    }
    for (const sql of queries)
      assert.deepEqual(official.values(sql), nativeValues(native, sql), sql);
  } finally {
    native.close();
    official.raw.close();
  }
}

const queries = [
  "SELECT unistr('a\\u0041b'),unistr('\\0041\\+01F600\\U0001F600\\\\x'),unistr(NULL),unistr(12),unistr(1.5),unistr(x'41'),unistr(''),unistr('plain')",
  "SELECT unistr('\\u00e9\\u00E9'),unistr('\\+0000e9'),unistr('\\U000000e9'),unistr('\\0000y'),length(unistr('\\u0000x')),hex(unistr('\\u0000x'))",
  "SELECT unistr('a'||char(0)||'\\u0041'),hex(unistr('a'||char(0)||'\\q')),unistr('\\\\\\\\'),unistr('\\uFFFF'),unistr('\\U0010FFFF'),unistr('\\uD7FF\\uE000')",
  "SELECT unistr_quote('a'),unistr_quote('a''b'),unistr_quote('a'||char(10)||'b'),unistr_quote('a\\b'),unistr_quote('a\\b'||char(9)),unistr_quote(NULL)",
  "SELECT unistr_quote(1),unistr_quote(1.5),unistr_quote(x'00ff'),unistr_quote(9e999),unistr_quote(-9e999),unistr_quote(0.1),unistr_quote(''),unistr_quote('あ'||char(31))",
  "SELECT unistr_quote('a'||char(0)||'b'),quote('a'||char(0)||'b'),unistr(unistr_quote('x'||char(1)||'y')),unistr_quote(unistr('\\u0007'))",
  "SELECT hex(unhex('ABCD')),unhex('AB CD') IS NULL,hex(unhex('AB CD',' ')),unhex('A BCD',' ') IS NULL,hex(unhex('abcdef')),hex(unhex('')),unhex(NULL),unhex('ab',NULL),hex(unhex('ab',''))",
  "SELECT hex(unhex('A')),unhex('ABC') IS NULL,hex(unhex('AB-CD','-')),hex(unhex('-AB-CD-','-')),hex(unhex('AB-CD','あ-')),hex(unhex('ABあCD','あ')),unhex('AB:CD','-') IS NULL",
  "SELECT hex(unhex('AB'||char(0)||'CD')),hex(unhex(1234)),unhex(12.5) IS NULL,hex(unhex(x'3431')),typeof(unhex('41')),typeof(unhex('')),hex(unhex(' ',' ')),hex(unhex('  AB',' ')),hex(unhex('AB  ',' ')),hex(unhex('A','A'))",
  // Noncharacters as separators where both pinned versions read them alike.
  "SELECT hex(unhex('AB'||char(65535)||'CD',char(65535))),hex(unhex('AB'||char(65533)||'CD',char(65533))),hex(unhex('AB'||char(1114111)||'CD',char(1114111))),hex(unhex('AB'||char(64976)||'CD',char(64976))),unhex('AB'||char(65535)||'CD','x') IS NULL",
  "SELECT id,likely(s)='A',unlikely(s)='A',likelihood(s,0.5)='A',likely(s COLLATE NOCASE)='A',likely(n)='1',typeof(likely(n)),typeof(likely(r)),likely(b),likely(NULL) FROM t ORDER BY id",
  "SELECT json_array(likely(json('[1]'))),json_array(unlikely(json('[1]'))),json_array(likelihood(json('[1]'),0.25)),json_array(upper(json('[1]')))",
  "SELECT likelihood(1,0.0),likelihood(2,1.0),likelihood(3,1e0),likelihood(4,.5),likelihood(5,(0.5)),likelihood(6,1e-400),likelihood(7,1.00000000000000000001)",
  "SELECT likely(count(*)),max(likely(s)),unlikely(sum(n)) FROM t",
  "SELECT id FROM t WHERE likely(s)='a' OR unlikely(n=3) OR likelihood(r<0, 0.9) ORDER BY id",
  "SELECT id,CASE WHEN likely(n=1) THEN 'y' ELSE 'n' END FROM t ORDER BY likely(s) COLLATE NOCASE,id",
  "SELECT id,hex(x),u,q,l FROM g ORDER BY id",
  "SELECT id FROM g WHERE unistr(h)='é' OR likely(h)='Z' ORDER BY id",
];

test("unistr, unistr_quote, unhex and likelihood hints match native SQLite on six paths", async () => {
  await assertPinnedVersionsAgree(queries);
  await compareSixQueries(queries, schema, seed);
});

// SQLite 3.53.4 reads U+FFFE and U+FFFF as U+FFFD while unhex() scans its
// separators and input; 3.54.1 reads them as themselves. SQLike rejects unhex()
// wherever the two readings give different results, and answers where they
// agree. The oracles are compared only when they are that pair of versions.
test("unhex rejects separators that the pinned SQLite versions read differently", async () => {
  const differing = [
    "SELECT hex(unhex('AB'||char(65535)||'CD',char(65533)))",
    "SELECT hex(unhex('AB'||char(65533)||'CD',char(65535)))",
    "SELECT hex(unhex('AB'||char(65534)||'CD',char(65533)))",
    "SELECT hex(unhex('AB'||char(65534)||'CD',char(65535)))",
  ];
  const agreeing = [
    "SELECT hex(unhex('AA'||char(65534)||'GG',char(65533)))",
    "SELECT hex(unhex('AB'||char(65535)||'C',char(65533)))",
    "SELECT hex(unhex('AB'||char(65535)||'CD',char(65535)))",
    "SELECT hex(unhex('AB'||char(65534)||'CD'))",
    "SELECT hex(unhex('AB CD',char(65535)||' '))",
  ];
  const native = new NodeDatabase(":memory:");
  const sqlite = await sqlite3InitModule();
  const official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  const db = new MoonDatabase();
  try {
    const version = "SELECT sqlite_version()";
    const pair = [nativeValues(native, version)[0]?.[0], official.values(version)[0]?.[0]].sort().join(" ");
    for (const sql of differing) {
      if (pair === "3.53.4 3.54.1") assert.notDeepEqual(official.values(sql), nativeValues(native, sql), sql);
      assert.throws(() => db.values(sql), message(/^unsupported SQL: unhex separator U\+FFFE \/ U\+FFFF differs across SQLite versions$/), sql);
    }
    for (const sql of agreeing) {
      assert.deepEqual(official.values(sql), nativeValues(native, sql), sql);
      assert.deepEqual(db.values(sql), official.values(sql), sql);
    }
  } finally {
    db.close();
    native.close();
    official.raw.close();
  }
});

test("new text functions report SQLite's errors and reject non-scalar escapes atomically", async () => {
  const native = new NodeDatabase(":memory:");
  const db = new MoonDatabase();
  try {
    for (const sql of [...schema, ...seed]) {
      native.raw.exec(sql);
      db.run(sql);
    }
    const sameErrors = [
      "SELECT unistr('\\')",
      "SELECT unistr('\\u004')",
      "SELECT unistr('\\q')",
      "SELECT unistr('\\uZZZZ')",
      "SELECT unistr('\\+00e9')",
      "SELECT likelihood(1,1)",
      "SELECT likelihood(1,1.5)",
      "SELECT likelihood(1,-0.5)",
      "SELECT likelihood(1,-0.0)",
      "SELECT likelihood(1,'0.5')",
      "SELECT likelihood(1,0x1)",
      "SELECT likelihood(1,+0.5)",
      "SELECT likelihood(1,1.0000000001)",
      "SELECT likelihood(1,CAST(0.5 AS REAL))",
      "INSERT INTO g(id,h) VALUES(9,'ok'),(10,'\\x')",
      "UPDATE g SET h='\\u12' WHERE id=5",
    ];
    for (const sql of sameErrors) {
      let expected = "";
      try {
        native.raw.exec(sql);
      } catch (error) {
        expected = (error as Error).message;
      }
      assert.notEqual(expected, "", sql);
      assert.throws(() => db.run(sql), message(new RegExp(`^${expected.replace(/[()]/g, "\\$&")}$`)), sql);
    }
    // SQLite would emit non-UTF-8 bytes for these code points.
    for (const sql of [
      "SELECT unistr('\\uD800')",
      "SELECT unistr('\\uDFFF')",
      "SELECT unistr('\\U00110000')",
      "SELECT unistr('\\UFFFFFFFF')",
      "INSERT INTO g(id,h) VALUES(11,'\\uDC00')",
    ])
      assert.throws(() => db.run(sql), message(/unistr escape is not a Unicode scalar value/), sql);
    assert.deepEqual(
      db.values("SELECT id,h FROM g ORDER BY id"),
      nativeValues(native, "SELECT id,h FROM g ORDER BY id"),
    );
    assert.deepEqual(
      db.values("SELECT likelihood(?1,0.5)", [7n]),
      nativeValues(native, "SELECT likelihood(?1,0.5)", [7n]),
    );
  } finally {
    db.close();
    native.close();
  }
  const paths = await sixPaths(
    [schema[0]!],
    [
      { name: "bad", sql: "INSERT INTO t(id,s) VALUES(9,unistr(?1))", write: true },
      { name: "read", sql: "SELECT count(*) FROM t" },
    ],
  );
  try {
    for (const path of paths) {
      for (const value of ["\\q", "\\uD800"])
        await assert.rejects(path.execute("bad", [value]), /Unicode/);
      assert.deepEqual(await path.execute("read"), [[0n]]);
    }
  } finally {
    await Promise.all(paths.map((p) => p.close()));
  }
});
