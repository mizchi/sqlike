import { test } from "node:test";
import assert from "node:assert/strict";
import { sixPaths } from "./compatibility/six-paths.ts";
import { NodeDatabase } from "../adapters/node-database.ts";
import { nativeValues } from "./compatibility/native-values.ts";
import { MoonDatabase } from "../adapters/moon-database.ts";

// SQLite 3.53/3.54 statement visibility for INSERT / UPDATE / DELETE:
// WHERE is tested for every row before the first write; a subquery that does
// not depend on the row runs once, at first use; RETURNING runs a subquery per
// row when the SELECT it holds names the target in its own FROM; INSERT VALUES
// are computed first when INSERT triggers or RETURNING exist or a value reads
// the target table.
type Case = {
  name: string;
  schema: string[];
  seed: string[];
  sql: string;
  foreignKeys?: boolean;
};

const t = "CREATE TABLE t(id INTEGER PRIMARY KEY,v,w)",
  t3 = "INSERT INTO t VALUES(1,0,0),(2,0,0),(3,0,0)",
  log = "CREATE TABLE log(id)",
  logUpdate =
    "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN INSERT INTO log VALUES(new.id); END",
  logDelete =
    "CREATE TRIGGER tr AFTER DELETE ON t BEGIN INSERT INTO log VALUES(old.id); END",
  logInsert =
    "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO log VALUES(new.id); END",
  parent = "CREATE TABLE p(id INTEGER PRIMARY KEY,n)",
  p3 = "INSERT INTO p VALUES(1,0),(2,0),(3,0)",
  c3 = "INSERT INTO c VALUES(1),(2),(3)";

const cases: Case[] = [
  // WHERE is evaluated for all rows before the first write.
  {
    name: "a trigger change does not unmatch a later row",
    schema: [
      t,
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE t SET v=5 WHERE id=new.id+1; END",
    ],
    seed: [t3],
    sql: "UPDATE t SET w=1 WHERE v=0 RETURNING id,v,w",
  },
  {
    name: "a row deleted by a trigger is skipped",
    schema: [
      t,
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN DELETE FROM t WHERE id=new.id+1; END",
    ],
    seed: [t3],
    sql: "UPDATE t SET w=1 WHERE v=0 RETURNING id",
  },
  {
    name: "a row inserted by a trigger is not updated",
    schema: [
      t,
      "CREATE TRIGGER tr AFTER UPDATE ON t WHEN new.id=1 BEGIN INSERT INTO t VALUES(4,0,0); END",
    ],
    seed: [t3],
    sql: "UPDATE t SET w=1 WHERE v=0 RETURNING id",
  },
  {
    name: "SET reads the row as a trigger left it",
    schema: [
      t,
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE t SET v=7 WHERE id=new.id+1; END",
    ],
    seed: [t3],
    sql: "UPDATE t SET w=v+100 RETURNING id,v,w",
  },
  {
    name: "DELETE tests every row before deleting",
    schema: [
      t,
      "CREATE TRIGGER tr AFTER DELETE ON t BEGIN UPDATE t SET v=5 WHERE id=old.id+1; END",
    ],
    seed: [t3],
    sql: "DELETE FROM t WHERE v=0 RETURNING id,v",
  },
  {
    name: "WHERE IN over the target sees no write",
    schema: [t],
    seed: [t3],
    sql: "UPDATE t SET v=1 WHERE id IN (SELECT id+1 FROM t WHERE v=0) RETURNING id",
  },
  {
    name: "WHERE scalar over the target sees no write",
    schema: [t],
    seed: [t3],
    sql: "UPDATE t SET v=1 WHERE (SELECT count(*) FROM t WHERE v=1)<2 RETURNING id",
  },
  {
    name: "a late CASE arm in WHERE sees no write",
    schema: [t],
    seed: [t3],
    sql: "UPDATE t SET v=1 WHERE CASE WHEN id=3 THEN (SELECT count(*) FROM t WHERE v=1)=0 ELSE 1 END RETURNING id",
  },
  {
    name: "a correlated WHERE subquery sees no write",
    schema: [t],
    seed: [t3],
    sql: "UPDATE t SET v=1 WHERE EXISTS(SELECT 1 FROM t AS o WHERE o.id=t.id-1 AND o.v=0) RETURNING id",
  },
  {
    name: "DELETE WHERE IN over the target",
    schema: [t],
    seed: [t3],
    sql: "DELETE FROM t WHERE id IN (SELECT id+1 FROM t) RETURNING id",
  },
  {
    name: "DELETE WHERE correlated over the target",
    schema: [t],
    seed: [t3],
    sql: "DELETE FROM t WHERE EXISTS(SELECT 1 FROM t AS o WHERE o.id=t.id-1) RETURNING id",
  },
  {
    name: "DELETE WHERE IN over a table a trigger changes",
    schema: [
      t,
      "CREATE TABLE u(x)",
      "CREATE TRIGGER tr AFTER DELETE ON t BEGIN DELETE FROM u WHERE x=old.id+1; END",
    ],
    seed: [t3, "INSERT INTO u VALUES(1),(2),(3)"],
    sql: "DELETE FROM t WHERE id IN (SELECT x FROM u) RETURNING id",
  },
  {
    name: "DELETE WHERE IN over a compound",
    schema: [t],
    seed: ["INSERT INTO t VALUES(1,0,0),(2,0,0),(3,0,0),(4,0,0)"],
    sql: "DELETE FROM t WHERE id IN (SELECT id+1 FROM t UNION SELECT 1) RETURNING id",
  },
  {
    name: "UPDATE WHERE IN over a grouped join with the target",
    schema: [t, "CREATE TABLE u(k,g)"],
    seed: [
      "INSERT INTO t VALUES(1,0,0),(2,0,0),(3,0,0),(4,0,0)",
      "INSERT INTO u VALUES(1,1),(2,1),(3,2)",
    ],
    sql: "UPDATE t SET v=v+1 WHERE id IN (SELECT max(t2.id) FROM u JOIN t AS t2 ON t2.id=u.k GROUP BY g) RETURNING id,v",
  },
  {
    name: "WHERE IN over many target rows",
    schema: [t],
    seed: [
      "INSERT INTO t VALUES" +
        Array.from({ length: 300 }, (_, i) => `(${i + 1},0,0)`).join(","),
    ],
    sql: "UPDATE t SET v=1 WHERE id IN (SELECT id+1 FROM t WHERE v=0 AND id%3=0) RETURNING id",
  },
  // Subqueries that do not depend on the row run once, at first use.
  {
    name: "a correlated SET subquery sees trigger writes",
    schema: [t, log, logUpdate],
    seed: [t3],
    sql: "UPDATE t SET w=(SELECT count(*) FROM log WHERE id<t.id+100) RETURNING id,w",
  },
  {
    name: "SET scalar, EXISTS and IN run once",
    schema: [t, log, logUpdate],
    seed: [t3],
    sql: "UPDATE t SET v=(SELECT count(*) FROM log), w=EXISTS(SELECT 1 FROM log) + (1 IN (SELECT id FROM log)) RETURNING id,v,w",
  },
  {
    name: "each occurrence of the same SET text has its own first use",
    schema: [t],
    seed: [t3],
    sql: "UPDATE t SET v=(SELECT count(*) FROM t WHERE v=1)+1, w=CASE WHEN id=3 THEN (SELECT count(*) FROM t WHERE v=1) END RETURNING id,v,w",
  },
  {
    name: "a SET IN over the target is held from first use",
    schema: [t],
    seed: [t3],
    sql: "UPDATE t SET v=1, w=CASE WHEN id=3 THEN (1 IN (SELECT id FROM t WHERE v=0)) END RETURNING id,v,w",
  },
  {
    name: "WHERE and SET with the same text are separate",
    schema: [t],
    seed: [t3],
    sql: "UPDATE t SET v=1, w=(2 IN (SELECT id FROM t WHERE v=0)) WHERE 2 IN (SELECT id FROM t WHERE v=0) RETURNING id,v,w",
  },
  {
    name: "a correlated subquery holds its independent inner subquery",
    schema: [t, log, logUpdate],
    seed: [t3],
    sql: "UPDATE t SET v=(SELECT count(*) FROM t AS o WHERE o.id<=t.id AND o.id IN (SELECT id FROM log)) RETURNING id,v",
  },
  {
    name: "a row-value IN is held from first use",
    schema: [t],
    seed: [t3],
    sql: "UPDATE t SET v=1, id=CASE WHEN (id+1,0) IN (SELECT id,v FROM t) THEN id+10 ELSE id END RETURNING id,v",
  },
  {
    name: "a trigger body subquery runs once per body statement",
    schema: [
      "CREATE TABLE t(id INTEGER PRIMARY KEY,v)",
      "CREATE TABLE log(id,n)",
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN INSERT INTO log VALUES(new.id,0),(new.id,0); UPDATE log SET n=(SELECT count(*) FROM log WHERE id=new.id AND n=0) WHERE id=new.id; END",
    ],
    seed: ["INSERT INTO t VALUES(1,0),(2,0),(3,0)"],
    sql: "UPDATE t SET v=1",
  },
  {
    name: "a trigger body IN reads its own target once",
    schema: [
      "CREATE TABLE t(id INTEGER PRIMARY KEY,v)",
      "CREATE TABLE u(x INTEGER PRIMARY KEY,y)",
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN UPDATE u SET y=1 WHERE x IN (SELECT x+1 FROM u WHERE y=0); END",
    ],
    seed: [
      "INSERT INTO t VALUES(1,0),(2,0)",
      "INSERT INTO u VALUES(1,0),(2,0),(3,0)",
    ],
    sql: "UPDATE t SET v=1",
  },
  {
    name: "nested trigger statements keep the outer statement's results",
    schema: [
      t,
      log,
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN INSERT INTO log SELECT count(*) FROM log; END",
    ],
    seed: [t3],
    sql: "UPDATE t SET v=(SELECT count(*) FROM log) RETURNING id,v,(SELECT count(*) FROM log)",
  },
  // RETURNING.
  {
    name: "RETURNING over another table runs once",
    schema: [t, log, logUpdate],
    seed: [t3],
    sql: "UPDATE t SET v=1 RETURNING id,(SELECT count(*) FROM log), 1 IN (SELECT id FROM log), EXISTS(SELECT 1 FROM log)",
  },
  {
    name: "a correlated RETURNING subquery sees trigger writes",
    schema: [t, log, logUpdate],
    seed: [t3],
    sql: "UPDATE t SET v=1 RETURNING id,(SELECT count(*) FROM log WHERE id<>t.id+100)",
  },
  {
    name: "RETURNING that names the target runs per row",
    schema: [t],
    seed: [t3],
    sql: "UPDATE t SET v=1 RETURNING id,(SELECT count(*) FROM t WHERE v=1), 3 IN (SELECT id FROM t WHERE v=0), EXISTS(SELECT 1 FROM t WHERE v=0)",
  },
  {
    name: "RETURNING with only a nested target reference runs once",
    schema: [t, log, logUpdate],
    seed: [t3],
    sql: "UPDATE t SET v=1 RETURNING id,(SELECT count(*) FROM log WHERE id IN (SELECT id FROM t WHERE v=1))",
  },
  {
    name: "RETURNING compounds follow their final arm",
    schema: [t, "CREATE TABLE u(x)"],
    seed: [t3],
    sql: "UPDATE t SET v=1 RETURNING id,(SELECT count(*) FROM u UNION ALL SELECT count(*) FROM t WHERE v=1 LIMIT 1 OFFSET 1),(SELECT count(*) FROM t WHERE v=1 UNION ALL SELECT count(*) FROM u LIMIT 1)",
  },
  {
    name: "RETURNING through a view, FROM subquery or CTE runs once",
    schema: [t, "CREATE VIEW vt AS SELECT * FROM t"],
    seed: [t3],
    sql: "UPDATE t SET v=1 RETURNING id,(SELECT count(*) FROM vt WHERE v=1),(SELECT count(*) FROM (SELECT * FROM t WHERE v=1)),(WITH t AS (SELECT 1 AS v) SELECT count(*) FROM t)",
  },
  {
    name: "DELETE RETURNING runs before AFTER triggers",
    schema: [t, log, logDelete],
    seed: [t3],
    sql: "DELETE FROM t RETURNING id,(SELECT count(*) FROM log),(SELECT count(*) FROM log WHERE id<>t.id+100)",
  },
  {
    name: "DELETE RETURNING over the target",
    schema: [t],
    seed: [t3],
    sql: "DELETE FROM t RETURNING id,(SELECT count(*) FROM t),(SELECT count(*) FROM (SELECT * FROM t))",
  },
  {
    name: "UPDATE FROM computes SET first and holds RETURNING",
    schema: [t, log, "CREATE TABLE s(k)", logUpdate],
    seed: [t3, "INSERT INTO s VALUES(1),(2),(3)"],
    sql: "UPDATE t SET v=(SELECT count(*) FROM log), w=(SELECT count(*) FROM log WHERE id<>t.id+100) FROM s WHERE s.k=t.id RETURNING id,v,w,(SELECT count(*) FROM log),(SELECT count(*) FROM log WHERE id<>t.id+100)",
  },
  // Foreign key actions.
  {
    name: "RETURNING sees the row's cascade",
    schema: [
      parent,
      "CREATE TABLE c(pid REFERENCES p(id) ON DELETE CASCADE)",
    ],
    seed: [p3, c3],
    sql: "DELETE FROM p RETURNING id,(SELECT count(*) FROM c), 3 IN (SELECT pid FROM c),(SELECT count(*) FROM c WHERE pid<>p.id+100)",
    foreignKeys: true,
  },
  {
    name: "SET and RETURNING see update cascades",
    schema: [
      parent,
      "CREATE TABLE c(pid REFERENCES p(id) ON UPDATE CASCADE)",
    ],
    seed: [p3, c3],
    sql: "UPDATE p SET id=id+10, n=(SELECT count(*) FROM c WHERE pid>10) + 10*(SELECT count(*) FROM c WHERE pid>10 AND p.id>0) RETURNING id,n,(SELECT count(*) FROM c WHERE pid>10 AND p.id>0)",
    foreignKeys: true,
  },
  {
    name: "a self cascade removes later matched rows",
    schema: [
      "CREATE TABLE n(id INTEGER PRIMARY KEY,parent REFERENCES n(id) ON DELETE CASCADE)",
    ],
    seed: ["INSERT INTO n VALUES(1,NULL),(2,1),(3,2),(4,NULL)"],
    sql: "DELETE FROM n WHERE id IN (1,2,3) RETURNING id",
    foreignKeys: true,
  },
  {
    name: "a self cascade changes later matched rows",
    schema: [
      "CREATE TABLE n(id INTEGER PRIMARY KEY,parent REFERENCES n(id) ON UPDATE CASCADE,k)",
    ],
    seed: ["INSERT INTO n VALUES(1,NULL,0),(2,1,0),(3,2,0)"],
    sql: "UPDATE n SET id=id+10, k=parent RETURNING id,parent,k",
    foreignKeys: true,
  },
  // INSERT.
  {
    name: "INSERT VALUES are computed first under an INSERT trigger",
    schema: [t, log, logInsert],
    seed: [t3],
    sql: "INSERT INTO t VALUES(4,(SELECT count(*) FROM log),(SELECT count(*) FROM t)),(5,(SELECT count(*) FROM log),(SELECT count(*) FROM t))",
  },
  {
    name: "INSERT RETURNING runs once or per row",
    schema: [t, log, logInsert],
    seed: [t3],
    sql: "INSERT INTO t VALUES(4,0,0),(5,0,0) RETURNING id,(SELECT count(*) FROM log),(SELECT count(*) FROM log WHERE id<>t.id+100),(SELECT count(*) FROM t)",
  },
  {
    name: "INSERT SELECT reads before the first row",
    schema: [t, log, logInsert],
    seed: [t3],
    sql: "INSERT INTO t SELECT id+10,(SELECT count(*) FROM log),(SELECT count(*) FROM t) FROM t RETURNING id,v,w",
  },
  {
    name: "INSERT VALUES rows see earlier rows without triggers",
    schema: [t],
    seed: [],
    sql: "INSERT INTO t VALUES(1,last_insert_rowid(),0),(2,last_insert_rowid(),0)",
  },
  {
    name: "INSERT RETURNING computes VALUES first",
    schema: [t],
    seed: [],
    sql: "INSERT INTO t VALUES(1,last_insert_rowid(),0),(2,last_insert_rowid(),0) RETURNING id,v",
  },
  {
    name: "INSERT under an UPDATE trigger still streams VALUES",
    schema: [t, log, logUpdate],
    seed: [],
    sql: "INSERT INTO t VALUES(1,last_insert_rowid(),0),(2,last_insert_rowid(),0)",
  },
  {
    name: "INSERT under a BEFORE INSERT trigger computes VALUES first",
    schema: [
      t,
      "CREATE TRIGGER tr BEFORE INSERT ON t BEGIN SELECT 1; END",
    ],
    seed: [],
    sql: "INSERT INTO t VALUES(1,last_insert_rowid(),0),(2,last_insert_rowid(),0)",
  },
  {
    name: "INSERT VALUES that read the target are computed first",
    schema: [t, "CREATE VIEW vt AS SELECT * FROM t", "CREATE TABLE u(x)"],
    seed: ["INSERT INTO u VALUES(1),(2),(3)"],
    sql: "INSERT INTO t VALUES(1,last_insert_rowid(),0),(2,(SELECT max(id) FROM t),(SELECT count(*) FROM vt)),(3,(SELECT count(*) FROM (SELECT * FROM t)),(SELECT count(*) FROM u WHERE x IN (SELECT id FROM t)))",
  },
  {
    name: "INSERT VALUES over other tables or a shadowing CTE stream",
    schema: [t, "CREATE TABLE u(x)"],
    seed: ["INSERT INTO u VALUES(1)"],
    sql: "INSERT INTO t VALUES(1,last_insert_rowid(),0),(2,(SELECT count(*) FROM u),(WITH t(a) AS (SELECT 5) SELECT a FROM t)),(3,last_insert_rowid(),0)",
  },
  {
    name: "UPSERT SET and WHERE run once",
    schema: [t, log, logUpdate],
    seed: [t3],
    sql: "INSERT INTO t VALUES(1,0,0),(2,0,0),(3,0,0) ON CONFLICT(id) DO UPDATE SET w=(SELECT count(*) FROM log) WHERE (SELECT count(*) FROM log)<2 RETURNING id,w",
  },
  {
    name: "UPSERT SET over the target and excluded",
    schema: [t],
    seed: [t3],
    sql: "INSERT INTO t VALUES(1,5,0),(2,6,0),(3,7,0) ON CONFLICT(id) DO UPDATE SET v=(SELECT count(*) FROM t WHERE v=0), w=(SELECT count(*) FROM t WHERE v<excluded.v AND v=0) RETURNING id,v,w",
  },
  // Computed VALUES keep their storage class and are not evaluated again.
  {
    name: "INSERT staged VALUES keep values, affinity and explicit rowids",
    schema: ["CREATE TABLE s(a INTEGER,b TEXT)"],
    seed: [],
    sql: "INSERT INTO s(rowid,a,b) VALUES((SELECT 5),'1',2),('6',(SELECT '3'),(SELECT 4.0)) RETURNING rowid,a,typeof(a),b,typeof(b)",
  },
  // Only CTEs that a FROM names decide whether VALUES read the target.
  {
    name: "INSERT VALUES ignore an unused CTE over the target",
    schema: [t],
    seed: [],
    sql: "INSERT INTO t VALUES(1,last_insert_rowid(),0),(2,(WITH unused AS (SELECT * FROM t) SELECT last_insert_rowid()),(WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT count(*) FROM c))",
  },
  {
    name: "INSERT VALUES through a CTE chain read the target",
    schema: [t],
    seed: [],
    sql: "INSERT INTO t VALUES(1,last_insert_rowid(),0),(2,(WITH a AS (SELECT * FROM t), b AS (SELECT * FROM a) SELECT last_insert_rowid()+count(*) FROM b),0)",
  },
  {
    name: "INSERT VALUES through a recursive CTE named like the target stream",
    schema: [t],
    seed: [],
    sql: "INSERT INTO t VALUES(1,0,0),(2,(WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM t WHERE n<2) SELECT last_insert_rowid() FROM t LIMIT 1),0)",
  },
  {
    name: "INSERT VALUES resolve a CTE body with the CTEs before it",
    schema: [t],
    seed: ["INSERT INTO t VALUES(1,1,0)"],
    sql: "INSERT INTO t VALUES(2,0,0),(3,(WITH c AS (SELECT count(*) AS n FROM t), t AS (SELECT 0 AS n) SELECT n FROM c),(WITH a AS (SELECT count(*) AS n FROM t) SELECT n FROM (WITH t AS (SELECT 0 AS id) SELECT n FROM a) AS d))",
  },
  // Correlation is decided where each subquery is evaluated.
  {
    name: "a TRUE column outside the subquery keeps it once",
    schema: ['CREATE TABLE t(id INTEGER PRIMARY KEY,v,"true")'],
    seed: ["INSERT INTO t VALUES(1,1,0),(2,2,0)"],
    sql: "UPDATE t SET v=(SELECT sum(v) FROM t)+(SELECT count(*) FROM t AS q WHERE true) RETURNING id,v",
  },
  {
    name: "a TRUE literal that reads the row runs per row",
    schema: [
      'CREATE TABLE t(id INTEGER PRIMARY KEY,v,"true")',
      "CREATE TABLE u(x)",
      "CREATE TRIGGER tr AFTER UPDATE ON t BEGIN INSERT INTO u VALUES(new.id); END",
    ],
    seed: ["INSERT INTO t VALUES(1,0,1),(2,0,2)"],
    sql: "UPDATE t SET v=(SELECT count(*) FROM u WHERE true=2) RETURNING id,v",
  },
  {
    name: "many dead subqueries do not end once semantics",
    schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY,v)"],
    seed: ["INSERT INTO t VALUES(1,1),(2,2)"],
    sql: `UPDATE t SET v=CASE ${Array.from({ length: 70 }, (_, i) => `WHEN 0 THEN (SELECT ${i})`).join(" ")} ELSE (SELECT sum(v) FROM t) END RETURNING id,v`,
  },
  {
    name: "an ORDER BY subquery reads the result alias",
    schema: [
      "CREATE TABLE driver(x)",
      "CREATE TABLE t(id INTEGER PRIMARY KEY,v)",
      "CREATE TABLE u(y)",
      "CREATE TRIGGER tr AFTER INSERT ON driver BEGIN UPDATE t SET v=(SELECT y AS x FROM u WHERE t.id>0 ORDER BY (SELECT x) DESC LIMIT 1); END",
    ],
    seed: ["INSERT INTO t VALUES(1,0),(2,0)", "INSERT INTO u VALUES(1),(2)"],
    sql: "INSERT INTO driver VALUES(7)",
  },
  {
    name: "subqueries in CTE, FROM subquery and view bodies run once",
    schema: [
      "CREATE TABLE t(id INTEGER PRIMARY KEY,v,w,z)",
      "CREATE VIEW vs AS SELECT (SELECT sum(v) FROM t) AS s",
    ],
    seed: ["INSERT INTO t VALUES(1,1,0,0),(2,2,0,0)"],
    sql: "UPDATE t SET v=(WITH c AS (SELECT (SELECT sum(v) FROM t) AS s) SELECT s FROM c WHERE t.id>0), w=(SELECT s FROM (SELECT (SELECT sum(v) FROM t) AS s) WHERE t.id>0), z=(SELECT s FROM vs WHERE t.id>0) RETURNING id,v,w,z",
  },
  {
    name: "a subquery beside a CTE that reads the row runs once",
    schema: [t],
    seed: ["INSERT INTO t VALUES(1,1,0),(2,2,0)"],
    sql: "UPDATE t SET v=(WITH c AS (SELECT t.id AS z) SELECT (SELECT sum(v) FROM t) FROM c WHERE z>0) RETURNING id,v",
  },
  {
    name: "a nested subquery resolves the enclosing CTEs",
    schema: [t, "CREATE TABLE c(n)"],
    seed: ["INSERT INTO t VALUES(1,1,0),(2,2,0)"],
    sql: "UPDATE t SET v=(WITH c AS (SELECT sum(v) AS s FROM t) SELECT (SELECT s FROM c) WHERE t.id>0), w=(WITH c(n) AS (SELECT t.id), d(n) AS (SELECT (SELECT n FROM c)) SELECT n FROM d) RETURNING id,v,w",
  },
  {
    name: "each view reference runs its subqueries once",
    schema: [
      t,
      log,
      logUpdate,
      "CREATE VIEW vt AS SELECT (SELECT count(*) FROM log) AS n",
    ],
    seed: [t3],
    sql: "UPDATE t SET v=(SELECT n FROM vt WHERE t.id>0), w=CASE WHEN id=3 THEN (SELECT n FROM vt WHERE t.id>0) END RETURNING id,v,w",
  },
  {
    name: "a view inside a view keeps one result per reference",
    schema: [
      t,
      "CREATE VIEW vs AS SELECT (SELECT sum(v) FROM t) AS s",
      "CREATE VIEW vv AS SELECT s FROM vs",
    ],
    seed: ["INSERT INTO t VALUES(1,1,0),(2,2,0)"],
    sql: "UPDATE t SET v=(SELECT s FROM vv WHERE t.id>0), w=CASE WHEN id=2 THEN (SELECT s FROM vv WHERE t.id>0)+(SELECT s FROM vs) END RETURNING id,v,w",
  },
  {
    name: "a view's own IN lookup reads the statement's result",
    schema: [
      t,
      "CREATE TABLE u(x)",
      "CREATE VIEW b AS SELECT 1 IN (SELECT v FROM t) AS b FROM u",
    ],
    seed: ["INSERT INTO t VALUES(1,1,0),(2,2,0)", "INSERT INTO u VALUES(1)"],
    sql: "UPDATE t SET v=(SELECT b+10 FROM b WHERE t.id>0) RETURNING id,v",
  },
  {
    name: "an IN inside a correlated subquery compares in its own scope",
    schema: [
      "CREATE TABLE t(id INTEGER PRIMARY KEY,x INTEGER,v)",
      "CREATE TABLE u(x)",
    ],
    seed: ["INSERT INTO t VALUES(1,1,0),(2,2,0)", "INSERT INTO u VALUES('1')"],
    sql: "UPDATE t SET v=(SELECT x IN (SELECT '01') FROM u WHERE t.id>0)+2*(x IN (SELECT '01')) RETURNING id,v",
  },
  {
    name: "once scalar and EXISTS results read the first row",
    schema: ["CREATE TABLE t(id INTEGER PRIMARY KEY,v)"],
    seed: ["INSERT INTO t VALUES(1,1),(2,2),(3,3)"],
    sql: "UPDATE t SET v=(SELECT v FROM t ORDER BY v DESC)+10*EXISTS(SELECT 1 FROM t WHERE v=3) RETURNING id,v",
  },
  // WITHOUT ROWID rows are read again by their original primary key.
  {
    name: "a WITHOUT ROWID cascade that moves a later key skips it",
    schema: [
      "CREATE TABLE n(a TEXT,b TEXT,PRIMARY KEY(a,b),UNIQUE(b),FOREIGN KEY(a) REFERENCES n(b) ON UPDATE CASCADE) WITHOUT ROWID",
    ],
    seed: ["INSERT INTO n VALUES('x','x'),('x','y')"],
    sql: "UPDATE n SET b=b||'z' RETURNING a,b",
    foreignKeys: true,
  },
  {
    name: "a WITHOUT ROWID row a trigger replaced is not a target",
    schema: [
      "CREATE TABLE w(k TEXT PRIMARY KEY,v) WITHOUT ROWID",
      "CREATE TRIGGER tr AFTER UPDATE ON w WHEN new.k='a' BEGIN DELETE FROM w WHERE k='b'; INSERT INTO w VALUES('c',0); END",
    ],
    seed: ["INSERT INTO w VALUES('a',0),('b',0)"],
    sql: "UPDATE w SET v=1 WHERE v=0 RETURNING k,v",
  },
  {
    name: "a WITHOUT ROWID key a trigger moved or reinserted",
    schema: [
      "CREATE TABLE w(k TEXT PRIMARY KEY,v) WITHOUT ROWID",
      "CREATE TRIGGER tr AFTER UPDATE ON w WHEN new.k='a' BEGIN UPDATE w SET k='bb' WHERE k='b'; DELETE FROM w WHERE k='c'; INSERT INTO w VALUES('c',7); END",
    ],
    seed: ["INSERT INTO w VALUES('a',0),('b',0),('c',0)"],
    sql: "UPDATE w SET v=v+1 RETURNING k,v",
  },
  {
    name: "a WITHOUT ROWID delete cascade removes later matched rows",
    schema: [
      "CREATE TABLE n(a TEXT,b TEXT,PRIMARY KEY(a,b),UNIQUE(b),FOREIGN KEY(a) REFERENCES n(b) ON DELETE CASCADE) WITHOUT ROWID",
    ],
    seed: ["INSERT INTO n VALUES('x','x'),('x','y'),('y','z')"],
    sql: "DELETE FROM n WHERE b<>'q' RETURNING a,b",
    foreignKeys: true,
  },
];

for (const c of cases)
  test(`DML visibility: ${c.name}`, async () => {
    const tables = [
      ...new Set(
        c.schema.flatMap((s) =>
          [...s.matchAll(/^CREATE TABLE (\w+)/g)].map((m) => m[1]!),
        ),
      ),
    ].sort();
    // WITHOUT ROWID tables have no rowid; both engines scan them in key order.
    const reads = tables.map((name) => ({
      name: `read_${name}`,
      sql: c.schema.some((s) =>
        new RegExp(`^CREATE TABLE ${name}\\b.*WITHOUT ROWID$`).test(s),
      )
        ? `SELECT * FROM ${name}`
        : `SELECT * FROM ${name} ORDER BY rowid`,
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

// A computed BLOB is stored as is; evaluating it again as an expression would
// hit the UTF-16 BLOB coercion rejection.
test("DML visibility: computed VALUES are stored as is in UTF-16 databases", () => {
  for (const encoding of ["UTF-16le", "UTF-16be"]) {
    const native = new NodeDatabase(":memory:"),
      db = new MoonDatabase();
    try {
      for (const sql of [
        `PRAGMA encoding='${encoding}'`,
        "CREATE TABLE src(i)",
        "INSERT INTO src VALUES(1)",
        "CREATE TABLE t(b BLOB)",
      ]) {
        native.raw.exec(sql);
        db.run(sql);
      }
      for (const sql of [
        "INSERT INTO t VALUES((SELECT x'01' FROM src)),(NULL) RETURNING 1",
        "SELECT b FROM t ORDER BY rowid",
      ])
        assert.deepEqual(db.values(sql), nativeValues(native, sql), sql);
    } finally {
      native.close();
      db.close();
    }
  }
});

// SQLite rejects this chain (it expands each reference past 200 FROM terms);
// SQLike computes each CTE once, and deciding whether VALUES read the target
// walks each CTE body once rather than once per reference.
test("DML visibility: INSERT VALUES over a long CTE chain", { timeout: 20000 }, () => {
  const chain = Array.from(
    { length: 24 },
    (_, i) => `c${i + 1} AS (SELECT a.x FROM c${i} a, c${i} b)`,
  ).join(", ");
  const db = new MoonDatabase();
  try {
    db.run("CREATE TABLE t(id INTEGER PRIMARY KEY,v,w)");
    db.run(
      `INSERT INTO t VALUES(1,last_insert_rowid(),0),(2,(WITH c0 AS (SELECT 1 AS x), ${chain} SELECT x+last_insert_rowid() FROM c24),0)`,
    );
    assert.deepEqual(db.values("SELECT * FROM t ORDER BY id"), [
      [1n, 0n, 0n],
      [2n, 2n, 0n],
    ]);
  } finally {
    db.close();
  }
});
