import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtemp, mkdir, writeFile, readFile, rm } from "node:fs/promises";
import { join, resolve } from "node:path";
import { tmpdir } from "node:os";
import { pathToFileURL } from "node:url";
import { test } from "node:test";
import { build } from "vite";
import { sqlikeAotPlugin } from "../scripts/sqlike-vite.ts";
import { describeCatalog } from "../scripts/describe-catalog.ts";
import {
  adversarial,
  conforming,
  mismatches,
  reads,
  schema,
  writes,
} from "./compatibility/describe-corpus.ts";
import type { Value } from "../src/contract.ts";
import type { DescribedQuery } from "../src/describe-contract.ts";
import type { SqlikeAotOptions } from "../src/sqlike-vite-contract.ts";

// The Vite plugin writes each query's parameter and row tuples from
// describeCatalog into the generated declarations. The tuples must hold for
// the values the generated engine returns: the describe corpus runs through
// the Vite build on empty, conforming (`declared`) and adversarial (`sound`)
// data, and TypeScript accepts and rejects calls against the declarations.

async function viteApp(
  root: string,
  files: Record<string, string>,
  options: SqlikeAotOptions,
  main = "export * from '@mizchi/sqlike/aot';",
) {
  await mkdir(join(root, "src/client"), { recursive: true });
  await writeFile(join(root, "package.json"), '{"type":"module"}');
  for (const [name, sql] of Object.entries(files))
    await writeFile(join(root, "src/client", name), sql);
  await writeFile(join(root, "src/main.ts"), main);
  await build({
    root,
    configFile: false,
    logLevel: "silent",
    cacheDir: join(root, ".cache"),
    resolve: {
      alias: { "@mizchi/sqlike/aot/core": resolve("npm/sqlike/aot-core.ts") },
    },
    plugins: [sqlikeAotPlugin(options, resolve("."))],
    build: {
      outDir: join(root, "dist"),
      target: "esnext",
      lib: {
        entry: "src/main.ts",
        formats: ["es"],
        fileName: () => "app.js",
      },
    },
  });
  return readFile(join(root, "src/sqlike-aot.generated.d.ts"), "utf8");
}
const named = (prefix: string, sqls: string[]) =>
  sqls.map((sql, i) => `-- name: ${prefix}${i}\n${sql};`).join("\n");

test("Vite generated row types hold for the generated engine's values", async () => {
  const root = await mkdtemp(join(tmpdir(), "sqlike-vite-types-"));
  try {
    const files = {
      "reads.sql": named("q", reads),
      "writes.sql": named("w", writes),
      "conforming.sql": named("c", conforming),
      "adversarial.sql": named("a", adversarial),
    };
    const queries = [...reads, ...writes];
    const names = [...reads.map((_, i) => `q${i}`), ...writes.map((_, i) => `w${i}`)];
    for (const [types, seeds] of [
      ["declared", [[], conforming.map((_, i) => `c${i}`)]],
      ["sound", [[], adversarial.map((_, i) => `a${i}`)]],
    ] as const) {
      const declarations = await viteApp(root, files, { schema, types });
      const described = describeCatalog(
        { schema, queries: queries.map((sql, i) => ({ name: names[i]!, sql })) },
        { types },
      ).queries.map((q) => {
        assert.ok(!("error" in q), q.name);
        return q as DescribedQuery;
      });
      for (const q of described)
        assert.ok(
          declarations.includes(
            `${JSON.stringify(q.name)}: { params: readonly ${q.paramsType}; row: ${q.rowType}; names: [${q.columns.map((c) => JSON.stringify(c.name)).join(", ")}];`,
          ),
          `${types} ${q.name}`,
        );
      const app = await import(
        pathToFileURL(join(root, "dist/app.js")).href + `?${types}`
      );
      const failures: string[] = [];
      let checked = 0;
      for (const seed of seeds) {
        // Each read and each write runs against fresh seeded tables.
        for (const [i, q] of described.entries()) {
          const db = app.openDatabase();
          for (const name of seed) db.execute(name);
          let result: { names: string[]; rows: Value[][] };
          try {
            result = db.execute(q.name);
          } catch (error) {
            // As on native SQLite, only adversarial data may raise errors.
            if (types === "declared") throw error;
            continue;
          } finally {
            db.close();
          }
          checked += 1;
          assert.deepEqual(
            result.names,
            q.columns.map((c) => c.name),
            q.name,
          );
          failures.push(
            ...mismatches(q, result.rows, `${types} ${seed.length} ${queries[i]}`),
          );
        }
      }
      assert.deepEqual(failures, []);
      assert.ok(checked >= 2 * described.length - 3, `${types} ${checked}`);
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

const crudSchema = [
  "CREATE TABLE notes(id INTEGER PRIMARY KEY, title TEXT NOT NULL, score REAL, tag TEXT)",
];
const crud = {
  "notes.sql": [
    "-- name: add :exec",
    "INSERT INTO notes(id, title, score) VALUES (?, ?, ?);",
    "-- name: get :one",
    "SELECT id, title, score FROM notes WHERE id = ?;",
    "-- name: stats",
    "SELECT count(*) AS n, max(score) AS best, tag AS label, title AS label FROM notes;",
    "-- name: find",
    "SELECT title FROM notes WHERE title = :title AND id = :id;",
  ].join("\n"),
};

function typecheck(root: string, source: string) {
  return writeFile(join(root, "src/use.ts"), source)
    .then(() =>
      writeFile(
        join(root, "tsconfig.json"),
        JSON.stringify({
          compilerOptions: {
            strict: true,
            noEmit: true,
            module: "nodenext",
            moduleResolution: "nodenext",
            target: "esnext",
            allowImportingTsExtensions: true,
            paths: {
              "@mizchi/sqlike/aot/core": [resolve("npm/sqlike/aot-core.ts")],
            },
          },
          files: ["src/use.ts", "src/sqlike-aot.generated.d.ts"],
        }),
      ),
    )
    .then(() => {
      try {
        execFileSync(
          process.execPath,
          [resolve("node_modules/typescript/bin/tsc"), "-p", "tsconfig.json"],
          { cwd: root, encoding: "utf8" },
        );
        return "";
      } catch (error) {
        return (error as { stdout: string }).stdout;
      }
    });
}

test("Vite generated types check parameters, rows and objects for the execute API", async () => {
  const root = await mkdtemp(join(tmpdir(), "sqlike-vite-tsc-"));
  try {
    const declarations = await viteApp(root, crud, { schema: crudSchema });
    assert.match(declarations, /types: declared/);
    assert.equal(
      await typecheck(
        root,
        `import { openDatabase, queries, rowObjects, type SqlikeObject, type SqlikeParams, type SqlikeQueryName } from "@mizchi/sqlike/aot";
const db = openDatabase();
db.execute(queries.add, [1n, "a", 2.5]);
db.execute(queries.add, [null, "b", null]);
const got = db.execute(queries.get, [1]);
const row: [bigint, string, number | null] = got.rows[0]!;
const names: ["id", "title", "score"] = got.names;
const total: bigint = db.execute(queries.stats).rows[0]![0];
const params: SqlikeParams<"find"> = ["t", 1n];
const object: { id: bigint; title: string; score: number | null } = rowObjects(got)[0]!;
// Without GROUP BY, a bare column of an empty table is NULL.
const label: string | null = rowObjects(db.execute(queries.stats))[0]!.label;
const typed: SqlikeObject<"get"> = object;
// @ts-expect-error title is TEXT
db.execute(queries.add, [1n, 2n, null]);
// @ts-expect-error get needs its parameter
db.execute(queries.get);
// @ts-expect-error too many parameters
db.execute(queries.get, [1n, 2n]);
// @ts-expect-error score may be null
const score: number = got.rows[0]![2];
// @ts-expect-error unknown query
db.execute("nope");
// @ts-expect-error no such column
rowObjects(got)[0]!.tag;
// A union of query names takes only parameters that every one of them accepts.
const either = Math.random() < 0.5 ? queries.get : queries.stats;
// @ts-expect-error get needs its parameter
db.execute(either);
// @ts-expect-error stats takes none
db.execute(either, [1n]);
declare const any: SqlikeQueryName;
// @ts-expect-error any query
db.execute(any);
export { row, names, total, params, label, typed, score };
`,
      ),
      "",
    );
    const app = await import(pathToFileURL(join(root, "dist/app.js")).href);
    const db = app.openDatabase();
    db.execute(app.queries.add, [1n, "a", 2.5]);
    db.execute(app.queries.add, [2n, "b", null]);
    assert.deepEqual(app.rowObjects(db.execute(app.queries.get, [1n])), [
      { id: 1n, title: "a", score: 2.5 },
    ]);
    // The later of two columns named label wins, as in the declared type.
    assert.deepEqual(app.rowObjects(db.execute(app.queries.stats)), [
      { n: 2n, best: 2.5, label: "a" },
    ]);
    db.close();
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("Vite generated types cover the connection API, sound mode and untyped output", async () => {
  const root = await mkdtemp(join(tmpdir(), "sqlike-vite-tsc-"));
  try {
    await viteApp(root, crud, { schema: crudSchema, api: "connection" });
    assert.equal(
      await typecheck(
        root,
        `import { openDatabase, queries, rowObjects } from "@mizchi/sqlike/aot";
const db = openDatabase("", { clock: () => 0 });
db.execute(queries.add, [1n, "a", 2.5]);
const q = db.prepare(queries.get);
const one: [bigint, string, number | null] | undefined = q.get([1n]);
const many: [bigint, string, number | null][] = q.values([1n]);
const names: readonly ["id", "title", "score"] = q.names;
const objects: { id: bigint; title: string; score: number | null }[] = rowObjects(q, q.values([1n]));
const stats: [bigint, number | null, string | null, string | null][] = db.values(queries.stats);
db.restore(db.dump());
db.transaction(() => db.execute(queries.add, [2n, "b", null]));
q.finalize();
// @ts-expect-error id is an integer
q.get(["x"]);
// @ts-expect-error values needs the parameter
db.values(queries.get);
// @ts-expect-error rows of another query
rowObjects(q, db.values(queries.stats));
// @ts-expect-error the names are frozen
q.names.reverse();
const either = Math.random() < 0.5 ? queries.get : queries.stats;
// @ts-expect-error get needs its parameter
db.values(either);
// @ts-expect-error get needs its parameter
db.prepare(either).values();
db.close();
export { one, many, names, objects, stats };
`,
      ),
      "",
    );
    const app = await import(
      pathToFileURL(join(root, "dist/app.js")).href + "?connection"
    );
    const db = app.openDatabase("", { clock: () => 0 });
    db.execute(app.queries.add, [1n, "a", null]);
    const q = db.prepare(app.queries.get);
    assert.deepEqual(app.rowObjects(q, q.values([1n])), [
      { id: 1n, title: "a", score: null },
    ]);
    q.finalize();
    db.close();

    const sound = await viteApp(root, crud, {
      schema: crudSchema,
      types: "sound",
    });
    assert.match(sound, /types: sound/);
    assert.match(
      sound,
      // The INTEGER PRIMARY KEY holds integers even without STRICT.
      /"get": \{ params: readonly \[bigint \| number\]; row: \[bigint, string \| Uint8Array, number \| string \| Uint8Array \| null\];/,
    );
    const untyped = await viteApp(root, crud, {
      schema: crudSchema,
      types: false,
    });
    assert.doesNotMatch(untyped, /SqlikeQueries/);
    assert.match(
      untyped,
      /execute\(name: "add" \| "get" \| "stats" \| "find", params\?: readonly import\("@mizchi\/sqlike\/aot\/core"\)\.Value\[\]\)/,
    );
    assert.equal(
      await typecheck(
        root,
        `import { openDatabase, queries, rowObjects } from "@mizchi/sqlike/aot";
import type { Value } from "@mizchi/sqlike/aot/core";
const value: Value = "x";
const db = openDatabase();
const rows: Value[][] = db.execute(queries.get, [value]).rows;
const objects: Record<string, Value>[] = rowObjects(db.execute(queries.get, [1n]));
export { rows, objects };
`,
      ),
      "",
    );
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("Vite types option is validated", () => {
  assert.throws(
    () =>
      sqlikeAotPlugin(
        { types: "loose" } as unknown as SqlikeAotOptions,
        resolve("."),
      ),
    /types must be declared, sound or false/,
  );
});
