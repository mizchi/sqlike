import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import { compareSixQueries } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { MoonDatabase, type MoonSqlRuntime } from "../adapters/moon-database.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";

// SQLite 3.53.4 and 3.54.1 read a decimal text with sqlite3AtoF: the digits
// go into an unsigned 64-bit significand while it is below (2^64 - 10) / 10,
// later digits are dropped without rounding, and the exponent stops at 10000
// once a digit would take it past that. The kept significand and power of ten
// are then rounded correctly. Literals, CAST, column affinity, arithmetic,
// comparisons, JSON numbers and aggregates all read text this way.
const long = "9007199254740993.0000001";
const one = "1.00000000000000011102230246251565404236316680908203125000001";
const zeros = (n: number) => "0".repeat(n);
const hex = (s: string) => Buffer.from(s).toString("hex");
const schema = ["CREATE TABLE r(id INTEGER PRIMARY KEY, x REAL, n NUMERIC, i INTEGER, t TEXT, b)"];
const queries = [
  // The 20th significant digit and later ones are dropped.
  `SELECT CAST('${long}' AS REAL), ${long}, -${long}, CAST('-${long}' AS REAL)`,
  "SELECT CAST('3500000000000000.2500001' AS REAL), 3500000000000000.2500001, CAST('3500000000000000.25' AS REAL)",
  `SELECT '${long}' + 0, '${long}' * 1, -'${long}', abs('-${long}'), '${long}' > 9007199254740992.0, '${long}' = 9007199254740992.0`,
  `SELECT CAST('  ${long}  ' AS REAL), CAST('${long}abc' AS REAL), CAST(CAST('${long}' AS BLOB) AS REAL), CAST(x'${hex(long)}' AS REAL)`,
  // Half of the smallest subnormal, and the largest finite value plus half an ulp.
  "SELECT CAST('2.4703282292062327208828439643411068618252990130716238221279284125033775364e-324' AS REAL), CAST('2.47032822920623272088284396434110686182529901307162382212792841250337753641e-324' AS REAL), 2.47032822920623272088284396434110686182529901307162382212792841250337753641e-324",
  "SELECT CAST('1.7976931348623158079372897140530341507993413271003782693617377898044496829276475e308' AS REAL), CAST('1.79769313486231580793728971405303415079934132710037826936173778980444968292764751e308' AS REAL), 1.79769313486231580793728971405303415079934132710037826936173778980444968292764751e308",
  // The significand stops at the first value not below 1844674407370955160:
  // after 19 digits here, after 20 below (the kept digits are a midpoint).
  "SELECT CAST('1844674407370955392.5' AS REAL), -1844674407370955392.5, CAST('1844674407370954880.0001' AS REAL), 1844674407370954880.0001",
  `SELECT CAST('18446744073709551599.9' AS REAL), CAST('1844674407370955159${"9".repeat(30)}' AS REAL), CAST('-1844674407370955159${"9".repeat(30)}e-30' AS REAL)`,
  // Dropped zeros keep the value; a long exponent stops at 10000.
  `SELECT CAST('0.${zeros(10006)}1e10010' AS REAL), CAST('1${zeros(10006)}e-10010' AS REAL), CAST('0.${zeros(10006)}1e100000' AS REAL), CAST('1${zeros(20000)}e-100000' AS REAL), CAST('1e100000' AS REAL), CAST('1e-100000' AS REAL), CAST('1e00000000000000000000000002' AS REAL)`,
  `SELECT CAST('-0.${zeros(400)}e-99999999' AS REAL), CAST('${"9".repeat(400)}' AS REAL), CAST('0.${"9".repeat(400)}' AS REAL), CAST('${"9".repeat(400)}e-400' AS REAL), CAST('1${zeros(400)}e-700' AS REAL)`,
  // Integer-looking text outside int64 is read the same way.
  "SELECT 123456789012345678901234567890, CAST('123456789012345678901234567890' AS REAL), CAST('12345678901234567890123' AS NUMERIC), typeof(CAST('12345678901234567890123' AS NUMERIC)), 18446744073709551616",
  // JSON numbers.
  `SELECT json_extract('[${long}]', '$[0]'), json_extract('{"a":12345678901234567890123}', '$.a'), json_extract('[-${long}e-2]', '$[0]'), json_extract('[${one}]', '$[0]')`,
  `SELECT value, type FROM json_each('[${long}, 12345678901234567890123, ${one}]')`,
  // Aggregates, printf and round() read the same REAL.
  `SELECT sum(x), total(x), avg(x), max(x + 0) FROM (SELECT '${long}' AS x UNION ALL SELECT '${one}')`,
  `SELECT printf('%!.20g', CAST('${long}' AS REAL)), printf('%!.20g', '${one}'), round('${long}', 2), printf('%d', '${long}')`,
  // Column affinity on write, then comparisons with text.
  `INSERT INTO r VALUES(1, '${long}', '${long}', '${long}', '${long}', '${long}')`,
  "INSERT INTO r VALUES(2, '12345678901234567890123', '12345678901234567890123', '12345678901234567890123', '12345678901234567890123', 12345678901234567890123)",
  `INSERT INTO r VALUES(3, '${one}', '3500000000000000.2500001', '3500000000000000.2500001', 0, 0)`,
  "UPDATE r SET b = '3500000000000000.2500001' + 0 WHERE id = 3",
  "SELECT id, x, typeof(x), n, typeof(n), i, typeof(i), t, b, typeof(b) FROM r ORDER BY id",
  "SELECT id FROM r WHERE x > '9007199254740992.5' ORDER BY id",
  `SELECT id FROM r WHERE x = '${long}' ORDER BY id`,
  `SELECT id FROM r WHERE t = ${long} ORDER BY id`,
  "SELECT printf('%!.20g', x), printf('%!.20g', n), printf('%!.20g', i), printf('%!.20g', b) FROM r ORDER BY id",
];

test("decimal text with more than 19 significant digits reads as SQLite does on six paths", async () => {
  await compareSixQueries(queries, schema);
});

test("decimal text: SQLite 3.53.4 and 3.54.1 agree on every query", async () => {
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
});

// Decimal texts near the midpoint of two adjacent doubles, where the dropped
// digits decide the rounding, and long random digit strings, written in the
// forms SQL accepts. Each is compared as CAST of text and as a literal.
function decimalTexts(count: number): string[] {
  // xorshift32: exact 32-bit words, so every mantissa bit varies.
  let state = 20261224;
  const word = () => {
    let x = state;
    x ^= x << 13;
    x ^= x >>> 17;
    x ^= x << 5;
    state = x >>> 0;
    return state;
  };
  const below = (n: number) => word() % n;
  const render = (digits: string, e10: number) => {
    const form = below(10);
    if (form < 3) return `${digits[0]}.${digits.slice(1)}e${e10}`;
    if (form < 6 && e10 > -30 && e10 < 40) {
      if (e10 < 0) return `0.${zeros(-e10 - 1)}${digits}`;
      const fraction = digits.slice(e10 + 1);
      return digits.slice(0, e10 + 1).padEnd(e10 + 1, "0") + (fraction ? `.${fraction}` : "");
    }
    const k = below(digits.length + 1);
    return k === 0
      ? `.${digits}e${e10 + 1}`
      : `${digits.slice(0, k)}.${digits.slice(k)}e${e10 - k + 1}`;
  };
  const texts: string[] = [];
  while (texts.length < count) {
    let digits: string;
    let e10: number;
    if (below(10) < 6) {
      // The midpoint (2m + 1) * 2^(e - 1) of a finite double m * 2^e and the next one.
      const hi = below(10) === 0 ? below(0x100000) : 0x100000 + below(0x7fefffff - 0x100000);
      const raw = (BigInt(hi) << 32n) | BigInt(word());
      const exponent = Number(raw >> 52n);
      const fraction = raw & ((1n << 52n) - 1n);
      const mantissa = exponent === 0 ? fraction : fraction | (1n << 52n);
      const power = (exponent === 0 ? -1074 : exponent - 1075) - 1;
      const odd = 2n * mantissa + 1n;
      const scaled = power >= 0 ? odd << BigInt(power) : odd * 5n ** BigInt(-power);
      const exact = scaled.toString();
      e10 = exact.length - 1 - Math.max(0, -power);
      const keep = [18, 19, 20, 21, 22, 25, 30, 40, exact.length][below(9)];
      digits = exact.slice(0, keep);
      if (below(2) === 0) digits += String(below(10)).repeat(below(4));
      if (below(10) < 3)
        digits = (BigInt(digits) + (below(2) === 0 ? 1n : -1n)).toString().padStart(digits.length, "0");
      const lead = digits.length - digits.replace(/^0+/, "").length;
      digits = digits.slice(lead) || "1";
      e10 -= lead;
    } else {
      const length = 19 + below(27);
      digits = String(1 + below(9));
      while (digits.length < length) digits += String(below(10));
      e10 = below(641) - 330;
    }
    let text = render(digits, e10);
    if (below(20) === 0) text = zeros(1 + below(30)) + text;
    if (below(5) === 0) text = "-" + text;
    texts.push(text);
  }
  return texts;
}

test("decimal text near rounding midpoints matches both pinned SQLite versions on JS and Wasm", async () => {
  const native = new NodeDatabase(":memory:");
  const sqlite = await sqlite3InitModule();
  const official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  const wasm = (
    await WebAssembly.instantiate(
      readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"),
      {},
      { builtins: ["js-string"], importedStringConstants: "_" },
    )
  ).instance.exports as unknown as MoonSqlRuntime;
  const engines = [new MoonDatabase(), new MoonDatabase(undefined, undefined, wasm)];
  try {
    const texts = decimalTexts(3000);
    for (let i = 0; i < texts.length; i += 100) {
      const chunk = texts.slice(i, i + 100);
      for (const sql of [
        `SELECT ${chunk.map((s) => `CAST('${s}' AS REAL)`).join(", ")}`,
        `SELECT ${chunk.map((s) => `CAST(${s} AS REAL)`).join(", ")}`,
      ]) {
        const [expected = []] = nativeValues(native, sql);
        assert.deepEqual(official.values(sql), [expected], `3.54.1: ${sql.slice(0, 200)}`);
        for (const [k, db] of engines.entries()) {
          const [got = []] = db.values(sql);
          for (const [j, value] of expected.entries())
            assert.ok(Object.is(got[j], value), `${k ? "wasm" : "js"}: ${chunk[j]} gave ${got[j]}, SQLite ${value}`);
        }
      }
    }
  } finally {
    for (const db of engines) db.close();
    native.close();
    official.raw.close();
  }
});
