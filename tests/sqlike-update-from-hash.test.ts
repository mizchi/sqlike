import { test } from "node:test";
import assert from "node:assert/strict";
import { compareSixQueries, sixPaths } from "./compatibility/six-paths.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import type { Value } from "../src/contract.ts";

const isWrite = (sql: string) => /^\s*(INSERT|UPDATE|DELETE)\b/i.test(sql);

/** Run named statements with parameters on SQLite and every SQLike path. */
async function compareRuns(
  schema: string[],
  queries: Record<string, string>,
  runs: [name: string, params?: Value[]][],
) {
  const steps = Object.entries(queries).map(([name, sql]) => ({ name, sql, write: isWrite(sql) }));
  const paths = await sixPaths(schema, steps);
  const native = new NodeDatabase(":memory:");
  try {
    schema.forEach((sql) => native.raw.exec(sql));
    for (const [name, params = []] of runs) {
      const expected = nativeValues(native, queries[name]!, params);
      for (const [i, path] of paths.entries())
        assert.deepEqual(await path.execute(name, params), expected, `${i}: ${queries[name]} ${params}`);
    }
  } finally {
    native.close();
    await Promise.all(paths.map((p) => p.close()));
  }
}

// One source row per group, so every target row sees at most one match and the
// accumulated ids record exactly which pairs compared equal.
const keys = [
  "1", "'1'", "1.0", "'1.0'", "' 1'", "'01'", "'1e0'", "0", "-0.0", "'-0'",
  "9223372036854775807", "9223372036854775807.0", "-9223372036854775808", "-9223372036854775808.0",
  "9007199254740993", "9007199254740992.0", "'abc'", "'ABC'", "'abc  '", "'ABC '",
  "x'31'", "x'616263'", "NULL", "1e400", "'a'||char(0)||'b'", "'a'||char(0)||'c'", "'É'", "'é'",
];
const columns = ["INTEGER", "TEXT", "NUMERIC", "REAL", "", "BLOB", "TEXT COLLATE NOCASE", "TEXT COLLATE RTRIM"];
const tcols = columns.map((_, i) => `t${i}`), scols = columns.map((_, i) => `s${i}`);
const matrixSchema = [
  `CREATE TABLE t(id INTEGER PRIMARY KEY,${tcols.map((c, i) => `${c} ${columns[i]}`).join(",")},hits TEXT DEFAULT '')`,
  `CREATE TABLE s(id INTEGER PRIMARY KEY,g INTEGER,${scols.map((c, i) => `${c} ${columns[i]}`).join(",")})`,
];

test("UPDATE FROM hash keys agree with SQLite comparison affinity and collation on six paths", { timeout: 600000 }, async () => {
  const predicates: string[] = [];
  for (const t of tcols) for (const s of scols) predicates.push(`t.${t}=s.${s}`);
  predicates.push(
    "s.s4=t.t1", "s.s2==t.t1", "t.t4=s.s4 COLLATE NOCASE", "t.t4 COLLATE RTRIM=s.s4",
    "t.t6=s.s1 COLLATE BINARY", "t.t6=s.s7", "t.t7=s.s6", "t.rowid=s.s0", "t.t0=s.rowid",
    // `||` keeps this out of the hash, so the unhashed slot loop is checked too.
    "t.t1=s.s1 AND s.s1||'' IS s.s1",
  );
  const queries: Record<string, string> = {
    seedt: `INSERT INTO t(id,${tcols.join(",")}) VALUES${keys.map((k, i) => `(${i + 1},${tcols.map(() => k).join(",")})`).join(",")}`,
    seeds: `INSERT INTO s(id,g,${scols.join(",")}) VALUES${keys.map((k, i) => `(${i + 1},${i + 1},${scols.map(() => k).join(",")})`).join(",")}`,
    hits: "SELECT id,hits FROM t WHERE hits<>'' ORDER BY id",
    reset: "UPDATE t SET hits=''",
  };
  const runs: [string, Value[]?][] = [["seedt"], ["seeds"]];
  predicates.forEach((p, i) => {
    queries[`q${i}`] = `UPDATE t SET hits=hits||','||s.id FROM s WHERE ${p} AND s.g=?1`;
    for (let g = 1; g <= keys.length; g++) runs.push([`q${i}`, [BigInt(g)]]);
    runs.push(["hits"], ["reset"]);
  });
  await compareRuns(matrixSchema, queries, runs);
});

test("UPDATE FROM hash buckets reject multiple matches before any write", async () => {
  const schema = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY,k TEXT,i INTEGER,n INTEGER)",
    "CREATE TABLE s(k TEXT COLLATE NOCASE,u,n INTEGER)",
  ];
  const queries = [
    { name: "seedt", sql: "INSERT INTO t VALUES(1,'a',1,0),(2,'b',2,0)", write: true },
    { name: "seeds", sql: "INSERT INTO s VALUES('a',1,10),('A',1.0,11),('b','x',12)", write: true },
    // BINARY from the left column: one match per row, so this succeeds.
    { name: "ok", sql: "UPDATE t SET n=s.n FROM s WHERE t.k=s.k RETURNING id,n", write: true },
    { name: "nocase", sql: "UPDATE t SET n=s.n FROM s WHERE s.k=t.k", write: true },
    { name: "numeric", sql: "UPDATE t SET n=s.n FROM s WHERE t.i=s.u", write: true },
    { name: "get", sql: "SELECT * FROM t ORDER BY id" },
  ];
  const paths = await sixPaths(schema, queries);
  const native = new NodeDatabase(":memory:");
  try {
    schema.forEach((sql) => native.raw.exec(sql));
    native.raw.exec(queries[0]!.sql);
    native.raw.exec(queries[1]!.sql);
    const ok = nativeValues(native, queries[2]!.sql);
    for (const name of ["nocase", "numeric"]) assert.doesNotThrow(() => native.raw.exec(queries.find((q) => q.name === name)!.sql));
    for (const p of paths) {
      await p.execute("seedt");
      await p.execute("seeds");
      assert.deepEqual(await p.execute("ok"), ok);
      const before = await p.execute("get");
      for (const name of ["nocase", "numeric"]) {
        await assert.rejects(p.execute(name), /multiple source rows/);
        assert.deepEqual(await p.execute("get"), before);
      }
    }
  } finally {
    native.close();
    await Promise.all(paths.map((p) => p.close()));
  }
});

const rows = (table: string, n: number, values: string) =>
  `INSERT INTO ${table} SELECT ${values} FROM (WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM c WHERE x<${n}) SELECT x FROM c)`;

test("UPDATE FROM hash joins pass the pair limit, and unhashed joins still reject at it", { timeout: 600000 }, async () => {
  const schema = ["CREATE TABLE t(id INTEGER PRIMARY KEY,k TEXT,n INTEGER)", "CREATE TABLE s(id INTEGER PRIMARY KEY,k TEXT,n INTEGER)"];
  await compareSixQueries([
    "UPDATE t SET n=s.n+t.id FROM s WHERE t.k=s.k AND s.n%3<>0",
    "SELECT count(*),sum(n),count(n) FROM t",
    "UPDATE t SET n=d.total FROM (SELECT k,sum(n) AS total FROM s GROUP BY k) AS d WHERE d.k=t.k",
    "SELECT count(*),sum(n),count(n) FROM t",
  ], schema, [rows("t", 1100, "x,'k'||x,NULL"), rows("s", 1100, "x,'k'||(1101-x),x")]);
  const queries = [
    { name: "seedt", sql: rows("t", 1001, "x,'k'||x,0"), write: true },
    { name: "seeds", sql: rows("s", 1000, "x,'k'||x,x"), write: true },
    { name: "bad", sql: "UPDATE t SET n=s.n FROM s WHERE t.k||''=s.k", write: true },
    { name: "get", sql: "SELECT count(*),sum(n) FROM t" },
  ];
  const paths = await sixPaths(schema, queries);
  try {
    for (const p of paths) {
      await p.execute("seedt");
      await p.execute("seeds");
      await assert.rejects(p.execute("bad"), /UPDATE FROM join resource limit/);
      assert.deepEqual(await p.execute("get"), [[1001n, 0n]]);
    }
  } finally {
    await Promise.all(paths.map((p) => p.close()));
  }
});

test("UPDATE FROM sources outside the hash fall back with SQLite results", async () => {
  await compareSixQueries([
    "UPDATE t SET n=s2.w FROM s JOIN s2 USING(k) WHERE t.tk=k RETURNING id,n",
    "UPDATE t SET n=s2.w+1 FROM s NATURAL JOIN s2 WHERE k=t.tk RETURNING id,n",
    "UPDATE t SET n=u.v FROM (SELECT k,v FROM s UNION ALL SELECT k,w FROM s2 WHERE k='z') AS u WHERE t.tk=u.k RETURNING id,n",
    "UPDATE t SET n=d.j->>'$.a' FROM (SELECT 'b' AS k,json('{\"a\":7}') AS j) AS d WHERE t.tk=d.k RETURNING id,n",
    "UPDATE t SET n=coalesce(s2.w,-1) FROM s LEFT JOIN s2 ON s.k=s2.k AND s2.w>20 WHERE t.tk=s.k RETURNING id,n",
    "UPDATE t SET n=d.rowid FROM (SELECT v AS rowid,k FROM s) AS d WHERE t.tk=d.k RETURNING id,n",
    "UPDATE t SET n=s.v FROM s WHERE t.tk=s.k AND abs(s.v)>0 RETURNING id,n",
    "SELECT * FROM t ORDER BY id",
  ], [
    "CREATE TABLE t(id INTEGER PRIMARY KEY,tk TEXT,n INTEGER)",
    "CREATE TABLE s(k TEXT,v INTEGER)",
    "CREATE TABLE s2(k TEXT,w INTEGER)",
  ], [
    "INSERT INTO t VALUES(1,'a',0),(2,'b',0),(3,'z',0)",
    "INSERT INTO s VALUES('a',1),('b',2)",
    "INSERT INTO s2 VALUES('a',10),('b',20),('z',30)",
  ]);
});

test("UPDATE FROM hash joins keep real rowid columns apart from hidden rowids", async () => {
  await compareSixQueries([
    "UPDATE t SET x=s.rowid||':'||s.oid||':'||s._rowid_ FROM s WHERE t.k=s.k RETURNING id,x",
    "UPDATE t SET x=s.rowid||':'||s.oid FROM s WHERE t.k=s.k AND s.rowid>s.oid RETURNING id,x",
    "UPDATE t SET x=u.rowid||':'||u.v FROM u WHERE t.k=u.k RETURNING id,x",
    "UPDATE t SET x=u.rowid FROM u WHERE t.k=u.k AND u.rowid=t.id RETURNING id,x",
    "UPDATE t SET x=t.rowid||':'||u.oid FROM u WHERE u.k=t.k RETURNING id,x",
    "UPDATE t SET x=s.k FROM s WHERE t.r=s.rowid RETURNING id,x",
    "UPDATE t SET x=s.k||'!' FROM s WHERE s.oid=t.r/100 RETURNING id,x",
    "UPDATE t SET x=s.k||'?' FROM s WHERE s.oid=t.id AND t.k=s.k RETURNING id,x",
  ], [
    "CREATE TABLE t(id INTEGER PRIMARY KEY,k TEXT,r INTEGER,x)",
    "CREATE TABLE s(k TEXT,rowid INTEGER)",
    "CREATE TABLE u(k TEXT,v)",
  ], [
    "INSERT INTO t VALUES(1,'a',100,0),(2,'b',200,0)",
    "INSERT INTO s(k,rowid) VALUES('a',100),('b',200)",
    "INSERT INTO u VALUES('a',7),('b',8)",
  ]);
});

test("UPDATE FROM hash joins reread rows changed by triggers and cascades", async () => {
  await compareSixQueries([
    "UPDATE t SET n=t.m+s.n FROM s WHERE t.k=s.k RETURNING id,n,m",
    "SELECT * FROM t ORDER BY id",
    "UPDATE parent SET k=s.next FROM s WHERE parent.n=s.n RETURNING k,n",
    "SELECT * FROM child ORDER BY id",
  ], [
    "CREATE TABLE t(id INTEGER PRIMARY KEY,k TEXT,n INTEGER,m INTEGER)",
    "CREATE TABLE s(k TEXT,n INTEGER,next TEXT)",
    "CREATE TRIGGER bump AFTER UPDATE OF n ON t BEGIN UPDATE t SET m=m+10 WHERE id=NEW.id+1; END",
    "CREATE TABLE parent(k TEXT PRIMARY KEY,n INTEGER)",
    "CREATE TABLE child(id INTEGER PRIMARY KEY,p TEXT REFERENCES parent(k) ON UPDATE CASCADE)",
  ], [
    "INSERT INTO t VALUES(1,'a',0,0),(2,'b',0,0),(3,'c',0,0)",
    "INSERT INTO s VALUES('a',1,'pa'),('b',2,'pb'),('c',3,'pc')",
    "INSERT INTO parent VALUES('x',1),('y',2)",
    "INSERT INTO child VALUES(1,'x'),(2,'y'),(3,'x')",
  ]);
});

test("UPDATE FROM in UTF-16 databases keeps the unhashed join", () => {
  for (const encoding of ["UTF-16le", "UTF-16be"]) {
    const native = new NodeDatabase(":memory:"), db = new MoonDatabase();
    try {
      for (const sql of [
        `PRAGMA encoding='${encoding}'`,
        "CREATE TABLE t(id INTEGER PRIMARY KEY,k TEXT COLLATE NOCASE,n INTEGER)",
        "CREATE TABLE s(k,n INTEGER)",
        "INSERT INTO t VALUES(1,'a',0),(2,'É',0),(3,'b ',0),(4,'2',0)",
        "INSERT INTO s VALUES('A',1),('é',2),('b',3),(2,4)",
      ]) {
        native.raw.exec(sql);
        db.run(sql);
      }
      for (const sql of ["UPDATE t SET n=s.n FROM s WHERE t.k=s.k RETURNING id,n", "SELECT * FROM t ORDER BY id"])
        assert.deepEqual(db.values(sql), nativeValues(native, sql), `${encoding}: ${sql}`);
    } finally {
      native.close();
      db.close();
    }
  }
});

test("GROUP BY keys group like SQLite comparisons", async () => {
  const x = [
    "1", "1.0", "'1'", "NULL", "NULL", "-0.0", "0", "'a'", "'A'", "'a '", "x'61'",
    "9223372036854775807", "9223372036854775807.0", "-9223372036854775808.0", "-9223372036854775808",
    "'a'||char(0)||'b'", "'a'||char(0)||'c'", "'A'||char(0)||'d'", "'É'", "'é'",
  ];
  const groups = (by: string) => `SELECT count(*),min(id),max(id),sum(id) FROM g GROUP BY ${by} ORDER BY min(id)`;
  await compareSixQueries(
    ["x", "x COLLATE NOCASE", "x COLLATE RTRIM", "y", "z", "r", "x,y", "y COLLATE BINARY,z"].map(groups),
    ["CREATE TABLE g(id INTEGER PRIMARY KEY,x,y TEXT COLLATE NOCASE,z TEXT COLLATE RTRIM,r REAL)"],
    [`INSERT INTO g(id,x,y,z,r) VALUES${x.map((v, i) => `(${i + 1},${v},${v},${v},${v})`).join(",")}`],
  );
});
