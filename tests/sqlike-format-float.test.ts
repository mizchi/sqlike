import { test } from "node:test";
import assert from "node:assert/strict";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";

const quote = (s: string) => "'" + s.replaceAll("'", "''") + "'";

// Both pinned SQLite versions must agree before SQLike claims an output.
async function assertPinnedVersionsAgree(queries: string[], schema: string[] = []) {
  const native = new NodeDatabase(":memory:");
  const sqlite = await sqlite3InitModule();
  const official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  try {
    for (const sql of schema) {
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

const seededValues = [
  "0", "-0.0", "1", "-1", "0.5", "1.5", "2.5", "-2.5", "0.125", "0.15", "0.35",
  "1.005", "2.675", "9.5", "99.95", "999.9999", "0.1", "1.0/3", "3.141592653589793",
  "1e-5", "9.99995e-5", "0.0005", "123456789.98765432", "1e15", "1e16", "1e17",
  "1e21", "1e22", "1e100", "1e-100", "1.7976931348623157e308", "5e-324",
  "2.2250738585072014e-308", "9007199254740993", "9223372036854775807",
  "-9223372036854775808", "49.47", "0.30000000000000004", "1234567.0", "9e999",
  "-9e999", "NULL", "'12abc'", "x'312e35'", "'abc'", "' -7.25e2 '",
];
const schema = ["CREATE TABLE v(id INTEGER PRIMARY KEY, x)"];
const seed = seededValues.map((x, i) => `INSERT INTO v VALUES(${i}, ${x})`);

test("format floating-point conversions match native SQLite on six paths", async () => {
  const queries: string[] = [];
  for (const flags of ["", "-", "+", " ", "#", "0", "!", ",", "#!", "+0", "-+#0!,"])
    for (const spec of ["", "12", ".0", ".3", "12.3", ".16", ".17", ".20"]) {
      const calls = ["f", "e", "E", "g", "G"].map(
        (kind) => `format(${quote(`%${flags}${spec}${kind}`)},x)`,
      );
      queries.push(`SELECT ${calls.join(",")} FROM v ORDER BY id`);
    }
  queries.push(
    "SELECT format('%f|%g|%e'),format('%.*f',-3,2.5),format('%*.*f',-9,2,1.25),format('%.*g',4,1234567)",
    "SELECT format('%.0f',0.5),format('%.0f',1.5),format('%.0f',-0.5),format('%#.0f',-0.4),format('%#.1f',-0.04),format('%#.1f',-0.05),format('%#+.1f',-0.04)",
    "SELECT format('%!.17g',0.1),format('%!.17g',49.47),format('%!.17g',1e23),format('%!.20e',0.1),format('%!f',2.0),format('%!.0e',5.0)",
  );
  await assertPinnedVersionsAgree(queries.slice(-3));
  await assertPinnedVersionsAgree(
    queries.slice(0, -3),
    [...schema, ...seed],
  );
  await compareSixQueries(queries, schema, seed);
});

test("float format digits agree with both pinned SQLite versions on pseudo-random doubles", async () => {
  const native = new NodeDatabase(":memory:");
  const sqlite = await sqlite3InitModule();
  const official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  const db = new MoonDatabase();
  try {
    // xorshift32: exact 32-bit words, so every mantissa bit varies.
    let state = 20261217;
    const word = () => {
      let x = state;
      x ^= x << 13;
      x ^= x >>> 17;
      x ^= x << 5;
      state = x >>> 0;
      return state;
    };
    const random = () => word() / 2 ** 32;
    const bits = new DataView(new ArrayBuffer(8));
    const values: number[] = [];
    while (values.length < 120) {
      bits.setUint32(0, word());
      bits.setUint32(4, word());
      const raw = bits.getFloat64(0);
      if (Number.isFinite(raw)) values.push(raw);
      const decimal = Number(
        (random() * 10 ** Math.floor(random() * 30 - 12)).toPrecision(
          1 + Math.floor(random() * 17),
        ),
      );
      values.push(random() < 0.3 ? -decimal : decimal);
    }
    const specs: string[] = [];
    for (const flags of ["", "-", "+", "#", "0", "!", ",", "#!", "-+#0!,"])
      for (const width of ["", "25"])
        for (const precision of ["", ".0", ".2", ".5", ".14", ".15", ".16", ".17", ".18", ".25"])
          for (const kind of ["f", "e", "g"])
            specs.push(`%${flags}${width}${precision}${kind}`);
    for (const value of values) {
      const sql =
        "SELECT " +
        specs.map((spec) => `format('${spec}',x)`).join(",") +
        ` FROM (SELECT ${value.toExponential(16)} AS x)`;
      const expected = nativeValues(native, sql);
      assert.deepEqual(official.values(sql), expected, `3.54.1: ${value}`);
      assert.deepEqual(db.values(sql), expected, `sqlike: ${value}`);
    }
  } finally {
    db.close();
    native.close();
    official.raw.close();
  }
});

test("format ordinal, last sign flag and %#q/%#Q escapes match native SQLite on six paths", async () => {
  const queries: string[] = [];
  const ordinals = ["-1", "0", "1", "2", "3", "4", "11", "12", "13", "21", "22", "23", "101", "111", "112", "1234", "-11", "-9223372036854775808", "9223372036854775807", "'x'", "NULL", "2.7"];
  for (const flags of ["", "+", " ", "-", "0", "#", ",", "!", "08", "-8", "+08", " 8", ",8"])
    queries.push(
      `SELECT ${ordinals.map((v) => `format('%${flags}r',${v})`).join(",")}`,
    );
  for (const flags of ["+ ", " +", "+  +", " + ", "+ 08", " +08"])
    queries.push(
      `SELECT ${["d", "i", "u", "x", "f", "g", "e"].flatMap((k) => ["-5", "0", "5", "1.5", "9e999", "-9e999"].map((v) => `format('%${flags}${k}',${v})`)).join(",")}`,
    );
  const texts = ["", "a", "a'b", "a\\b", "a\nb", "\t", "\x1f\x01", "a\\nb", "あ\x07い", "'\\'", "x\x7fy"];
  for (const spec of ["#q", "#Q", "#w", "#.2q", "#.2Q", "#!.2q", "#!.2Q", "#10Q", "#-12q", "#!8Q"])
    queries.push(
      // Byte precision would split a UTF-8 character, which SQLike rejects.
      `SELECT ${texts
        .filter((s) => !/\.2[qQ]$/.test(spec) || spec.includes("!") || !s.includes("あ"))
        .map((s) => `format('%${spec}',${quote(s)})`)
        .join(",")},format('%${spec}',NULL),format('%${spec}','a'||char(0)||'\n')`,
    );
  for (const value of ["9e999", "-9e999"])
    queries.push(
      `SELECT ${["%f", "%05f", "%010.2f", "%+010e", "%010g", "%0g", "% 015G", "%-10f", "%#0g", "%!0e", "%,05f", "%5f", "%-+8f", "% f", "%0.0f"].map((s) => `format('${s}',${value})`).join(",")}`,
    );
  await assertPinnedVersionsAgree(queries);
  await compareSixQueries(queries);
});

test("float format near the output limit matches native SQLite and rejects past it atomically", () => {
  const native = new NodeDatabase(":memory:");
  const db = new MoonDatabase();
  try {
    for (const sql of [
      "SELECT format('%.1048000f',1.5)",
      "SELECT format('%1048570.3e',-2.5)",
      "SELECT format('%,.1048000f',1e300)",
      "SELECT format('%.1048576g',0.1)",
      "SELECT length(format('%01048576f',9e999))",
    ])
      assert.deepEqual(db.values(sql), nativeValues(native, sql), sql);
    db.run("CREATE TABLE t(v TEXT)");
    for (const expression of [
      "format('%.1048576f',1)",
      "format('%.1048577g',1)",
      "format('%1048577f',1)",
      "format('x%01048576f',9e999)",
      "format('%.1048570f%.10f',1,1)",
    ]) {
      assert.throws(
        () => db.run(`INSERT INTO t VALUES(${expression})`),
        (error: unknown) =>
          error instanceof Error && /format output limit/.test(error.message),
        expression,
      );
      assert.deepEqual(db.values("SELECT * FROM t"), []);
    }
  } finally {
    db.close();
    native.close();
  }
});
