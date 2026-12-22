// random(), randomblob(), PRAGMA user_version and PRAGMA journal_mode against
// native SQLite. Random values differ between runs, so the queries compare what
// SQLite fixes about them: types, lengths, which reads share one value and
// which are distinct, and the order of sorted output. A value pair that could
// collide by chance has a probability of at most 2^-64 here.
//
// SQLike computes a non-correlated subquery once per statement, as SQLite does.
// Where SQLite would copy a random() result column into each read of it (a
// flattened FROM subquery, view or CTE), SQLike rejects the statement instead
// of choosing one of the values. Hosts key the source with 44 bytes of Web
// Crypto entropy; a runtime nobody keyed rejects random() and randomblob().
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import * as js from "../_build/js/release/build/mizchi/sqlike/full/full.js";
import * as nativeAot from "../_build/js/release/build/mizchi/sqlike/experimental-aot-typed/experimental-aot-typed.js";
import { compareSixQueries, sixPaths } from "./compatibility/six-paths.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { buildCatalog } from "../scripts/aot-compiler.ts";
import { openNativeCompiled } from "../src/sqlike-native-runtime.ts";
import { aotValue } from "../src/aot-values.ts";
import { seedRandom } from "../src/sqlike-random.ts";
import type { Value } from "../src/contract.ts";

type Full = typeof js;
const fullWasm = async () =>
  (
    await WebAssembly.instantiate(
      readFileSync("_build/wasm-gc/release/build/mizchi/sqlike/full/full.wasm"),
      {},
      { builtins: ["js-string"], importedStringConstants: "_" },
    )
  ).instance.exports as unknown as Full;
const wasm = await fullWasm();
for (const r of [js, wasm]) seedRandom(r, r.database_seed_random);
const runtimes = [
  ["JS", js],
  ["Wasm", wasm],
] as const;

function run(r: Full, db: ReturnType<Full["database_open"]>, sql: string) {
  const res = JSON.parse(
    r.database_is_readonly(sql)
      ? r.database_query_values(db, sql, "[]")
      : r.database_exec(db, sql, "[]", false),
  );
  if (res.error) throw Error(res.error);
  return res.rows.map((row: Value[] | Record<string, Value>) =>
    (Array.isArray(row) ? row : Object.values(row)).map((v) =>
      aotValue(v as never),
    ),
  ) as Value[][];
}

// Native SQLite and the plain SQL runtime on JS and Wasm, statement by
// statement: the same rows, or an error on both.
function compareFull(steps: string[], schema: string[] = []) {
  for (const [name, r] of runtimes) {
    const native = new NodeDatabase(":memory:");
    const db = r.database_open();
    try {
      for (const sql of schema) {
        native.raw.exec(sql);
        run(r, db, sql);
      }
      for (const sql of steps) {
        let expected: Value[][] | Error;
        try {
          expected = nativeValues(native, sql);
        } catch (error) {
          expected = error as Error;
        }
        if (expected instanceof Error)
          assert.throws(() => run(r, db, sql), Error, `${name}: ${sql}`);
        else assert.deepEqual(run(r, db, sql), expected, `${name}: ${sql}`);
      }
    } finally {
      native.close();
    }
  }
}

const rows = 40;
const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY, r)",
  "CREATE TABLE u(v)",
  "CREATE TABLE d(id INTEGER PRIMARY KEY, r DEFAULT (random()), b DEFAULT (randomblob(8)))",
  "CREATE VIEW v AS SELECT random() AS r",
];
const seed = [
  `INSERT INTO t(id) VALUES${Array.from({ length: rows }, (_, i) => `(${i + 1})`).join(",")}`,
];

test("random() and randomblob() values keep SQLite's types, lengths and limits", async () => {
  await compareSixQueries(
    [
      "SELECT typeof(random()),typeof(RANDOM()),typeof(randomblob(3)),length(RandomBlob(3))",
      "SELECT length(randomblob(0)),length(randomblob(-5)),length(randomblob(NULL)),length(randomblob(2.9)),length(randomblob('7')),length(randomblob('abc')),length(randomblob(x'35')),length(randomblob(1e3))",
      "SELECT random()=random(),random()<>random(),abs(random())>=0,randomblob(8)=randomblob(8)",
      "SELECT hex(randomblob(4)) GLOB '[0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F]'",
      "SELECT CASE WHEN 0 THEN random() END,coalesce(1,random()),typeof(-random())",
    ],
    schema,
    seed,
  );
  for (const [name, r] of runtimes) {
    const db = r.database_open();
    for (const sql of [
      "SELECT random(1)",
      "SELECT randomblob()",
      "SELECT randomblob(1,2)",
      "SELECT randomblob(1000000001)",
      "SELECT randomblob(9223372036854775807)",
    ])
      assert.throws(() => run(r, db, sql), Error, `${name}: ${sql}`);
    // SQLite allows 1e9 bytes; SQLike stops at 64 MiB, explicitly.
    assert.throws(
      () => run(r, db, "SELECT length(randomblob(67108865))"),
      /unsupported SQL: randomblob\(\) larger than 64 MiB/,
    );
    assert.deepEqual(run(r, db, "SELECT length(randomblob(67108864))"), [
      [67108864n],
    ]);
  }
  const native = new NodeDatabase(":memory:");
  try {
    for (const sql of [
      "SELECT random(1)",
      "SELECT randomblob()",
      "SELECT randomblob(1000000001)",
    ])
      assert.throws(() => nativeValues(native, sql), Error, sql);
  } finally {
    native.close();
  }
});

test("a non-correlated subquery computes random() once per statement, as SQLite does", async () => {
  await compareSixQueries(
    [
      "SELECT count(DISTINCT random()),count(DISTINCT randomblob(8)),count(DISTINCT (SELECT random())),count(DISTINCT (SELECT randomblob(8))) FROM t",
      "SELECT (SELECT random())=(SELECT random()),EXISTS(SELECT random())",
      "SELECT count(*) FROM (SELECT DISTINCT (SELECT random()) FROM t)",
      "SELECT count(*),count(DISTINCT id) FROM (SELECT id FROM t ORDER BY random())",
      "SELECT count(*),count(DISTINCT id) FROM (SELECT id FROM t ORDER BY random() LIMIT 10)",
      "SELECT count(*) FROM t WHERE id IN (SELECT id FROM t ORDER BY random() LIMIT 5)",
      "UPDATE t SET r=(SELECT random())",
      "SELECT count(DISTINCT r),min(typeof(r)) FROM t",
      "UPDATE t SET r=random()",
      "SELECT count(DISTINCT r) FROM t",
      "UPDATE t SET r=(SELECT randomblob(4)) WHERE id<=10",
      "SELECT count(DISTINCT r),min(length(r)) FROM t WHERE id<=10",
      "INSERT INTO u SELECT (SELECT random()) FROM t",
      "SELECT count(*),count(DISTINCT v) FROM u",
      "INSERT INTO u SELECT random() FROM t",
      "SELECT count(*),count(DISTINCT v) FROM u",
      "INSERT INTO d(id) SELECT id FROM t",
      "SELECT count(DISTINCT r),count(DISTINCT b),min(length(b)),max(length(b)),min(typeof(r)),max(typeof(r)) FROM d",
      // UPDATE FROM computes every assignment before its first write.
      "DELETE FROM u",
      "INSERT INTO u SELECT id FROM t",
      "UPDATE t SET r=(SELECT random()) FROM u WHERE t.id=u.v",
      "SELECT count(DISTINCT r),count(*) FROM t",
      "UPDATE t SET r=(SELECT randomblob(4)) FROM u WHERE t.id=u.v+0",
      "SELECT count(DISTINCT r),min(length(r)) FROM t",
      "UPDATE t SET r=(SELECT random()+u.v) FROM u WHERE t.id=u.v",
      "SELECT count(DISTINCT r) FROM t",
      // A FROM column in a nested ON leaves the inner subquery independent.
      "UPDATE t SET r=(SELECT (SELECT random()) FROM d AS a JOIN d AS b ON a.id=b.id AND u.v>0 WHERE a.id=1) FROM u WHERE t.id=u.v",
      "SELECT count(DISTINCT r),count(*) FROM t",
      "UPDATE t SET r=(SELECT random()+u.v FROM d AS a JOIN d AS b ON a.id=b.id AND u.v>0 WHERE a.id=1) FROM u WHERE t.id=u.v",
      "SELECT count(DISTINCT r) FROM t",
    ],
    schema,
    seed,
  );
  compareFull(
    [
      "CREATE TABLE w AS SELECT (SELECT random()) AS a,random() AS b FROM t",
      "SELECT count(DISTINCT a),count(DISTINCT b) FROM w",
      "CREATE TABLE x AS SELECT r FROM (SELECT DISTINCT random() AS r FROM t)",
      "SELECT count(*),count(DISTINCT r) FROM x",
    ],
    [...schema, ...seed],
  );
});

test("a random() column read once, or read from a subquery SQLite keeps, agrees with SQLite", async () => {
  await compareSixQueries(
    [
      "SELECT r=r FROM (SELECT DISTINCT random() AS r)",
      "SELECT r=r FROM (SELECT max(random()) AS r)",
      "SELECT r=r FROM (SELECT random() AS r UNION SELECT NULL) WHERE r IS NOT NULL",
      "SELECT r=r FROM (SELECT random() AS r,row_number() OVER () AS n)",
      "WITH c AS (SELECT random() AS r) SELECT a.r=b.r FROM c AS a,c AS b",
      "SELECT typeof(x) FROM (SELECT r AS x FROM (SELECT random() AS r))",
      "SELECT typeof(r) FROM v",
      "SELECT count(DISTINCT r) FROM (SELECT random() AS r FROM t)",
      // A GROUP BY term that names a result column is computed once.
      "SELECT count(*)=count(DISTINCT x),sum(c) FROM (SELECT r AS x,count(*) AS c FROM (SELECT abs(random()%3) AS r FROM t) GROUP BY x)",
      "SELECT count(*)=count(DISTINCT r),sum(c) FROM (SELECT count(*) AS c,r FROM (SELECT abs(random()%3) AS r FROM t) GROUP BY 2)",
      "SELECT count(*)=count(DISTINCT r) FROM (SELECT r FROM (SELECT abs(random()%3) AS r FROM t) GROUP BY r)",
    ],
    schema,
    seed,
  );
});

test("output sorted by a random() result column is sorted, as in SQLite", async () => {
  const queries = [
    "SELECT random() AS r FROM t ORDER BY r",
    "SELECT randomblob(4) AS b FROM t ORDER BY 1 DESC",
    "SELECT r FROM (SELECT random() AS r FROM t) ORDER BY r",
    "SELECT id,random() FROM t ORDER BY 2",
    // A bare ORDER BY name is the result column a `q.*` brings.
    "SELECT s.* FROM (SELECT id,random() AS r FROM t) AS s ORDER BY r",
    "SELECT c.*,s.* FROM (SELECT 1 AS k) AS c,(SELECT random() AS r FROM t) AS s ORDER BY r",
    "SELECT s.* FROM (SELECT random() AS r FROM t) AS s,(SELECT random() AS r) AS w ORDER BY r",
  ];
  const sorted = (values: Value[][]) => {
    const keys = values.map((row) => row[row.length - 1]!);
    const compare = (a: Value, b: Value) =>
      typeof a === "bigint" && typeof b === "bigint"
        ? a < b
          ? -1
          : a > b
            ? 1
            : 0
        : Buffer.compare(Buffer.from(a as Uint8Array), Buffer.from(b as Uint8Array));
    const ascending = keys.every((k, i) => i === 0 || compare(keys[i - 1]!, k) <= 0);
    const descending = keys.every((k, i) => i === 0 || compare(keys[i - 1]!, k) >= 0);
    return [values.length, ascending, descending];
  };
  const steps = [
    ...seed.map((sql, i) => ({ name: `seed${i}`, sql, write: true })),
    ...queries.map((sql, i) => ({ name: `q${i}`, sql })),
  ];
  const paths = await sixPaths(schema, steps);
  const native = new NodeDatabase(":memory:");
  try {
    for (const sql of [...schema, ...seed]) native.raw.exec(sql);
    for (const path of paths) await path.execute("seed0");
    for (const [i, sql] of queries.entries()) {
      const expected = sorted(nativeValues(native, sql));
      for (const [p, path] of paths.entries())
        assert.deepEqual(sorted(await path.execute(`q${i}`)), expected, `${p}: ${sql}`);
    }
  } finally {
    native.close();
    await Promise.all(paths.map((p) => p.close()));
  }
});

test("statements where SQLite may compute a random() column again are rejected and change nothing", () => {
  const rejected = [
    "SELECT r=r FROM (SELECT random() AS r)",
    "SELECT r,r FROM (SELECT random() AS r)",
    "SELECT r FROM (SELECT random() AS r) WHERE r IS NOT NULL",
    "WITH c AS (SELECT random() AS r) SELECT r+0,r FROM c",
    "SELECT * FROM (SELECT random() AS r FROM t ORDER BY r)",
    "SELECT r=r FROM v",
    "INSERT INTO u(v) SELECT r FROM (SELECT random() AS r) WHERE r<>0",
    "UPDATE t SET r=s.x FROM (SELECT random() AS x) AS s WHERE s.x IS NOT NULL",
    "UPDATE t SET r=(SELECT s.x=s.x FROM (SELECT random() AS x) AS s) FROM u WHERE t.id=u.v",
    "CREATE TABLE w AS SELECT r,r AS r2 FROM (SELECT random() AS r)",
    // ON, WHERE and ORDER BY expressions copy the expression an AS name names.
    "SELECT r AS x FROM (SELECT random() AS r FROM t) WHERE x>0",
    "SELECT r AS x FROM (SELECT random() AS r FROM t) JOIN u ON x<>0",
    "SELECT r AS x FROM (SELECT random() AS r FROM t) WHERE EXISTS (SELECT 1 WHERE x>0)",
    "SELECT r AS x FROM (SELECT random() AS r FROM t) ORDER BY x+0",
    // A bare GROUP BY name is a FROM column before it is an AS name.
    "SELECT 1 AS r,r+1 AS z FROM (SELECT random() AS r FROM t) GROUP BY r",
    "SELECT r AS x,r+1 AS y FROM (SELECT random() AS r FROM t) GROUP BY x",
    // A `q.*` does not bring the columns of another FROM item.
    "SELECT a.*,b.r+0 AS z FROM (SELECT 1 AS k) AS a,(SELECT random() AS r FROM t) AS b ORDER BY b.r",
    // The FROM item's ORDER BY moves out with the column its `q.*` brings.
    "SELECT * FROM (SELECT s.* FROM (SELECT random() AS r FROM t) AS s ORDER BY r)",
  ];
  for (const [name, r] of runtimes) {
    const db = r.database_open();
    for (const sql of [...schema, ...seed]) run(r, db, sql);
    const before = r.database_dump(db);
    for (const sql of rejected) {
      assert.throws(
        () => run(r, db, sql),
        /unsupported SQL: SQLite may compute random\(\) again at each read of column /,
        `${name}: ${sql}`,
      );
      assert.equal(r.database_dump(db), before, `${name}: ${sql}`);
    }
  }
  // Native SQLite runs them all, with values SQLike cannot reproduce.
  const native = new NodeDatabase(":memory:");
  try {
    for (const sql of [...schema, ...seed]) native.raw.exec(sql);
    for (const sql of rejected) native.raw.exec(sql);
  } finally {
    native.close();
  }
});

// SQLite's random.c: a ChaCha20 block of the keyed state, after the block
// counter in word 12 is incremented, read from its end.
function sqlitePrng(key: Uint8Array) {
  const s = new Uint32Array(16);
  s.set([0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]);
  const view = new DataView(key.buffer, key.byteOffset, 44);
  for (let i = 0; i < 11; i++) s[4 + i] = view.getUint32(i * 4, true);
  s[15] = s[12]!;
  s[12] = 0;
  const out = new Uint8Array(64);
  let n = 0;
  const block = () => {
    const x = Uint32Array.from(s);
    const rotate = (v: number, c: number) => (v << c) | (v >>> (32 - c));
    const quarter = (a: number, b: number, c: number, d: number) => {
      x[a]! += x[b]!;
      x[d] = rotate(x[d]! ^ x[a]!, 16);
      x[c]! += x[d]!;
      x[b] = rotate(x[b]! ^ x[c]!, 12);
      x[a]! += x[b]!;
      x[d] = rotate(x[d]! ^ x[a]!, 8);
      x[c]! += x[d]!;
      x[b] = rotate(x[b]! ^ x[c]!, 7);
    };
    for (let i = 0; i < 10; i++) {
      quarter(0, 4, 8, 12);
      quarter(1, 5, 9, 13);
      quarter(2, 6, 10, 14);
      quarter(3, 7, 11, 15);
      quarter(0, 5, 10, 15);
      quarter(1, 6, 11, 12);
      quarter(2, 7, 8, 13);
      quarter(3, 4, 9, 14);
    }
    const o = new DataView(out.buffer);
    for (let i = 0; i < 16; i++) o.setUint32(i * 4, (x[i]! + s[i]!) >>> 0, true);
  };
  const bytes = (count: number) => {
    const result = new Uint8Array(count);
    let at = 0;
    for (;;) {
      if (count <= n) {
        result.set(out.subarray(n - count, n), at);
        n -= count;
        return result;
      }
      result.set(out.subarray(0, n), at);
      count -= n;
      at += n;
      s[12]!++;
      block();
      n = 64;
    }
  };
  const integer = () => {
    const r = new DataView(bytes(8).buffer).getBigInt64(0, true);
    return r < 0n ? -(r & 0x7fffffffffffffffn) : r;
  };
  const hex = (count: number) => Buffer.from(bytes(Math.max(1, count))).toString("hex").toUpperCase();
  return { integer, hex };
}

test("a keyed runtime follows SQLite's generator, and an unkeyed one rejects random()", async () => {
  const fresh = [
    ["JS", (await import(new URL("../_build/js/release/build/mizchi/sqlike/full/full.js?unseeded", import.meta.url).href)) as Full],
    ["Wasm", await fullWasm()],
  ] as const;
  const key = Uint8Array.from({ length: 44 }, (_, i) => (i * 37 + 11) & 0xff);
  const keyHex = Buffer.from(key).toString("hex");
  for (const [name, r] of fresh) {
    const db = r.database_open();
    run(r, db, "CREATE TABLE t(a)");
    for (const sql of ["SELECT random()", "SELECT randomblob(4)", "INSERT INTO t VALUES(random())"])
      assert.throws(
        () => run(r, db, sql),
        /unsupported SQL: random\(\) needs a random seed from the host/,
        `${name}: ${sql}`,
      );
    // Only a call that runs needs the key.
    assert.deepEqual(run(r, db, "SELECT count(*),CASE WHEN 0 THEN random() END FROM t"), [[0n, null]]);
    assert.deepEqual(run(r, db, "SELECT * FROM t WHERE a=randomblob(1)"), []);
    assert.match(JSON.parse(r.database_seed_random("00")).error, /44 bytes of hex/);
    assert.match(JSON.parse(r.database_seed_random("zz".repeat(44))).error, /44 bytes of hex/);
    for (let round = 0; round < 2; round++) {
      // A new key restarts the stream and drops the unread output.
      assert.deepEqual(JSON.parse(r.database_seed_random(keyHex)), {});
      const expected = sqlitePrng(key);
      assert.deepEqual(run(r, db, "SELECT random()"), [[expected.integer()]], name);
      assert.deepEqual(run(r, db, "SELECT hex(randomblob(10))"), [[expected.hex(10)]], name);
      // Crosses into the next block.
      assert.deepEqual(run(r, db, "SELECT hex(randomblob(100))"), [[expected.hex(100)]], name);
      assert.deepEqual(run(r, db, "SELECT hex(randomblob(0)),random()"), [[expected.hex(0), expected.integer()]], name);
    }
  }
  // The adapters key the runtime they are given before its first statement.
  const unkeyed = await fullWasm();
  const db = new MoonDatabase(undefined, undefined, unkeyed);
  assert.deepEqual(db.values("SELECT typeof(random()),length(randomblob(3))"), [["integer", 3n]]);
  // The typed native AOT runtime too.
  const catalog = buildCatalog({ schema: [], queries: [{ name: "q", sql: "SELECT typeof(random()),length(randomblob(3))" }] });
  const compiled = openNativeCompiled(nativeAot, catalog.artifact, "", { clock: () => 0 });
  try {
    assert.deepEqual(compiled.values("q", []), [["integer", 3n]]);
  } finally {
    compiled.close();
  }
});

test("a CHECK constraint that calls random() is refused, since SQLike checks stored rows again", () => {
  const refused = [
    "CREATE TABLE c(a CHECK(random() IS NOT NULL))",
    "CREATE TABLE c(a,CHECK(a>0 OR length(randomblob(2))=2))",
    "ALTER TABLE t ADD COLUMN c CHECK(random()<>0)",
  ];
  const message = /unsupported random(blob)?\(\) in a CHECK: SQLike checks stored rows again when it restores them/;
  const dir = mkdtempSync(join(tmpdir(), "sqlike-random-check-"));
  try {
    const path = join(dir, "c.sqlite");
    const file = new NodeDatabase(path);
    file.raw.exec("PRAGMA journal_mode=DELETE; CREATE TABLE c(a CHECK(random() IS NOT NULL)); INSERT INTO c VALUES(1);");
    file.close();
    const sqliteFile = readFileSync(path).toString("base64");
    for (const [name, r] of runtimes) {
      const db = r.database_open();
      for (const sql of [...schema, ...seed]) run(r, db, sql);
      const before = r.database_dump(db);
      for (const sql of refused) {
        assert.throws(() => run(r, db, sql), message, `${name}: ${sql}`);
        assert.equal(r.database_dump(db), before, `${name}: ${sql}`);
      }
      // A SQLite file or an image that holds one is refused before anything changes.
      assert.match(JSON.parse(r.database_import_sqlite_base64(db, sqliteFile)).error, message, name);
      assert.equal(r.database_dump(db), before, name);
      const source = r.database_open();
      run(r, source, "CREATE TABLE c(a CHECK(abs(1) IS NOT NULL))");
      run(r, source, "INSERT INTO c VALUES(1)");
      const image = r
        .database_dump(source)
        .replace("abs(1)", "random()")
        .replace('["Call","abs",[["Literal",["Integer","1"]]]]', '["Call","random",[]]');
      assert.equal(image.includes("abs"), false, name);
      assert.match(JSON.parse(r.database_restore(db, image)).error, message, name);
      assert.equal(r.database_dump(db), before, name);
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  assert.throws(() => buildCatalog({ schema: [refused[0]!], queries: [] }), message);
  // Native SQLite accepts them and never checks the stored rows again.
  const native = new NodeDatabase(":memory:");
  try {
    for (const sql of [...schema, ...seed]) native.raw.exec(sql);
    for (const sql of refused) {
      native.raw.exec(sql);
      if (sql.startsWith("CREATE")) native.raw.exec("DROP TABLE c");
    }
  } finally {
    native.close();
  }
});

test("hosts key a runtime before it reads an image, once for every connection to it", async () => {
  const source = js.database_open();
  run(js, source, "CREATE TABLE c(a)");
  run(js, source, "INSERT INTO c VALUES(1)");
  const unkeyed = await fullWasm();
  assert.deepEqual(
    new MoonDatabase(js.database_dump(source), undefined, unkeyed).values("SELECT a,typeof(random()) FROM c"),
    [[1n, "integer"]],
  );
  const freshAot = (await import(
    new URL("../_build/js/release/build/mizchi/sqlike/experimental-aot-typed/experimental-aot-typed.js?unseeded", import.meta.url).href
  )) as typeof nativeAot;
  const catalog = buildCatalog({
    schema: ["CREATE TABLE c(a)"],
    queries: [
      { name: "q", sql: "SELECT a,typeof(random()) FROM c" },
      { name: "insert", sql: "INSERT INTO c VALUES(1)" },
    ],
  });
  const writer = openNativeCompiled(nativeAot, catalog.artifact, "", { clock: () => 0 });
  writer.execute("insert");
  const aotImage = writer.dump();
  writer.close();
  const compiled = openNativeCompiled(freshAot, catalog.artifact, aotImage, { clock: () => 0 });
  try {
    assert.deepEqual(compiled.values("q", []), [[1n, "integer"]]);
    compiled.restore(aotImage);
    assert.deepEqual(compiled.values("q", []), [[1n, "integer"]]);
  } finally {
    compiled.close();
  }

  // The seed export names the source: wrappers that copy it share one key,
  // and the export is called on its runtime.
  const receivers: unknown[] = [];
  const runtime = {
    seed(this: unknown, _hex: string) {
      receivers.push(this);
      return "{}";
    },
  };
  seedRandom(runtime, runtime.seed);
  seedRandom({ seed: runtime.seed }, runtime.seed);
  assert.deepEqual(receivers, [runtime]);
  // Web Crypto that refuses (Workers at module scope) leaves it for the next try.
  const other = { seed: (_hex: string) => (receivers.push(other), "{}") };
  const getRandomValues = globalThis.crypto.getRandomValues;
  globalThis.crypto.getRandomValues = () => {
    throw Error("Disallowed operation called within global scope");
  };
  try {
    seedRandom(other, other.seed);
  } finally {
    globalThis.crypto.getRandomValues = getRandomValues;
  }
  assert.deepEqual(receivers, [runtime]);
  seedRandom(other, other.seed);
  assert.deepEqual(receivers, [runtime, other]);
});

test("PRAGMA user_version reads and writes the 32-bit header field as SQLite does", () => {
  const values = [
    "5", "-7", "'13'", "+14", "1e3", "0x10", "'-0x10'", "'0x7fffffff'", "0x80000000",
    "2147483647", "2147483648", "-2147483648", "-2147483649", "00000000000123",
    "12345678901", "' 42'", "'42abc'", "x", "yes", "\"9\"", "3.9", "-3.9", "''",
  ];
  compareFull([
    "PRAGMA user_version",
    ...values.flatMap((v) => [`PRAGMA user_version=${v}`, "PRAGMA user_version"]),
    "PRAGMA user_version(9)",
    "PRAGMA main.user_version = 11",
    "PRAGMA \"user_version\" = 12",
    "PRAGMA USER_VERSION",
    "PRAGMA main.user_version",
    // Not a value SQLite's grammar takes.
    "PRAGMA user_version=?",
    "PRAGMA user_version=(1)",
    "PRAGMA user_version=1+2",
    "PRAGMA user_version=-x",
    "PRAGMA user_version=-'5'",
    "PRAGMA user_version=select",
    "PRAGMA user_version=",
    "PRAGMA user_version=1_000",
    "PRAGMA user_version",
    // The schema cookie and the change counters stay as they are.
    "PRAGMA schema_version",
    "SELECT changes()",
    // A transaction and a savepoint roll it back.
    "BEGIN",
    "PRAGMA user_version=21",
    "PRAGMA user_version",
    "ROLLBACK",
    "PRAGMA user_version",
    "SAVEPOINT a",
    "PRAGMA user_version=22",
    "ROLLBACK TO a",
    "PRAGMA user_version",
    "PRAGMA user_version=23",
    "RELEASE a",
    "PRAGMA user_version",
  ]);
  for (const [, r] of runtimes) {
    const db = r.database_open();
    assert.throws(() => run(r, db, "PRAGMA temp.user_version"), /unsupported PRAGMA schema: temp/);
  }
});

test("PRAGMA journal_mode reports MEMORY whatever mode is asked for, and boolean PRAGMAs parse like SQLite", async () => {
  compareFull([
    "PRAGMA journal_mode",
    "PRAGMA journal_mode=WAL",
    "PRAGMA journal_mode=off",
    "PRAGMA journal_mode('delete')",
    "PRAGMA main.journal_mode=truncate",
    "PRAGMA journal_mode=bogus",
    "PRAGMA JOURNAL_MODE",
    ...["256", "257", "'1'", "yes", "TRUE", "full", "extra", "no", "0x101", "on"].flatMap((v) => [
      `PRAGMA recursive_triggers=${v}`,
      "PRAGMA recursive_triggers",
      `PRAGMA foreign_keys=${v}`,
      "PRAGMA foreign_keys",
      `PRAGMA defer_foreign_keys(${v})`,
      "PRAGMA defer_foreign_keys",
    ]),
    "PRAGMA integrity_check(t)",
  ]);
  // A catalog reads them on every path; it cannot write them.
  await compareSixQueries(["PRAGMA user_version", "PRAGMA journal_mode", "PRAGMA main.user_version"]);
  assert.throws(
    () => buildCatalog({ schema: [], queries: [{ name: "q", sql: "PRAGMA user_version=1" }] }),
    /runtime query catalog cannot contain DDL or writable PRAGMA/,
  );
});

test("user_version survives SQLite import, dump and restore, and delta replay", () => {
  const dir = mkdtempSync(join(tmpdir(), "sqlike-user-version-"));
  try {
    const path = join(dir, "a.sqlite");
    const native = new NodeDatabase(path);
    native.raw.exec("PRAGMA journal_mode=DELETE; CREATE TABLE t(a); INSERT INTO t VALUES(1); PRAGMA user_version=-12345;");
    native.close();
    for (const [name, r] of runtimes) {
      const imported = new MoonDatabase(undefined, undefined, r);
      assert.deepEqual(
        JSON.parse(
          r.database_import_sqlite_base64(
            (imported as unknown as { connection: ReturnType<Full["database_open"]> }).connection,
            readFileSync(path).toString("base64"),
          ),
        ),
        {},
      );
      assert.deepEqual(imported.values("PRAGMA user_version"), [[-12345n]], name);
      imported.run("PRAGMA user_version=77");
      const image = imported.dump();
      const restored = new MoonDatabase(image, undefined, r);
      assert.deepEqual(restored.values("PRAGMA user_version"), [[77n]], name);
      assert.deepEqual(restored.values("SELECT a FROM t"), [[1n]], name);
      // A zero field is left out, so images stay readable by older runtimes.
      restored.run("PRAGMA user_version=0");
      assert.equal(restored.dump().includes("user_version"), false, name);
      assert.equal(image.includes("user_version"), true, name);
      // With a checkpoint callback, commits after the first are flush deltas.
      const deltas: { text: string; delta: boolean | undefined }[] = [];
      const persisted = new MoonDatabase(
        undefined,
        (text, delta) => deltas.push({ text, delta }),
        r,
        () => false,
      );
      persisted.run("CREATE TABLE z(a)");
      persisted.run("PRAGMA user_version=9");
      persisted.run("BEGIN");
      persisted.run("PRAGMA user_version=10");
      persisted.run("ROLLBACK");
      // The first is a full image; the user_version write is a delta.
      const written = JSON.parse(deltas[1]!.text) as { full?: boolean; meta?: { user_version?: number } };
      assert.deepEqual(
        [deltas[0]!.delta, deltas[1]!.delta, written.full, written.meta?.user_version],
        [false, true, false, 9],
        name,
      );
      // Replayed as MoonDatabase.open replays a journal.
      const replayed = new MoonDatabase(deltas[0]!.text, undefined, r);
      const connection = (replayed as unknown as { connection: ReturnType<Full["database_open"]> }).connection;
      for (const { text } of deltas.slice(1))
        assert.equal(JSON.parse(r.database_apply_delta(connection, text)).error, undefined, name);
      assert.deepEqual(replayed.values("PRAGMA user_version"), [[9n]], name);
      assert.deepEqual(replayed.values("SELECT count(*) FROM z"), [[0n]], name);
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
