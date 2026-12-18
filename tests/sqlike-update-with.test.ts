import { test } from "node:test";
import assert from "node:assert/strict";
import { sixPaths } from "./compatibility/six-paths.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { buildCatalog } from "../scripts/aot-compiler.ts";
import { buildDefinedCatalog } from "../scripts/defined-compiler.ts";

// Row-value SET, an aliased UPDATE without FROM, and a WITH clause in front of
// UPDATE, against SQLite 3.53/3.54. SQLite resolves a CTE where a FROM names it
// and evaluates it again with that SELECT; SQLike gives each such SELECT the
// statement CTEs it names. Results, changes() and every table are compared on
// plain SQL (JS / Wasm), portable AOT (JS / Wasm) and binary defined (JS / Wasm).
type Case = {
  name: string;
  schema: string[];
  seed: string[];
  sql: string;
  foreignKeys?: boolean;
};

const t = "CREATE TABLE t(id INTEGER PRIMARY KEY,a,b,c)",
  s = "CREATE TABLE s(id INTEGER PRIMARY KEY,x,y)",
  t3 = "INSERT INTO t VALUES(1,10,20,30),(2,11,21,31),(3,12,22,32)",
  s2 = "INSERT INTO s VALUES(1,100,200),(2,101,201)",
  base = { schema: [t, s], seed: [t3, s2] },
  // The trigger changes s, so a CTE over s changes between rows as well.
  triggered = {
    schema: [t, s, "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE s SET x=x+1; END"],
    seed: [t3, s2],
  };

const cases: Case[] = [
  // Row-value SET: a list of the same width, or one subquery's first row.
  {
    name: "a row value list assigns from the old row",
    ...base,
    sql: "UPDATE t SET (a,b)=(b,a),(c)=(a) WHERE id=1 RETURNING *",
  },
  {
    name: "the last assignment to a column wins",
    ...base,
    sql: "UPDATE t SET (a,b)=(1,2),a=3,(b,b)=(4,5) WHERE id=1 RETURNING *",
  },
  {
    name: "a row value moves the INTEGER PRIMARY KEY",
    ...base,
    sql: "UPDATE t SET (id,a)=(9,a+1) WHERE id=1 RETURNING *",
  },
  {
    name: "a correlated row subquery assigns its first row or NULLs",
    ...base,
    sql: "UPDATE t SET (a,b)=(SELECT x,y FROM s WHERE s.id=t.id),c=a+b RETURNING *",
  },
  {
    name: "the first row follows ORDER BY and compound order",
    ...base,
    sql: "UPDATE t SET (a,b)=(SELECT x,y FROM s ORDER BY id DESC),(c)=(SELECT 1 UNION SELECT 0) RETURNING *",
  },
  {
    name: "a row subquery over the target sees earlier rows",
    ...base,
    sql: "UPDATE t SET (a,b)=(SELECT a,b FROM t AS o WHERE o.id=t.id-1) RETURNING *",
  },
  {
    name: "an independent row subquery runs once despite a trigger",
    schema: [
      t,
      s,
      "CREATE TABLE log(id)",
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN INSERT INTO log VALUES(new.id); END",
    ],
    seed: [t3, s2],
    sql: "UPDATE t SET (a,b)=(SELECT count(*),max(id) FROM log) RETURNING *",
  },
  {
    name: "a VALUES row subquery and nested parentheses",
    ...base,
    sql: "UPDATE t SET (a,b)=(VALUES(7,8)),(c)=((SELECT 9)) WHERE id<3 RETURNING *",
  },
  {
    name: "UPSERT assigns row values",
    ...base,
    sql: "INSERT INTO t VALUES(1,0,0,0) ON CONFLICT(id) DO UPDATE SET (a,b)=(excluded.a+1,a),(c)=(SELECT x FROM s WHERE s.id=t.id) RETURNING *",
  },
  {
    name: "UPDATE FROM assigns row values before its writes",
    ...base,
    sql: "UPDATE t SET (a,b)=(q.x,q.y),(c)=(SELECT count(*) FROM t AS o WHERE o.a>50) FROM s AS q WHERE q.id=t.id RETURNING *",
  },
  {
    name: "a trigger body assigns a row subquery of NEW",
    schema: [
      t,
      s,
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE s SET (x,y)=(SELECT new.a,new.b) WHERE id=new.id; END",
    ],
    seed: [t3, s2],
    sql: "UPDATE t SET a=a+1 RETURNING id",
  },
  // An alias without FROM keeps ordinary UPDATE semantics.
  {
    name: "an aliased SET sees the rows written before it",
    ...base,
    sql: "UPDATE t AS d SET a=(SELECT a FROM t AS o WHERE o.id=d.id-1)+1 RETURNING id,a,t.b",
  },
  {
    name: "an aliased UPDATE with an IN list and a RETURNING subquery",
    ...base,
    sql: "UPDATE t AS d SET b=d.a WHERE d.id IN (1,3) RETURNING id,(SELECT count(*) FROM t WHERE t.b=t.a)",
  },
  {
    name: "a trigger body updates through an alias",
    schema: [
      t,
      s,
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE s AS z SET x=z.x+new.a WHERE z.id=new.id; END",
    ],
    seed: [t3, s2],
    sql: "UPDATE t SET a=1 WHERE id<3 RETURNING id",
  },
  // WITH in front of UPDATE.
  {
    name: "a statement CTE resolves columns where it is named",
    ...base,
    sql: "WITH c AS (SELECT id+0 AS v) UPDATE t SET b=(SELECT v FROM c) RETURNING b",
  },
  {
    name: "a CTE in WHERE, SET and RETURNING",
    ...base,
    sql: "WITH c AS (SELECT 1 AS v) UPDATE t SET a=(SELECT v FROM c) WHERE id=(SELECT v FROM c) RETURNING id,a,(SELECT v+1 FROM c)",
  },
  {
    name: "WITH RECURSIVE",
    ...base,
    sql: "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<3) UPDATE t SET a=(SELECT sum(n) FROM r) WHERE id IN (SELECT n FROM r) RETURNING id,a",
  },
  {
    name: "a recursive CTE without the RECURSIVE keyword",
    ...base,
    sql: "WITH r(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<2) UPDATE t SET a=(SELECT group_concat(n) FROM r) RETURNING id,a",
  },
  {
    name: "a CTE named like the target shadows it in subqueries only",
    ...base,
    sql: "WITH t AS (SELECT 2 AS id) UPDATE t SET a=0 WHERE id IN (SELECT id FROM t) RETURNING id,(SELECT count(*) FROM t)",
  },
  {
    name: "a CTE over the target named once in SET is read per row",
    ...base,
    sql: "WITH c AS (SELECT id,a FROM t) UPDATE t SET a=(SELECT a FROM c WHERE c.id=t.id-1)+1 RETURNING *",
  },
  {
    name: "an aggregate CTE over the target named once in SET",
    ...base,
    sql: "WITH c AS (SELECT id,sum(a) AS a FROM t GROUP BY id) UPDATE t SET a=(SELECT x.a FROM s,c x WHERE x.id=t.id-1 AND s.id=1)+1 RETURNING a",
  },
  {
    name: "a CTE over the target named only in WHERE",
    ...base,
    sql: "WITH c AS (SELECT id,a FROM t) UPDATE t SET a=0 WHERE id IN (SELECT id FROM c WHERE a>10) AND EXISTS (SELECT 1 FROM c WHERE c.id=t.id+1) RETURNING *",
  },
  {
    name: "a CTE over another table named several times",
    ...base,
    sql: "WITH c AS (SELECT id,x FROM s) UPDATE t SET a=(SELECT x FROM c WHERE c.id=t.id),b=(SELECT count(*) FROM c) WHERE id IN (SELECT id FROM c) RETURNING *,(SELECT sum(x) FROM c)",
  },
  {
    name: "a CTE over a table a trigger changes, named once",
    schema: [
      t,
      s,
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE s SET x=x+1; END",
    ],
    seed: [t3, s2],
    sql: "WITH c AS (SELECT sum(x) AS total FROM s) UPDATE t SET a=(SELECT total FROM c WHERE t.id>0) RETURNING a",
  },
  {
    name: "an independent CTE subquery runs once despite a trigger",
    schema: [
      t,
      s,
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE s SET x=x+1; END",
    ],
    seed: [t3, s2],
    sql: "WITH c AS (SELECT sum(x) AS total FROM s) UPDATE t SET a=(SELECT total FROM c) RETURNING a,(SELECT x FROM s WHERE id=1)",
  },
  {
    name: "a CTE over a child table that a cascade changes",
    schema: [
      "CREATE TABLE p(id INTEGER PRIMARY KEY,n)",
      "CREATE TABLE ch(pid REFERENCES p(id) ON UPDATE CASCADE)",
    ],
    seed: ["INSERT INTO p VALUES(1,0),(2,0)", "INSERT INTO ch VALUES(1),(2)"],
    sql: "WITH c AS (SELECT count(*) AS k FROM ch WHERE pid>10) UPDATE p SET id=id+10,n=(SELECT k FROM c WHERE p.id>0) RETURNING *",
    foreignKeys: true,
  },
  {
    name: "unused CTEs are never resolved",
    ...base,
    sql: "WITH bad AS (SELECT nope FROM missing),c(x,y) AS (SELECT 1) UPDATE t SET a=1 WHERE id=1 RETURNING a",
  },
  {
    name: "a statement CTE names a later one",
    ...base,
    sql: "WITH d AS (SELECT v*2 AS w FROM c),c AS (SELECT 5 AS v) UPDATE t SET a=(SELECT w FROM d) WHERE id=1 RETURNING a",
  },
  {
    name: "a CTE column resolves in a nested scope",
    ...base,
    sql: "WITH c AS (SELECT s.x+0 AS v) UPDATE t SET a=(SELECT (SELECT v FROM c) FROM s WHERE s.id=t.id) RETURNING a",
  },
  {
    name: "a CTE inside a subquery's independent subquery",
    ...base,
    sql: "WITH c AS (SELECT x FROM s) UPDATE t SET a=(SELECT (SELECT max(x) FROM c)+q.x FROM s AS q WHERE q.id=t.id) RETURNING a",
  },
  {
    name: "a statement CTE in a row-value SET with column names",
    ...base,
    sql: "WITH c(x,y) AS (SELECT 1,2) UPDATE t SET (a,b)=(SELECT y,x FROM c) WHERE id=1 RETURNING a,b",
  },
  {
    name: "UPDATE FROM reads a statement CTE",
    ...base,
    sql: "WITH c AS (SELECT id,x FROM s) UPDATE t SET a=c.x FROM c WHERE c.id=t.id RETURNING *",
  },
  {
    name: "RETURNING reads a CTE that FROM also names, over an unchanged table",
    ...base,
    sql: "WITH c AS (SELECT id,x FROM s) UPDATE t SET a=c.x FROM c WHERE c.id=t.id RETURNING id,a,(SELECT x FROM c WHERE c.id=t.id)",
  },
  {
    name: "UPDATE FROM reads a CTE of the target before its writes",
    ...base,
    sql: "WITH c AS (SELECT id,a FROM t) UPDATE t SET a=q.a+1000,b=(SELECT sum(a) FROM c) FROM (SELECT * FROM c) AS q WHERE q.id=t.id-1 RETURNING *",
  },
  {
    name: "an aliased UPDATE FROM over a CTE returns a CTE count",
    ...base,
    sql: "WITH c AS (SELECT x,y FROM s) UPDATE t AS d SET a=c.x FROM c WHERE c.x-99=d.id RETURNING *,(SELECT count(*) FROM c)",
  },
  {
    name: "an aliased UPDATE reads a CTE",
    ...base,
    sql: "WITH c AS (SELECT 7 AS v) UPDATE t AS d SET a=(SELECT v FROM c)+d.id WHERE d.id=2 RETURNING *",
  },
  // A later assignment to the same column replaces an earlier one, which is
  // then never evaluated.
  {
    name: "an overridden assignment is not evaluated",
    ...base,
    sql: "UPDATE t SET a=abs(-9223372036854775808),a=8 WHERE id=1 RETURNING *",
  },
  {
    name: "an overridden row-value assignment is not evaluated",
    ...base,
    sql: "UPDATE t SET (a,b)=(abs(-9223372036854775808),2),a=7 WHERE id=1 RETURNING *",
  },
  {
    name: "an overridden UPSERT assignment is not evaluated",
    ...base,
    sql: "INSERT INTO t VALUES(1,0,0,0) ON CONFLICT(id) DO UPDATE SET a=abs(-9223372036854775808),a=3 RETURNING *",
  },
  // Nor is it planned: a CTE over the target named twice there, which SQLike
  // rejects in an assignment it evaluates, does not stop the statement.
  {
    name: "an overridden assignment's subquery CTE is not planned",
    ...base,
    sql: "UPDATE t SET a=(WITH c AS (SELECT sum(a) AS v FROM t) SELECT (SELECT v FROM c WHERE t.id>0)+(SELECT v FROM c)),a=7 RETURNING *",
  },
  {
    name: "an overridden assignment's statement CTE is not planned",
    ...base,
    sql: "WITH c AS (SELECT sum(a) AS v FROM t) UPDATE t SET a=(SELECT v FROM c WHERE t.id>0)+(SELECT v FROM c),a=7 RETURNING *",
  },
  {
    name: "an overridden UPSERT assignment's CTE is not planned",
    ...base,
    sql: "INSERT INTO t VALUES(1,0,0,0) ON CONFLICT(id) DO UPDATE SET a=(WITH c AS (SELECT sum(a) AS v FROM t) SELECT (SELECT v FROM c WHERE t.id>0)+(SELECT v FROM c)),a=8 RETURNING *",
  },
  {
    name: "a statement CTE's own WITH hides a statement CTE over the target",
    ...base,
    sql: "WITH d AS (SELECT sum(a) FROM t),c AS (WITH d AS (SELECT 7 AS x) SELECT max(x) AS x FROM d) UPDATE t SET a=(SELECT c.x+t.id FROM c CROSS JOIN (SELECT 1))+(SELECT x FROM c) RETURNING *",
  },
  {
    name: "a CTE's own WITH hides a later statement CTE of that name",
    ...base,
    sql: "WITH c AS (WITH d AS (SELECT 7 AS v) SELECT v FROM d),d AS (SELECT * FROM c) UPDATE t SET a=(SELECT v FROM c) WHERE id=1 RETURNING a",
  },
  {
    name: "unused CTEs that name each other are never resolved",
    ...base,
    sql: "WITH a AS (SELECT * FROM b),b AS (SELECT * FROM a) UPDATE t SET a=(SELECT 3) WHERE id IN (SELECT 2) RETURNING a",
  },
  {
    name: "UPDATE FROM RETURNING reads a statement CTE over the target twice",
    ...base,
    sql: "WITH c AS (SELECT sum(a) AS v FROM t) UPDATE t SET a=a+100 FROM (SELECT 1) AS d RETURNING id,(SELECT v FROM c) AS x,(SELECT v FROM c) AS y",
  },
  // SQLite flattens a CTE it does not keep whole into each reference, so the
  // CTE sees each earlier write wherever it is named.
  ...[base, triggered].flatMap((b) =>
    [
      "WITH c AS (SELECT id,a FROM t) UPDATE t SET a=(SELECT a FROM c WHERE c.id=t.id)+(SELECT count(*) FROM c) RETURNING *",
      "WITH c AS (SELECT id,a FROM t) UPDATE t SET a=(SELECT a FROM c WHERE c.id=t.id-1)+1 WHERE id IN (SELECT id FROM c) RETURNING *",
      "WITH c AS (SELECT id,a FROM t) UPDATE t SET a=a+100 RETURNING (SELECT group_concat(a) FROM c),(SELECT a FROM c WHERE c.id=t.id)",
      "WITH c AS (SELECT id,a FROM t),d AS (SELECT * FROM c) UPDATE t SET a=(SELECT a FROM d WHERE d.id=t.id)+(SELECT count(*) FROM c) RETURNING *",
      "WITH c AS (SELECT x FROM s) UPDATE t SET a=(SELECT x FROM c WHERE c.x=t.a),b=(SELECT count(*) FROM c) RETURNING *",
      "WITH c AS (SELECT id,x FROM s) UPDATE t SET a=c.x FROM c WHERE c.id=t.id RETURNING (SELECT x FROM c WHERE c.id=t.id)",
      // A recursive CTE named once is a co-routine: evaluated at each use.
      "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<(SELECT max(a) FROM t)-9) UPDATE t SET a=(SELECT max(n) FROM r)+10 RETURNING *",
      // A kept CTE named twice in one FROM is computed once, as that SELECT
      // first starts, before any write here.
      "WITH c AS (SELECT id,sum(a) AS a FROM t GROUP BY id) UPDATE t SET a=(SELECT x.a FROM c x JOIN c y USING(id) WHERE x.id=t.id-1)+1 RETURNING *",
    ].map((sql, i) => ({
      name: `a statement CTE as SQLite evaluates it (${b === base ? "plain" : "trigger"} ${i + 1})`,
      ...b,
      sql,
    })),
  ),
];

for (const c of cases)
  test(`UPDATE WITH / row values: ${c.name}`, async () => {
    const tables = [
      ...new Set(
        c.schema.flatMap((s) =>
          [...s.matchAll(/^CREATE TABLE (\w+)/g)].map((m) => m[1]!),
        ),
      ),
    ].sort();
    const reads = tables.map((name) => ({
      name: `read_${name}`,
      sql: `SELECT * FROM ${name} ORDER BY rowid`,
    }));
    const queries = [
      ...c.seed.map((sql, i) => ({ name: `seed${i}`, sql, write: true })),
      { name: "statement", sql: c.sql, write: true },
      { name: "changes", sql: "SELECT changes()" },
      ...reads,
    ];
    const paths = await sixPaths(c.schema, queries),
      native = new NodeDatabase(":memory:");
    try {
      if (c.foreignKeys) native.raw.exec("PRAGMA foreign_keys=ON");
      c.schema.forEach((s) => native.raw.exec(s));
      for (const [i, s] of c.seed.entries()) {
        native.raw.exec(s);
        for (const p of paths) await p.execute(`seed${i}`);
      }
      const expected = nativeValues(native, c.sql);
      for (const [i, p] of paths.entries())
        assert.deepEqual(await p.execute("statement"), expected, `${i}`);
      for (const q of [queries.find((q) => q.name === "changes")!, ...reads]) {
        const rows = nativeValues(native, q.sql);
        for (const [i, p] of paths.entries())
          assert.deepEqual(await p.execute(q.name), rows, `${i}: ${q.sql}`);
      }
    } finally {
      native.close();
      await Promise.all(paths.map((p) => p.close()));
    }
  });

test("scalar and IN subqueries accept VALUES", async () => {
  const native = new NodeDatabase(":memory:"),
    moon = new MoonDatabase();
  try {
    for (const sql of [
      "SELECT (VALUES(7)),(VALUES(1),(2))",
      "SELECT 1 IN (VALUES(1),(2)),3 IN (VALUES(1),(2)),NULL IN (VALUES(1))",
    ])
      assert.deepEqual(moon.values(sql), nativeValues(native, sql), sql);
  } finally {
    native.close();
    moon.close();
  }
});

const message = (pattern: RegExp) => (error: unknown) =>
  error instanceof Error && pattern.test(error.message);

// Both engines reject these with the same message, before any write.
const sameErrors: [string, RegExp][] = [
  ["UPDATE t SET (a,b)=(1,2,3)", /^2 columns assigned 3 values$/],
  ["UPDATE t SET (a,b)=1", /^2 columns assigned 1 values$/],
  ["UPDATE t SET (a)=(1,2)", /^1 columns assigned 2 values$/],
  ["UPDATE t SET (a,b)=(SELECT 1)", /^2 columns assigned 1 values$/],
  ["UPDATE t SET (a)=(SELECT 1,2)", /^1 columns assigned 2 values$/],
  ["UPDATE t SET (a,b)=(SELECT * FROM s)", /^2 columns assigned 3 values$/],
  ["UPDATE t SET (a,b)=(SELECT x,y FROM s)||'z'", /^2 columns assigned 1 values$/],
  ["UPDATE t SET (a,nope)=(1,2)", /^no such column: nope$/],
  ["UPDATE t AS d SET a=t.b", /^no such column: t\.b$/],
  ["UPDATE t AS d SET a=1 RETURNING d.a", /^no such column: d\.a$/],
  ["WITH c AS (SELECT 1 AS v) UPDATE t SET a=c.v", /^no such column: c\.v$/],
  ["WITH c AS (SELECT 1 AS v),c AS (SELECT 2 AS v) UPDATE t SET a=1", /^duplicate WITH table name: c$/],
  ["WITH t AS (SELECT * FROM t) UPDATE t SET a=(SELECT count(*) FROM t)", /^circular reference: t$/],
  ["WITH c AS (SELECT * FROM d),d AS (SELECT * FROM c) UPDATE t SET a=(SELECT count(*) FROM c)", /^circular reference: c$/],
  // The first cycle in SQLite's walk of a SELECT: FROM, then the result
  // columns, WHERE, ON, ORDER BY and LIMIT.
  ["WITH a AS (SELECT * FROM b), b AS (SELECT * FROM a), c AS (SELECT * FROM d), d AS (SELECT * FROM c) UPDATE t SET a=(SELECT 1 FROM a WHERE (SELECT 1 FROM c))", /^circular reference: a$/],
  ["WITH a AS (SELECT * FROM b), b AS (SELECT * FROM a), c AS (SELECT * FROM d), d AS (SELECT * FROM c) UPDATE t SET a=(SELECT 1 FROM (SELECT 1) JOIN (SELECT 1) ON (SELECT 1 FROM a) WHERE (SELECT 1 FROM c))", /^circular reference: c$/],
  ["WITH a AS (SELECT * FROM b), b AS (SELECT * FROM a), c AS (SELECT * FROM d), d AS (SELECT * FROM c) UPDATE t SET a=(SELECT 1 ORDER BY (SELECT 1 FROM c) LIMIT (SELECT 1 FROM a))", /^circular reference: c$/],
  ["WITH c AS (SELECT 1 AS v) UPDATE t SET a=CASE WHEN id=2 THEN abs(-9223372036854775808) ELSE (SELECT v FROM c) END", /^integer overflow$/],
];

// SQLite accepts these; SQLike rejects them explicitly, before any write.
// SQLite computes a kept CTE once for the statement when it is expanded twice
// or reached from RETURNING, at a time SQLike follows only when the SELECT
// that names it fills it as it starts; a lone reference behind a WHERE term
// that reads none of its FROM, or a CTE expanded only through another, is not
// followed. A nested WITH may not redefine a statement CTE name.
const explicit: string[] = [
  "WITH c AS (SELECT sum(a) AS v FROM t) UPDATE t SET a=(SELECT v FROM c WHERE t.id>1)+(SELECT count(*) FROM c,c AS d)",
  "WITH c AS (SELECT sum(a) AS v FROM t) UPDATE t SET a=a+1 RETURNING (SELECT v FROM c WHERE t.id>1)",
  "WITH c AS (SELECT sum(a) AS v FROM t),d AS (SELECT v FROM c) UPDATE t SET a=(SELECT x.v FROM d x,d y)",
  "WITH c AS (SELECT sum(a) AS v FROM t) UPDATE t SET a=(SELECT c.v FROM s LEFT JOIN c ON 1 WHERE s.id=t.id)",
  "WITH c AS (SELECT 1 AS v) UPDATE t SET a=(WITH c AS (SELECT 2 AS v) SELECT v FROM c)",
];

test("WITH UPDATE and row-value SET errors match SQLite or are explicit", () => {
  const schema = [t, s],
    seed = [t3, s2];
  for (const triggered of [false, true]) {
    const schemaHere = triggered
      ? [...schema, "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE s SET x=x+1; END"]
      : schema;
    const statements: [string, RegExp | null][] = [
      ...sameErrors,
      ...explicit.map((sql): [string, null] => [sql, null]),
    ];
    // The trigger changes s, so a CTE over s is unstable only here.
    if (triggered)
      statements.push(
        ["WITH c AS (SELECT count(x) AS v FROM s) UPDATE t SET a=(SELECT x.v FROM s LEFT JOIN c AS x ON 1 WHERE s.id=t.id)", null],
        ["WITH c AS (SELECT id,max(x) AS x FROM s GROUP BY id) UPDATE t SET a=c.x FROM c WHERE c.id=t.id RETURNING (SELECT x FROM c WHERE c.id=t.id AND t.id>1)", null],
      );
    for (const [sql, expected] of statements) {
      const native = new NodeDatabase(":memory:"),
        moon = new MoonDatabase();
      try {
        for (const q of [...schemaHere, ...seed]) {
          native.raw.exec(q);
          moon.run(q);
        }
        const before = moon.values("SELECT * FROM t ORDER BY id");
        if (expected) {
          assert.throws(() => native.run(sql), message(expected), sql);
          assert.throws(() => moon.run(sql), message(expected), sql);
        } else {
          assert.doesNotThrow(() => native.run(sql), sql);
          assert.throws(() => moon.run(sql), message(/^unsupported (WITH UPDATE|subquery): /), sql);
        }
        assert.deepEqual(moon.values("SELECT * FROM t ORDER BY id"), before, sql);
        // Prepare-time rejections stop the catalog build in the SQLike
        // compiler itself ("SQL build:"), before native SQLite checks the
        // query; the overflow is raised while the statement runs.
        if (!/abs\(/.test(sql)) {
          assert.throws(() => buildCatalog({ schema: schemaHere, queries: [{ name: "q", sql }] }), message(/^SQL build: /), sql);
          assert.throws(() => buildDefinedCatalog({ schema: schemaHere, queries: [{ name: "q", sql }] }), message(/^SQL build: /), sql);
        }
      } finally {
        native.close();
        moon.close();
      }
    }
  }
});

test("a trigger body cannot start with WITH", () => {
  const sql = "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN WITH c AS (SELECT 1) UPDATE s SET x=1; END";
  const native = new NodeDatabase(":memory:"),
    moon = new MoonDatabase();
  try {
    for (const q of [t, s]) {
      native.raw.exec(q);
      moon.run(q);
    }
    assert.throws(() => native.run(sql), message(/syntax error/));
    assert.throws(() => moon.run(sql), message(/^unsupported WITH UPDATE in trigger body$/));
  } finally {
    native.close();
    moon.close();
  }
});
