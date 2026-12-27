import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { execFileSync } from "node:child_process";
import { NodeDatabase } from "../adapters/node-database.ts";
import { buildSqlikeRuntime } from "../scripts/build-sqlike-runtime.ts";
import { buildDefinedCatalog } from "../scripts/defined-compiler.ts";
import { defineSqlike, sqlitePages } from "../src/sqlike-features.ts";
import {
  openDefinedExecutor,
  definedExecutorCell,
  type DefinedExecutionRuntime,
} from "../src/sqlike-defined-executor.ts";
import type { Value } from "../src/contract.ts";
import type { CatalogSource } from "../src/aot-contract.ts";

const schema = [
  "CREATE TABLE t(id INTEGER PRIMARY KEY,n INTEGER,r REAL,s TEXT,b BLOB,k INTEGER CHECK(k>0))",
];
const statements = {
  add: "INSERT INTO t VALUES(?,?,?,?,?,?)",
  pair: "INSERT INTO t VALUES(?,?,?,?,?,?),(?,?,?,?,?,?)",
  all: "SELECT id,n,r,s,b,k FROM t ORDER BY id",
  same: "SELECT id AS x,n AS x,s AS x FROM t ORDER BY id",
  kinds: "SELECT typeof(n),typeof(r),typeof(s),typeof(b),r*2,n/2 FROM t ORDER BY id",
  constants: "SELECT ?,?,?,?,?,?,?,?",
  set: "UPDATE t SET r=?,b=? WHERE id=? RETURNING id,r,b",
  erase: "DELETE FROM t WHERE id=?",
  overflow: "SELECT abs(?)",
  clock: "SELECT CURRENT_TIMESTAMP",
  random: "SELECT typeof(random()),length(randomblob(4))",
} as const;
type Name = keyof typeof statements;
const catalog: CatalogSource = {
  schema,
  queries: Object.entries(statements).map(([name, sql]) => ({ name, sql })),
};
const rows: Value[][] = [
  [1n, 9223372036854775807n, -0, "a\0日本語", Uint8Array.of(0, 255), 1n],
  [2n, -9223372036854775808n, 1.5e300, "", new Uint8Array(), 2n],
  [3n, null, null, null, null, 3n],
  [4n, 9007199254740993n, 0.1, "x", Uint8Array.of(7), 4n],
];

async function wasmExports(file: string) {
  return (
    await WebAssembly.instantiate(
      await readFile(file),
      {},
      { builtins: ["js-string"], importedStringConstants: "_" },
    )
  ).instance.exports;
}
function nativeRun(native: NodeDatabase, sql: string, params: Value[] = []) {
  const stmt = native.raw.prepare(sql);
  stmt.setReadBigInts(true);
  stmt.setReturnArrays(true);
  return {
    names: stmt.columns().map((column) => column.name),
    rows: stmt.all(...params) as unknown as Value[][],
    changes: Number(
      native.raw.prepare("SELECT changes()").get()?.["changes()"] ?? 0,
    ),
  };
}

test("execute-only binary definitions match native SQLite on typed JS, Cell JS and Cell Wasm", async () => {
  const dir = await mkdtemp(join(tmpdir(), "sqlike-defined-executor-"));
  try {
    const profile = defineSqlike({ mode: "defined", features: [] });
    const typed = await buildSqlikeRuntime(profile, {
      outDir: join(dir, "typed"),
      catalog,
      nativeResults: true,
      minify: false,
    });
    const cell = await buildSqlikeRuntime(profile, {
      outDir: join(dir, "cell"),
      catalog,
      apiCapabilities: [],
      minify: false,
    });
    assert.deepEqual(typed.exports, [
      "open",
      "info",
      "set_clock",
      "seed_random",
      "execute_typed",
    ]);
    assert.deepEqual(cell.exports, [
      "defined_open_program_base64",
      "defined_info",
      "defined_execute",
      "defined_set_clock",
      "defined_seed_random",
    ]);
    const profileJson = JSON.parse(
      await readFile(join(dir, "cell/profile.json"), "utf8"),
    );
    assert.deepEqual(profileJson.apiCapabilities, []);
    const { schema: schemaBytes, statements: statementBytes } =
      buildDefinedCatalog(catalog);
    const runtimes: [string, DefinedExecutionRuntime][] = [
      [
        "typed JS",
        await import(pathToFileURL(join(dir, "typed/runtime.js")).href),
      ],
      [
        "Cell JS",
        definedExecutorCell(
          await import(pathToFileURL(join(dir, "cell/runtime.js")).href),
        ),
      ],
      [
        "Cell Wasm",
        definedExecutorCell(await wasmExports(join(dir, "cell/runtime.wasm"))),
      ],
    ];
    for (const [label, runtime] of runtimes) {
      const db = openDefinedExecutor(
        runtime,
        { schema: schemaBytes, statements: statementBytes },
        { clock: () => 0 },
      );
      const native = new NodeDatabase(":memory:");
      try {
        schema.forEach((sql) => native.raw.exec(sql));
        const same = (name: Name, params: Value[] = []) => {
          const actual = db.execute(name, params);
          const expected = nativeRun(native, statements[name], params);
          assert.deepEqual(actual.names, expected.names, `${label} ${name}`);
          assert.deepEqual(actual.rows, expected.rows, `${label} ${name}`);
          assert.equal(actual.changes, expected.changes, `${label} ${name}`);
          return actual;
        };
        const fails = (name: Name, params: Value[], pattern: RegExp) => {
          assert.throws(() => db.execute(name, params), pattern, label);
          assert.throws(
            () => nativeRun(native, statements[name], params),
            pattern,
            label,
          );
          same("all");
        };
        for (const row of rows) same("add", row);
        const inserted = same("all");
        assert.equal(inserted.readonly, true);
        assert.equal(typeof inserted.rows[3]![1], "bigint");
        // The second row fails: the first is not kept.
        fails(
          "pair",
          [5n, 5n, 5.5, "five", null, 5n, 1n, 1n, 1.0, "dup", null, 1n],
          /UNIQUE constraint failed: t\.id/,
        );
        fails(
          "pair",
          [6n, 6n, 6.5, "six", null, 6n, 7n, 7n, 7.5, "seven", null, -1n],
          /CHECK constraint failed/,
        );
        fails("overflow", [-9223372036854775808n], /integer overflow/);
        const duplicate = same("same");
        assert.deepEqual(duplicate.names, ["x", "x", "x"]);
        same("kinds");
        same("constants", [
          9223372036854775807n,
          -9223372036854775808n,
          -0,
          1.5,
          "a\0日本語",
          null,
          Uint8Array.of(0, 255),
          new Uint8Array(),
        ]);
        const updated = same("set", [2.25, Uint8Array.of(1, 2), 1n]);
        assert.equal(updated.readonly, false);
        assert.equal(updated.changes, 1);
        same("erase", [3n]);
        same("erase", [99n]);
        same("all");
        const blob = db.execute("all").rows[0]![4] as Uint8Array;
        blob[0] = 99;
        same("all");
        assert.deepEqual(
          db.execute("clock").rows,
          nativeRun(native, "SELECT datetime(0,'unixepoch')").rows,
        );
        same("random");
        // Rejected bindings leave the database as it was. Cell JSON carries an
        // out-of-range integer as text and a lone surrogate as an escape: the
        // engine's JSON reader refuses both.
        for (const params of [
          [Number.NaN],
          [Number.POSITIVE_INFINITY],
          [{}],
          [undefined],
          [true],
          [1n << 63n],
          [-(1n << 63n) - 1n],
          ["\ud800"],
        ])
          assert.throws(
            () => db.execute("erase", params as Value[]),
            /binding|integer|range|Invalid character/,
            `${label} ${String(params[0])}`,
          );
        assert.throws(() => db.execute("all", "" as never), /array/);
        assert.throws(() => db.execute("missing"), /missing|statement/);
        assert.throws(() => db.execute("erase", []), /binding count/);
        same("all");
        db.close();
        db.close();
        assert.throws(() => db.execute("all"), /closed/);
      } finally {
        db.close();
        native.close();
      }
    }
    for (const [label, runtime] of runtimes)
      assert.throws(
        () =>
          openDefinedExecutor(runtime, {
            schema: schemaBytes,
            statements: Uint8Array.of(1, 2, 3),
          }),
        /./,
        label,
      );
    assert.throws(
      () =>
        openDefinedExecutor(runtimes[0]![1], {
          schema: schemaBytes,
        } as never),
      /schema and statements bytes/,
    );
    let opened = false;
    assert.throws(
      () =>
        openDefinedExecutor(
          {
            ...runtimes[0]![1],
            execute_typed: undefined,
            open() {
              opened = true;
            },
          } as never,
          { schema: schemaBytes, statements: statementBytes },
        ),
      /missing.*execute_typed/,
    );
    assert.equal(opened, false);
    // Cell exports that need their own object as `this`: two instances of one
    // wrapper class share each method, yet each instance keys its own source,
    // once.
    class Wrapped {
      readonly #exports: WebAssembly.Exports;
      seeds = 0;
      constructor(exports: WebAssembly.Exports) {
        this.#exports = exports;
      }
      #call(name: string, ...args: unknown[]): string {
        return (this.#exports[name] as (...a: unknown[]) => string)(...args);
      }
      defined_open_program_base64(schema: string, statements: string) {
        return this.#call("defined_open_program_base64", schema, statements);
      }
      defined_info(db: unknown) {
        return this.#call("defined_info", db);
      }
      defined_set_clock(db: unknown, milliseconds: string) {
        return this.#call("defined_set_clock", db, milliseconds);
      }
      defined_execute(db: unknown, name: string, params: string) {
        return this.#call("defined_execute", db, name, params);
      }
      defined_seed_random(seed: string) {
        this.seeds++;
        return this.#call("defined_seed_random", seed);
      }
    }
    const wrapped = [
      new Wrapped(await wasmExports(join(dir, "cell/runtime.wasm"))),
      new Wrapped(await wasmExports(join(dir, "cell/runtime.wasm"))),
    ];
    for (const target of wrapped) {
      const runtime = definedExecutorCell(target as never);
      for (const adapter of [runtime, definedExecutorCell(target as never)]) {
        const db = openDefinedExecutor(adapter, {
          schema: schemaBytes,
          statements: statementBytes,
        });
        for (let i = 0; i < 2; i++)
          assert.deepEqual(db.execute("random").rows, [["integer", 4n]]);
      }
    }
    assert.deepEqual(
      wrapped.map((target) => target.seeds),
      [1, 1],
    );
    // A full defined build links these; neither execute-only form does. The
    // typed form also has no JSON reader: Cell JSON needs one for bindings.
    for (const [file, symbols] of [
      ["typed/runtime.js", ["DecodeContext", "ParseError"]],
      ["cell/runtime.js", []],
    ] as const) {
      const code = await readFile(join(dir, file), "utf8");
      const functions = code
        .split("\n")
        .filter((line) => line.startsWith("function "));
      for (const symbol of [
        "defined__restore",
        "defined__snapshot",
        "defined__delta",
        ...symbols,
      ])
        assert.ok(
          !functions.some((line) => line.includes(symbol)),
          `${file} ${symbol}`,
        );
    }
    const hostPath = relative(
      dir,
      resolve("src/sqlike-defined-executor.ts"),
    ).replaceAll("\\", "/");
    await writeFile(
      join(dir, "consumer.ts"),
      `import * as runtime from './typed/runtime.js';\nimport {openDefinedExecutor} from '${hostPath}';\nconst db=openDefinedExecutor(runtime,{schema:new Uint8Array(),statements:new Uint8Array()});\nconst id: string = db.execute('all',[1n]).names[0]!;\n// @ts-expect-error storage is not exposed\ndb.dump();\n// @ts-expect-error execute-only open takes no image\nruntime.open(new Uint8Array(),new Uint8Array(),'image');\nvoid id;\n`,
    );
    await writeFile(
      join(dir, "tsconfig.json"),
      JSON.stringify({
        compilerOptions: {
          strict: true,
          noEmit: true,
          allowImportingTsExtensions: true,
          target: "ESNext",
          module: "NodeNext",
          types: [],
          lib: ["ESNext", "DOM"],
        },
        files: ["consumer.ts"],
      }),
    );
    execFileSync("pnpm", ["exec", "tsc", "-p", join(dir, "tsconfig.json")], {
      stdio: "pipe",
      timeout: 60000,
    });
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("execute-only defined runtimes refuse definitions that need code their catalog left out", async () => {
  const dir = await mkdtemp(join(tmpdir(), "sqlike-defined-executor-small-"));
  const small: CatalogSource = {
    schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY,v TEXT)"],
    queries: [{ name: "get", sql: "SELECT v FROM t WHERE id=?" }],
  };
  try {
    const profile = defineSqlike({ mode: "defined", features: [] });
    await buildSqlikeRuntime(profile, {
      outDir: join(dir, "typed"),
      catalog: small,
      nativeResults: true,
      minify: false,
    });
    await buildSqlikeRuntime(profile, {
      outDir: join(dir, "cell"),
      catalog: small,
      apiCapabilities: [],
      targets: ["wasm-gc"],
    });
    const runtimes: DefinedExecutionRuntime[] = [
      await import(pathToFileURL(join(dir, "typed/runtime.js")).href),
      definedExecutorCell(await wasmExports(join(dir, "cell/runtime.wasm"))),
    ];
    const larger = [
      "SELECT v,count(*) FROM t GROUP BY v ORDER BY v",
      "SELECT json_object('a',v) FROM t",
      "SELECT date('now')",
    ];
    for (const runtime of runtimes) {
      const db = openDefinedExecutor(runtime, buildDefinedCatalog(small));
      db.execute("get", [1n]);
      for (const sql of larger)
        assert.throws(
          () =>
            openDefinedExecutor(
              runtime,
              buildDefinedCatalog({
                schema: small.schema,
                queries: [{ name: "q", sql }],
              }),
            ),
          /capability disabled|required feature/,
          sql,
        );
      assert.throws(
        () =>
          openDefinedExecutor(
            runtime,
            buildDefinedCatalog({
              schema: [...small.schema, "CREATE INDEX tv ON t(v)"],
              queries: [{ name: "q", sql: "SELECT id FROM t WHERE v=?" }],
            }),
          ),
        /capability disabled/,
      );
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("execute-only defined builds reject other API sets and storage exports", async () => {
  const profile = defineSqlike({ mode: "defined", features: [] });
  for (const apiCapabilities of [["snapshot"], ["prepared"]] as const)
    await assert.rejects(
      buildSqlikeRuntime(profile, {
        outDir: join(tmpdir(), "sqlike-defined-unused"),
        catalog,
        apiCapabilities,
      }),
      /apiCapabilities \[\]/,
    );
  await assert.rejects(
    buildSqlikeRuntime(defineSqlike({ mode: "defined", features: [sqlitePages] }), {
      outDir: join(tmpdir(), "sqlike-defined-unused"),
      catalog,
      apiCapabilities: [],
    }),
    /execution-only defined runtimes/,
  );
  await assert.rejects(
    buildSqlikeRuntime(profile, {
      outDir: join(tmpdir(), "sqlike-defined-unused"),
      catalog,
      nativeResults: true,
      targets: ["js", "wasm-gc"],
    }),
    /JS target/,
  );
});
