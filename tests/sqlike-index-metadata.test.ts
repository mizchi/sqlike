import { test } from "node:test";
import assert from "node:assert/strict";
import { compareQueries, sqlikePaths } from "./compatibility/sqlike-paths.ts";

test("index metadata matches SQLite explicit, partial, expression and implicit rowid indexes", async () => {
  const schema = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT COLLATE NOCASE,b BLOB UNIQUE,UNIQUE(a,id))",
    "CREATE INDEX ix ON t(a COLLATE BINARY DESC,id)",
    "CREATE UNIQUE INDEX partial ON t(lower(a)) WHERE id>0",
    "CREATE INDEX collated_expression ON t(substr(a COLLATE NOCASE,1))",
  ];
  await compareQueries(
    [
      "PRAGMA index_list(t)",
      ...[
        "ix",
        "partial",
        "collated_expression",
        "sqlite_autoindex_t_1",
        "sqlite_autoindex_t_2",
        "missing",
      ].flatMap((n) => [`PRAGMA index_info(${n})`, `PRAGMA index_xinfo(${n})`]),
      "PRAGMA index_list(missing)",
    ],
    schema,
  );
});

test("WITHOUT ROWID metadata distinguishes key columns from auxiliary payload", async () => {
  await compareQueries(
    [
      "PRAGMA index_list(t)",
      ...["t", "ix", "sqlite_autoindex_t_1"].flatMap((n) => [
        `PRAGMA index_info(${n})`,
        `PRAGMA index_xinfo(${n})`,
      ]),
    ],
    [
      "CREATE TABLE t(a TEXT COLLATE NOCASE,b INTEGER,c BLOB,PRIMARY KEY(a,b)) WITHOUT ROWID",
      "CREATE INDEX ix ON t(b DESC,c)",
    ],
  );
});

test("implicit indexes are numbered as the table declares its PRIMARY KEY and UNIQUE constraints", async () => {
  // The table SQL gives the PRIMARY KEY's place among the UNIQUE constraints
  // (`table_primary_slot`); an INTEGER key of a WITHOUT ROWID table comes last.
  for (const table of [
    "CREATE TABLE t(a TEXT PRIMARY KEY,b TEXT UNIQUE)",
    "CREATE TABLE t(a TEXT UNIQUE,b TEXT PRIMARY KEY)",
    "CREATE TABLE t(a TEXT,b TEXT UNIQUE,c,UNIQUE(c,a),PRIMARY KEY(c DESC),UNIQUE(a))",
    "CREATE TABLE t(a TEXT PRIMARY KEY,b TEXT UNIQUE) WITHOUT ROWID",
    "CREATE TABLE t(a INTEGER,b TEXT,UNIQUE(b),PRIMARY KEY(a)) WITHOUT ROWID",
    "CREATE TABLE t(a INTEGER PRIMARY KEY,b TEXT UNIQUE) WITHOUT ROWID",
    "CREATE TABLE t(a INTEGER PRIMARY KEY DESC,b TEXT UNIQUE) WITHOUT ROWID",
  ])
    await compareQueries(
      [
        "PRAGMA index_list(t)",
        ...["t", "sqlite_autoindex_t_1", "sqlite_autoindex_t_2", "sqlite_autoindex_t_3"].flatMap((n) => [
          `PRAGMA index_info(${n})`,
          `PRAGMA index_xinfo(${n})`,
        ]),
      ],
      [table],
    );
});
