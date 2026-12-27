import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";
import sqlite3InitModule from "@sqlite.org/sqlite-wasm";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import { compareSixQueries, sixPaths } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { aotValue } from "../src/aot-values.ts";
import { MoonDatabase, type MoonSqlRuntime } from "../adapters/moon-database.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { WasmDatabase } from "../adapters/wasm-database.ts";

// date(), time(), datetime(), julianday(), unixepoch() and strftime() follow
// SQLite's date.c: a julian day in milliseconds plus broken-down fields, each
// valid or not, so rounding, day-of-month overflow and fractional seconds come
// out as in SQLite 3.53.4 and 3.54.1.
const schema = ["CREATE TABLE ev(id INTEGER PRIMARY KEY, at TEXT, jd REAL, ux INTEGER, m TEXT)"];
const seed = [
  "INSERT INTO ev VALUES(1, '2024-02-29 23:59:59.999', 2460370.5, 1709251199, '+1 month')",
  "INSERT INTO ev VALUES(2, '1969-12-31T23:59:59Z', 2440587.4999, -1, 'start of year')",
  "INSERT INTO ev VALUES(3, '12:34:56.7895 -05:30', 0, 253402300799, '-0001-11-30 12:34')",
  "INSERT INTO ev VALUES(4, ' 2460000.25 ', 5373484.4999, 10000000000, 'weekday 0')",
  "INSERT INTO ev VALUES(5, NULL, NULL, NULL, NULL)",
];
const queries = [
  // Time values: YYYY-MM-DD, an optional time after spaces or T, a time zone.
  "SELECT datetime('2026-01-05'), datetime('2026-01-05 03:04'), datetime('2026-01-05T03:04:05'), datetime('2026-01-05 03:04:05.678'), datetime('2026-01-05 T 03:04:05'), datetime('2026-1-05')",
  "SELECT datetime('2026-01-05 03:04:05+09:00'), datetime('2026-01-05 03:04:05 -05:30'), datetime('2026-01-05 03:04:05Z'), datetime('2026-01-05 03:04:05 z '), datetime('2026-01-05 03:04:05+15:00'), datetime('2026-01-05 03:04:05+5:00'), datetime('2026-01-05+01:00'), datetime('2026-01-05 03:04 +00:00')",
  "SELECT time('12:34'), time('12:34:56'), time('12:34:59.9999'), datetime('12:34:56'), julianday('00:00'), time('12:60'), time('25:00'), time('12:34:5')",
  "SELECT time('12:34:56.7895', 'subsec'), strftime('%f', '12:34:59.9999'), datetime('2026-01-01 00:00:00.', 'subsec'), datetime('2026-01-01 00:00:00.5x'), datetime('2026-01-01 00:00:00.0004', 'subsec')",
  // Long fractions that both versions read the same way.
  `SELECT time('12:34:56.${"1".repeat(309)}'), time('12:34:56.${"9".repeat(308)}'), time('12:34:56.${"0".repeat(400)}'), time('12:34:56.${"1".repeat(310)}x')`,
  // Numbers are julian days; text is read as a number with sqlite3AtoF.
  "SELECT datetime(2460000.5), datetime('2460000.5'), datetime(' 2460000.5 '), datetime('+2460000.5'), datetime('.5e7'), datetime('5.'), julianday(0), datetime(-1), datetime(5373484.5), datetime(1700000000)",
  "SELECT datetime(x'323032362d30312d3031'), datetime('2026-01-01' || char(0) || 'x'), strftime('%Y' || char(0) || '%m', '2026-03-01'), date('2026-03-01', '+1 day' || char(0) || 'junk')",
  "SELECT datetime('-0100-03-01'), date('0000-01-01'), date('9999-12-31'), date('9999-12-31', '+1 day'), date('-4713-11-24'), date('-4713-11-23'), julianday('-4713-11-24 12:00:00'), date('10000-01-01')",
  "SELECT datetime('2023-02-31'), date('2023-02-29'), date('2024-02-30'), date('2023-04-31'), date('2023-02-31', '+0 days'), date('2024-02-31', 'floor'), date('2024-02-31', 'ceiling')",
  // NNN units, with months and years on the calendar and the rest in milliseconds.
  "SELECT datetime('2026-01-31 10:00', '+1 month'), datetime('2026-01-31 10:00', '+1 month', 'floor'), datetime('2026-01-31', '-1.5 months'), datetime('2024-02-29', '+1 year'), datetime('2024-02-29', '+1 year', 'floor'), datetime('2024-02-29', '+1 year', 'ceiling'), datetime('2026-06-15', '+2.75 years')",
  "SELECT datetime('2026-01-01', '+0.0005 seconds', 'subsec'), datetime('2026-01-01', '-0.0005 seconds', 'subsec'), datetime('2026-01-01', '+1.5 hours'), datetime('2026-01-01', '90 minutes'), datetime('2026-01-01', '+1 DAYS'), datetime('2026-01-01', '+1  days'), datetime('2026-01-01', '1e1 days'), datetime('2026-01-01', '.5 hour'), datetime('2026-01-01', '5. days'), datetime('2026-01-01', '+1 day 2 hours')",
  "SELECT datetime('2026-01-01', '+176545 months'), datetime('2000-01-01', '-176545 months'), datetime('2026-01-01', '+176546 months'), datetime('2000-01-01', '+5373484 days'), datetime('2000-01-01', '-5373485 days'), datetime('2000-01-01', '+14712 years'), datetime('2000-01-01', '-4000 years')",
  // (+|-)HH:MM[:SS[.FFF]] and (+|-)YYYY-MM-DD[ HH:MM[:SS[.FFF]]].
  "SELECT datetime('2026-01-01 10:00', '+09:00'), datetime('2026-01-01 10:00', '-05:30'), datetime('2026-01-01 10:00', '+01:30:15.5', 'subsec'), datetime('2026-01-01 10:00', '23:59'), datetime('2026-01-01 10:00', '+12:60')",
  "SELECT datetime('2026-06-15 10:00', '+0001-02-03'), datetime('2026-06-15 10:00', '-0001-11-30 12:34'), datetime('2026-06-15 10:00', '+00001-00-00'), datetime('2026-06-15 10:00', '0001-00-00'), datetime('2026-06-15 10:00', '+0001-12-00'), datetime('2026-06-15 10:00', '+0001-00-31'), datetime('2026-03-31', '-0000-01-00')",
  "SELECT date('2026-05-17', 'start of month'), date('2026-05-17', 'start of year'), datetime('2026-05-17 10:20', 'start of day'), date('2026-05-17', 'start of week'), date('2026-05-17', 'weekday 0'), date('2026-05-17', 'weekday 1'), date('2026-05-17', 'weekday 1.0'), date('2026-05-17', 'weekday 1e0'), date('2026-05-17', 'weekday 7'), date('2026-05-17', 'weekday 2.5'), date('2026-05-17', 'weekday -0')",
  "SELECT datetime(1700000000.123, 'unixepoch', 'subsec'), datetime(1700000000, 'auto'), datetime(2460000.5, 'auto'), datetime(2460000.5, 'julianday'), datetime(1700000000, 'julianday'), datetime('2026-01-01', 'unixepoch'), datetime(1700000000, '+1 day', 'unixepoch'), datetime(-210866760000, 'auto'), datetime(253402300800, 'auto'), datetime(1700000000, 'subsecond', 'unixepoch')",
  // utc of a time already in UTC changes nothing.
  "SELECT datetime('2026-01-01 10:00Z', 'utc'), datetime('2026-01-01 10:00+00:00', 'utc'), datetime('2026-01-01 10:00+09:00', 'utc'), datetime('2026-01-01 10:00Z', 'UTC', 'utc')",
  "SELECT datetime('2026-01-01', 'bogus'), datetime('2026-01-01', ''), datetime('2026-01-01', 'auto', 'auto'), datetime('2026-01-01', NULL), datetime(NULL, 'localtime'), datetime('2026-01-01', 'end of week'), datetime('2026-01-01', NULL, 'end of month')",
  // Output formats.
  "SELECT strftime('%d|%e|%f|%F|%G|%g|%H|%k|%I|%j|%J|%l|%m|%M|%p|%P|%R|%s|%S|%T|%u|%w|%U|%V|%W|%Y|%%', '2026-01-05 13:04:05.678')",
  "SELECT strftime('%I %l %p', '2026-01-05 00:30'), strftime('%I %l %P', '2026-01-05 12:30'), strftime('%s', '1969-12-31 23:59:59.5', 'subsec'), strftime('%s', '1969-12-31 23:59:59.5'), strftime('%F %Y %G %g', '-0100-03-01'), strftime('%V %G %g', '2021-01-01'), strftime('%V %G', '2019-12-30'), strftime('%U %W %j', '2026-12-31')",
  "SELECT strftime('%', '2026-01-01'), strftime('%q', '2026-01-01'), strftime('', '2026-01-01'), strftime(NULL, '2026-01-01'), strftime('%Y', NULL), strftime(), strftime('%J', '2000-01-01 12:00:00.001'), strftime('%J', 0), strftime('%f', 5373484.4999)",
  "SELECT datetime('2026-01-01 10:00:00.9995', 'subsec'), time('10:00:59.9995', 'subsec'), datetime('2026-01-01 23:59:59.9999', 'subsec'), unixepoch('2026-01-01 00:00:00.123', 'subsec'), unixepoch('2026-01-01 00:00:00.123'), julianday('2026-01-01 00:00:00.123'), unixepoch('1969-12-31 23:59:59.999')",
  "SELECT typeof(julianday('2026-01-01')), typeof(unixepoch('2026-01-01')), typeof(unixepoch('2026-01-01', 'subsec')), typeof(date('x')), typeof(strftime())",
  "SELECT id, datetime(at), date(jd), time(ux, 'unixepoch'), datetime(at, m), strftime('%Y-%m-%dT%H:%M:%f', at, 'subsec'), unixepoch(at), julianday(ux, 'auto') FROM ev ORDER BY id",
];

test("date and time functions match SQLite on six paths", async () => {
  await compareSixQueries(queries, schema, seed);
});

test("date and time functions: SQLite 3.53.4 and 3.54.1 agree on every query", async () => {
  const native = new NodeDatabase(":memory:");
  const sqlite = await sqlite3InitModule();
  const official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  try {
    for (const sql of [...schema, ...seed]) {
      native.raw.exec(sql);
      official.raw.exec(sql);
    }
    for (const sql of queries) assert.deepEqual(official.values(sql), nativeValues(native, sql), sql);
  } finally {
    native.close();
    official.raw.close();
  }
});

// SQLite 3.54 reads hour 24 as the next midnight and rejects 24:MM other than
// 24:00, adds "end of day / month / year", and moves backwards on "weekday"
// with a minus sign. Where the two versions give different results, SQLike
// fails instead of picking one.
const versioned = [
  "SELECT time('24:00')",
  "SELECT datetime('2026-01-10 24:00')",
  "SELECT datetime('2026-01-10 24:00:30')",
  "SELECT datetime('2026-01-10', '+24:30')",
  "SELECT date('2026-01-31', 'end of month')",
  "SELECT datetime('2026-01-31 10:00', 'END OF DAY')",
  "SELECT date('2026-01-07', 'weekday -3')",
  "SELECT date('2026-01-07', 'weekday -0')",
  "SELECT date('2026-01-07', 'weekday 1e-0')",
];
// A fraction of a second whose digits overflow a double makes the seconds
// NaN, and C's conversion to an integer then depends on the CPU: INT64_MIN on
// x86-64 (3.53.4 here), 0 in WASM (3.54.1). SQLike fails, also after
// 'start of day', where both give the same value.
const overflowed = [
  `SELECT time('12:34:56.${"1".repeat(310)}')`,
  `SELECT datetime('2026-01-01', '+12:34:56.${"1".repeat(310)}')`,
  `SELECT datetime('2026-01-01 12:34:56.${"9".repeat(309)}', 'start of day')`,
];
// localtime, and utc of a time not known to be UTC, need the host time zone.
const zoned = [
  "SELECT datetime('2026-01-01', 'localtime')",
  "SELECT datetime('2026-01-01 10:00Z', 'localtime')",
  "SELECT datetime('2026-01-01', 'utc')",
  "SELECT datetime(1700000000, 'unixepoch', 'UTC')",
];

test("date and time functions fail where SQLite versions or the host time zone decide", async () => {
  const native = new NodeDatabase(":memory:");
  const sqlite = await sqlite3InitModule();
  const official = new WasmDatabase(sqlite, new sqlite.oo1.DB(":memory:"));
  const steps = [...versioned, ...overflowed, ...zoned].map((sql, i) => ({ name: `q${i}`, sql }));
  const paths = await sixPaths([], steps);
  try {
    for (const sql of versioned) assert.notDeepEqual(official.values(sql), nativeValues(native, sql), sql);
    if (process.arch === "x64")
      for (const sql of overflowed.slice(0, 2))
        assert.notDeepEqual(official.values(sql), nativeValues(native, sql), sql);
    assert.deepEqual(official.values(overflowed[2]!), nativeValues(native, overflowed[2]!));
    for (const sql of zoned) assert.notEqual(nativeValues(native, sql)[0]![0], null, sql);
    for (const step of steps) {
      const expected = !zoned.includes(step.sql)
        ? /^unsupported SQL: .* differs across SQLite versions$/
        : /^unsupported date and time modifier: (localtime|utc)$/;
      for (const [i, path] of paths.entries())
        await assert.rejects(path.execute(step.name), { message: expected }, `${i}: ${step.sql}`);
    }
  } finally {
    native.close();
    official.raw.close();
    await Promise.all(paths.map((p) => p.close()));
  }
});

// 'now', 'subsec' and no time value at all read the statement's clock.
test("date and time functions read the clock the host supplies", () => {
  const db = js.database_open();
  assert.equal(js.database_set_clock(db, "1767225600123"), "{}");
  const rows = JSON.parse(
    js.database_query_values(
      db,
      "SELECT date(), time(), datetime('NOW'), datetime('now', 'subsec'), unixepoch('subsec'), unixepoch(), strftime('%s %f'), datetime('subsecond'), julianday('now'), datetime('now', 'utc')",
      "[]",
    ),
  ).rows.map((row: unknown[]) => row.map((v) => aotValue(v as never)));
  assert.deepEqual(rows, [
    [
      "2026-01-01",
      "00:00:00",
      "2026-01-01 00:00:00",
      "2026-01-01 00:00:00.123",
      1767225600.123,
      1767225600n,
      "1767225600 00.123",
      "2026-01-01 00:00:00.123",
      2461041.5000014235,
      "2026-01-01 00:00:00",
    ],
  ]);
});

// Seeded time values, modifiers and formats, compared with both pinned SQLite
// versions on the JS and Wasm engines.
function dateQueries(count: number): string[] {
  let state = 20261227;
  const word = () => {
    let x = state;
    x ^= x << 13;
    x ^= x >>> 17;
    x ^= x << 5;
    state = x >>> 0;
    return state;
  };
  const below = (n: number) => word() % n;
  const pick = <T>(items: T[]): T => items[below(items.length)]!;
  const d2 = (n: number) => String(below(n)).padStart(2, "0");
  const frac = () => pick(["", "", `.${String(below(1000)).padStart(3, "0")}`, `.${String(below(1e6)).padStart(6, "0")}`, ".9995", ".0005", `.${"9".repeat(1 + below(8))}`, "."]);
  const zone = () => pick(["", "", "", "Z", " z", "+05:00", "-08:30", " +00:00", "+14:00", "+15:00", " ", "x"]);
  const year = () => pick([String(1900 + below(200)), String(below(10000)).padStart(4, "0"), `-${String(below(4714)).padStart(4, "0")}`, "9999", "-4713"]);
  const hour = () => pick([d2(24), d2(24), "24", "25"]);
  const time = () => `${hour()}:${d2(60)}${pick(["", `:${d2(60)}${frac()}`, ":60"])}${zone()}`;
  const date = () => `${year()}-${pick([String(1 + below(12)).padStart(2, "0"), "00", "13"])}-${pick([String(1 + below(28)).padStart(2, "0"), "29", "30", "31", "32"])}`;
  const value = () =>
    pick([
      () => `'${date()}${pick([" ", "T", "  "])}${time()}'`,
      () => `'${date()}${zone()}'`,
      () => `'${time()}'`,
      () => `'${pick([" ", ""])}${((word() / 2 ** 32) * 5373490).toFixed(below(9))}${pick([" ", ""])}'`,
      () => ((word() / 2 ** 32) * 5373490).toFixed(below(6)),
      () => String(below(2000000000) - 300000000),
      () => pick(["0", "-1", "5373484.4999", "5373484.5", "253402300799", "-210866760000", "'abc'", "''"]),
    ])();
  const number = () =>
    pick(["+", "-", ""]) +
    pick([String(below(100)), ((word() / 2 ** 32) * 100).toFixed(below(7)), "0.5", "1.5", "86399.9995", "0.0005", "1e1", ".5", "5.", "176545", "176546", "14712", "14713", "5373485"]);
  const modifier = () =>
    pick([
      () => `${number()}${pick([" ", "  ", ""])}${pick(["day", "days", "hour", "hours", "minute", "minutes", "second", "seconds", "month", "months", "year", "years", "Days", "weeks"])}`,
      () => `weekday ${pick(["0", "1", "3", "6", "7", "1.0", "1e0", "2.5", "-1", "-0", "-6", "3e-0", " -2 "])}`,
      () => pick(["start of day", "start of month", "start of year", "START OF MONTH", "subsec", "subsecond", "floor", "ceiling", "auto", "julianday", "unixepoch", "end of day", "end of month", "end of year", "localtime", "utc", "bogus"]),
      () => `${pick(["+", "-", ""])}${hour()}:${d2(60)}${pick(["", `:${d2(60)}${frac()}`])}`,
      () => `${pick(["+", "-", ""])}${pick([String(below(50)).padStart(4, "0"), String(below(50)).padStart(5, "0")])}-${pick([d2(12), "12"])}-${pick([d2(31), "31"])}${pick(["", "", ` ${hour()}:${d2(60)}`, ` ${hour()}:${d2(60)}:${d2(60)}${frac()}`, "x"])}`,
    ])();
  const specs = "defFGgHkIjJlmMpPRsSTuwUVWY%".split("");
  const format = () => Array.from({ length: 1 + below(6) }, () => pick([`%${pick(specs)}`, `%${pick(specs)}`, "-", " ", "%q"])).join("");
  const out: string[] = [];
  while (out.length < count) {
    const args = [value(), ...Array.from({ length: below(4) }, () => `'${modifier()}'`)].join(", ");
    const name = pick(["datetime", "date", "time", "julianday", "unixepoch", "strftime"]);
    out.push(name === "strftime" ? `SELECT strftime('${format()}', ${args})` : `SELECT ${name}(${args})`);
  }
  return out;
}

test("seeded date and time calls match both pinned SQLite versions on JS and Wasm", async () => {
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
  const run = (read: () => unknown) => {
    try {
      return { rows: read() };
    } catch (error) {
      return { error: (error as Error).message };
    }
  };
  const text = (v: unknown) => JSON.stringify(v, (_k, x) => (typeof x === "bigint" ? `${x}n` : x));
  const refusal = /^unsupported (SQL: .* differs across SQLite versions|date and time modifier: (localtime|utc))$/;
  let same = 0;
  try {
    const sqls = dateQueries(3000);
    for (const sql of sqls) {
      const expected = run(() => nativeValues(native, sql));
      const versions = isDeepStrictEqual(run(() => official.values(sql)), expected);
      for (const [k, db] of engines.entries()) {
        const got = run(() => db.values(sql));
        if (versions && "rows" in got) {
          assert.deepEqual(got, expected, `${k ? "wasm" : "js"}: ${sql}`);
          if (k === 0) same++;
        } else assert.match(got.error ?? "", refusal, `${k ? "wasm" : "js"}: ${sql} gave ${text(got)}, SQLite ${text(expected)}`);
      }
    }
    // Refusals stay the exception: most calls give SQLite's value.
    assert.ok(same > sqls.length * 0.8, `${same} of ${sqls.length}`);
  } finally {
    for (const db of engines) db.close();
    native.close();
    official.raw.close();
  }
});
