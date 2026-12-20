# Infer query types from the schema

`describeCatalog()` reads a catalog's DDL and named queries and returns the storage classes and nullability of each query's parameters and result columns. Names are resolved by SQLike's own SQL preparation, the same code that runs the query, so `*`, views, CTEs, USING joins, GROUP BY numbers and AS names resolve as they do at run time. No database is opened and no row is read.

Unreleased. It runs in Node (`@mizchi/sqlike/compiler`). The [Vite plugin](vite-aot.md#generated-types-and-reports) writes these types into its generated declarations.

```ts
import { describeCatalog } from '@mizchi/sqlike/compiler';

const described = describeCatalog({
  schema: [
    'CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT)',
    'CREATE TABLE posts(id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL, score REAL)',
  ],
  queries: [
    { name: 'user', sql: 'SELECT id, name, email FROM users WHERE id = ?' },
    {
      name: 'ranking',
      sql: 'SELECT u.name, count(p.id) AS posts, avg(p.score) AS score FROM users u LEFT JOIN posts p ON p.user_id = u.id GROUP BY u.id, u.name',
    },
  ],
});
```

```ts
described.queries[0].rowType;    // '[bigint, string, string | null]'
described.queries[0].paramsType; // '[bigint | number]'
described.queries[1].rowType;    // '[string, bigint, number | null]'
```

## Two modes

SQLite stores any value in a column that is not STRICT, converting it only by the column's affinity. `types` chooses what to assume.

| Column | `declared` (default) | `sound` |
| --- | --- | --- |
| INTEGER / INT … (integer affinity) | integer | integer, real, text, blob |
| BOOLEAN | integer | integer, real, text, blob |
| DATE / DATETIME / TIME | integer, real, text | integer, real, text, blob |
| other NUMERIC | integer, real | integer, real, text, blob |
| REAL / FLOAT / DOUBLE | real | real, text, blob |
| TEXT / CHAR / CLOB | text | text, blob |
| BLOB | blob | any |
| no type | any | any |
| STRICT column | its type (ANY: any) | its type (ANY: any) |

`declared` trusts the declared types and assumes that integer arithmetic does not overflow, that the REAL values it reads are finite and that REAL arithmetic does not overflow to an infinity; an infinity written in the query (`1e999`) still counts wherever it appears, so `(1e999 + 0) * 0` and `total(CASE … THEN 1e999 ELSE -1e999 END)` may be NULL. `sound` assumes only what SQLite enforces: STRICT types, NOT NULL, the INTEGER PRIMARY KEY and affinity conversions; integer `+ - * /` may give REAL on overflow, and arithmetic that can meet an infinity (`inf - inf`, `inf * 0`, `inf / inf`, and `sum`, `total`, `avg` of REAL values) may give NaN, which SQLite returns as NULL.

```ts
describeCatalog(source, { types: 'sound' });
```

A column is NOT NULL when it is declared NOT NULL, is the INTEGER PRIMARY KEY, or is part of the PRIMARY KEY of a STRICT or WITHOUT ROWID table. Other PRIMARY KEY columns allow NULL, as in SQLite.

## What is typed

- **Expressions and functions**: operators, CASE, CAST, COLLATE, LIKE / GLOB, IN, EXISTS, the scalar, date, JSON and window functions SQLike implements, with each function's NULL rules (`x / 0` and `date('bad')` are NULL; `hex`, `quote`, `typeof`, `concat` never are). `x % y` is NULL when `y` reads as the integer 0, as `7 % 0.5` does. `iif(c1, v1, c2, v2, …, [else])` is the union of its values, nullable without an else. `TRUE` and `FALSE` take the type of a column of that name when there is one. `abs(text)` is REAL; `sum` is INTEGER over integers, REAL over reals.
- **Aggregates**: without GROUP BY they run over possibly empty input, so `sum`, `avg`, `min`, `max` and bare columns are nullable while `count` and `total` are not. With GROUP BY every group has a row.
- **Windows**: `row_number`, `rank`, `dense_rank`, `ntile` are INTEGER; `percent_rank`, `cume_dist` are REAL; `lag` and `lead` are nullable unless both the value and a default argument are not; `nth_value` is nullable; an aggregate over a frame that can be empty (ending before the current row, starting after it, or with EXCLUDE) is nullable.
- **Joins**: the right side of a LEFT JOIN, the left side of a RIGHT JOIN and both sides of a FULL JOIN are nullable. A USING / NATURAL column takes the left column, the right one for RIGHT JOIN, and the union for FULL JOIN, which is nullable when either side is.
- **Subqueries**: a scalar subquery is nullable unless it always returns one row (no FROM, or an aggregate without GROUP BY, and no LIMIT 0, OFFSET or HAVING).
- **CTEs, views, FROM subqueries, VALUES and compounds**: a compound unions the types of its arms. A recursive CTE is typed to a fixpoint.
- **`json_each` / `json_tree`, `sqlite_schema` and RETURNING.**
- **Parameters**: a parameter takes the types of what it is compared with (`=`, `<`, IS, LIKE, IN, BETWEEN, a CASE base) or written to (INSERT VALUES, the result columns of every arm of INSERT SELECT after `*` expands, UPDATE SET). UPDATE … FROM types SET and WHERE against the target joined to the FROM sources. LIMIT and OFFSET take integers. A value compared with IS, or written to a nullable column or the INTEGER PRIMARY KEY, may be NULL. A parameter with no such context accepts any value.

## The result

Each query is either `{ name, error }`, the error SQLike raises when preparing it against the schema, or:

| Field | Meaning |
| --- | --- |
| `kind` | `select`, `insert`, `update`, `delete`, `pragma` or `transaction` |
| `columns[]` | `name`, `types` (storage classes), `nullable`, `tsType`, and the origin `table`, `column`, `declared` |
| `parameters[]` | `index` (1-based), `name` (`:a`, `@a`, `$a`, or null for `?`), `types`, `nullable`, `tsType`, `bindType` |
| `rowType` / `paramsType` | TypeScript tuples of the columns and parameters |

`tsType` follows SQLike's result values: INTEGER is `bigint`, REAL `number`, TEXT `string`, BLOB `Uint8Array`. `bindType` accepts `bigint | number` for INTEGER and REAL parameters, because a JS number binds a REAL and a bigint an INTEGER, and the column or comparison converts it.

The origin is what `sqlite3_column_table_name`, `sqlite3_column_origin_name` and `sqlite3_column_decltype` report: a column read directly, through parentheses, a view, a CTE, a FROM subquery, the first column of a scalar subquery or the left arm of a compound. Expressions, `+x`, COLLATE and CAST have none. `declared` is upper-cased, because SQLike keeps declared types upper-cased; SQLite keeps names other than INT, INTEGER, REAL, TEXT, BLOB and ANY as written.

A schema SQLike cannot load throws `SQL describe: …`.

## Limits

- PRAGMA results are not typed (any value, nullable).
- CHECK constraints such as `CHECK(typeof(x) = 'integer')` do not narrow `sound` types.
- `declared` can be wrong for data that does not conform: a non-STRICT INTEGER column can hold `'abc'`, and a REAL column `1e999`. Use STRICT tables or `sound` when that matters.
- Types are inferred per statement; they do not track values across statements.

The rules are checked against SQLite's column metadata, and against every value native SQLite and SQLike's six execution paths return for empty tables, conforming data (`declared`) and data with every storage class, extreme integers and infinities in every column (`sound`).
