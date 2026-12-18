# Changelog

## [Unreleased]

### Added

- `describeCatalog(source, { types })` in `@mizchi/sqlike/compiler` infers each catalog query's parameter and result column storage classes, nullability and origin (table, column, declared type) from the DDL, with SQLike's own name resolution, and gives TypeScript tuples for rows and parameters. `declared` (default) trusts declared column types; `sound` assumes only what SQLite enforces (STRICT types, NOT NULL, the INTEGER PRIMARY KEY and affinity conversions). Origins match SQLite's column metadata, and every value native SQLite and SQLike return is checked to fall within the described types.
- GROUP BY column numbers and AS names, AS names in WHERE, ON and HAVING, and GROUP BY keys under COLLATE resolve as in SQLite 3.53.4 and 3.54.1 (`resolveSelectStep`): a number becomes a copy of the result column it names, counted over expanded `*` columns and keeping the term's outermost COLLATE; an unqualified name that no FROM column has reads the result column of that AS name, and so do TRUE and FALSE. Errors come in SQLite's order and with its messages; ON is now checked after WHERE, as SQLite resolves it, instead of before the result columns. Aggregate output accepts subqueries that read only GROUP BY columns, evaluated on each group's first row, and ORDER BY reads AS names in its expressions and subqueries. Catalog formats are unchanged; an older runtime rejects a catalog that uses these forms when it loads it.
- `unistr`, `unistr_quote`, `unhex`, `likely`, `unlikely` and `likelihood` as three function groups (`unistr`, `unhex`, `likelihood`). They follow SQLite 3.53.4 and 3.54.1, which share this code: escapes, embedded NULs, separators and NULLs give the same values, and `likelihood` accepts only a floating-point literal between 0.0 and 1.0 as its second argument, with SQLite's error otherwise. The hints keep their argument's value and JSON subtype and, as in SQLite, drop column collation and affinity. `unistr` escapes for surrogates or values above U+10FFFF are rejected, because SQLite turns them into non-UTF-8 text. `%#q`/`%#Q` and `unistr_quote` share one escaping routine. A fixed-catalog runtime that uses none of these grows by 698 bytes of JS and 524 bytes of Wasm (at most 95 bytes with Brotli).
- Floating-point `format`/`printf` conversions `%f %e %E %g %G`, ported from SQLite's integer-only decimal conversion: the same digits, rounding, 16-digit limit (20 with `!`), `%!.17g` shortening, flags and infinity rendering as SQLite 3.53.4 and 3.54.1, which share this code path. Also `%r` ordinals and `%#q`/`%#Q` unistr-style escapes. `%j`/`%J` stay rejected because only 3.54.1 has them.
- Named windows (`WINDOW w AS (…)`, `OVER w`, `OVER (w …)`) and frame `EXCLUDE CURRENT ROW / GROUP / TIES / NO OTHERS` in `windowFunctions`. Named windows are resolved while parsing, with SQLite's override rules and messages; EXCLUDE is recorded in the frame kind, so catalog formats are unchanged and older readers reject such catalogs at load. Quoted window names, references to a duplicated name and a base window that is not an earlier entry are rejected explicitly.
- A WITH clause in front of UPDATE. As in SQLite, each CTE is resolved where a FROM names it, may read the target row, and is evaluated again with that SELECT; forward references, recursive CTEs without `RECURSIVE` and unused CTEs behave as in SQLite. Catalogs record the `cte` query part and stay parser-free. A CTE that SQLite computes once for the statement is computed once here as well (see Fixed); a nested WITH that redefines a statement CTE name is rejected before any write.
- Row-value SET assignments in UPDATE, UPDATE FROM and UPSERT: `SET (a,b)=(x,y)` needs no optional feature, and `SET (a,b)=(SELECT …)` takes the subquery's first row, or NULLs, with `rowValues`. Width mismatches fail with SQLite's message before any write.
- Drizzle relational queries (`db.query.*` `findMany`/`findFirst` with `with`, `columns`, `extras`, `where`, `orderBy`, `limit`/`offset`) in the synchronous adapter. Related rows are decoded with each column's type, so `sqliteInt64()` keeps every digit and unsafe `number` integers are rejected there too. They need the full engine; the baseline entry rejects their JSON functions. A relation nested inside another relation stays explicitly rejected by the SQLike engine because SQLite 3.53.4 and 3.54.1 disagree on its JSON subtype.

### Changed

- The SQL engine reads an integer GROUP BY term as a result column number, as SQLite does (see Added), instead of grouping by that constant. Queries that only worked as a constant key now fail with SQLite's message: `GROUP BY 0` and `GROUP BY -1` are out of range, and `SELECT count(*) FROM t GROUP BY 1` names an aggregate. Catalogs are not affected: the catalog compilers prepare every query with SQLite, which already rejected these forms.
- UNIQUE and PRIMARY KEY conflict checks on an index of plain columns, partial ones included, look the key up in a sorted copy of the index, which query planning shares, instead of scanning the table. A copy is built after about log2(rows) checks of the index have scanned the table, so a single write to a large table is not slowed by sorting it, and every later write keeps the copy current. This covers INSERT, UPDATE, UPSERT, REPLACE, CREATE UNIQUE INDEX, SQLite image import and logical image validation; importing a 5,000-row image with a UNIQUE index now takes 0.47 s instead of 88 s on JS and 71 ms instead of 4.9 s on Wasm, and updating every key 0.25 s instead of 56 s and 23 ms instead of 3.5 s. When a connection holds 8 such copies (previously 4, all dropped at the limit), it drops other tables' oldest ones first; one table's indexes do not evict each other, so a table with more indexes in use keeps a copy of each. CREATE UNIQUE INDEX checks only the new index. Indexes with an expression are still checked by a scan.
- UPDATE FROM joins that cannot use the source rowid now find candidate source rows by hashing one `=` between a target column and a source column, with the comparison's affinity and collation, and test the full WHERE only on those rows. Joins on a non-key column, an aggregate subquery or a WITHOUT ROWID key therefore run past the previous 1M-pair limit, which now counts only the pairs tested. The hash is used only when the whole WHERE cannot raise an error, the database is UTF-8 and the source rows share one column layout; other joins test every pair as before. Rows without triggers or foreign key actions are written without being looked up again. GROUP BY finds groups by hash instead of a linear search over the groups seen so far.
- Reuse non-correlated IN SELECT results whose right side joins, groups, aggregates, uses a compound, CTE, view, FROM subquery or nested subquery. The right side is proved non-correlated by validating it with the enclosing row unreadable; correlated right sides still run per row. INSERT/UPDATE/DELETE build the lookup over the statement's once-evaluated result.

### Fixed

- `abs()` of TEXT or BLOB returns REAL, as in SQLite, which reads the argument with `sqlite3_value_double`; SQLike returned INTEGER for integer-looking text and blobs and failed with `integer overflow` on `abs('-9223372036854775808')`. Reading TEXT or BLOB as REAL now keeps a negative zero, so `CAST('-0' AS REAL)`, `'-0' * 1.0`, `abs('-0')`, `abs('-0' || char(0))` and `abs(-0.0)` return `-0.0` as in SQLite instead of `0.0`.
- A unary minus on a REAL value that is not a literal is `0 - x`, as SQLite computes it, so `-x` of a zero is `0.0`; it returned `-0.0`. A minus on a REAL literal, also under a unary plus (`-(+0.0)`), still folds into a negative literal.
- An aggregate in a subquery whose arguments read columns of an enclosing query but none of the subquery's own FROM is an aggregate of that enclosing query in SQLite (`SELECT (SELECT sum(t.w)) FROM t` returns one row); SQLike computed it per row and now rejects it with `unsupported SQL: outer aggregate in subquery`. A name in a WHERE, ON, GROUP BY or HAVING subquery that SQLite resolves to the enclosing SELECT's AS name read a FROM column further out and is now rejected with `unsupported SQL: result alias in subquery`.
- SELECTs with window functions now return their rows in SQLite 3.53/3.54's order and compute window values in that order. SQLite computes the windows that equal the first one (same PARTITION BY, ORDER BY and frame, with the fixed frames of the ranking functions) last, over a subquery that holds the other windows and is sorted by that window, so rows come out sorted by the first window, ties by the next windows, and then in input order. Previously a SELECT without ORDER BY kept the input order and every window was computed from the input order on its own, so `row_number()` ties, ROWS frames, `lag`/`lead` and LIMIT could pick different rows. An ORDER BY term that names a result column with windows (an AS name, a column number or an equal expression), or an AS name inside an ORDER BY expression, sorts by SQLite's copy of that column, computed in the subquery; without DISTINCT the named column shows the copy, as in SQLite. A legacy `RowNumber` node is ordered as the `row_number()` window it stands for. An explicit `EXCLUDE NO OTHERS` is now recorded apart from no EXCLUDE clause, because SQLite treats the two as different windows.
- ORDER BY terms resolve as in SQLite: inside an expression a FROM column wins over a result-column AS name with the same name, and a result-column name that is not an AS name (`ORDER BY "a+1"`) no longer names that column but fails with `no such column`; `ORDER BY +2` is column 2 instead of a constant; a column number out of range fails while preparing, also when no row comes, with SQLite's `1st ORDER BY term out of range - should be between 1 and 2` instead of `ORDER BY position out of range`; and an AS name that two result columns share sorts by the first instead of failing with `no such column`.
- UNIQUE and PRIMARY KEY conflicts are checked in SQLite 3.53/3.54's order and reported with its message. An ON CONFLICT target is checked first, then the rowid (an INTEGER PRIMARY KEY), then the other unique indexes newest first: a CREATE TABLE's constraints in the order they are written, a repeated key at its first place, every CREATE UNIQUE INDEX after them, and a WITHOUT ROWID table's INTEGER PRIMARY KEY before its UNIQUE constraints. Failures name the key columns (`UNIQUE constraint failed: t.a`, `t.a, t.b`), the index for a key with an expression (`index 'name'`) or `t.rowid`, instead of only the table, and CREATE UNIQUE INDEX names the new index. Previously an ON CONFLICT DO UPDATE without a target could update a different row than SQLite, REPLACE deleted the conflicting rows in a different order (visible to foreign key actions and DELETE triggers), and an ON CONFLICT target that conflicted together with another key failed instead of doing its DO NOTHING or DO UPDATE.
- Importing a SQLite image no longer fails with `corrupt SQLite: unlisted free space` when a page has adjacent fragments longer than 3 bytes in total. SQLite leaves these when it reuses freed cell space, for example after many REPLACEs or while a large index grows, and checks only that a page's fragments add up to the count in its header, which SQLike still checks.
- INSERT SELECT now inserts each row before computing the next one where SQLite 3.53/3.54 does (no INSERT triggers, no RETURNING, and a SELECT that does not read the target): a one-arm SELECT without grouping, aggregates, windows or ORDER BY runs row by row, and a UNION ALL chain without ORDER BY arm by arm under one LIMIT/OFFSET. The SELECT's `last_insert_rowid()` sees the rows before it, `changes()` keeps its value from before the statement, a constraint failure on an earlier row is reported before a later row's error, and the earlier rows' `last_insert_rowid()` survives the failure. Where SQLite's plan decides when rows are computed (ORDER BY, GROUP BY, windows, UNION/INTERSECT/EXCEPT, a compound ORDER BY) or the read is inside a FROM item, a SELECT that reads `last_insert_rowid()` is rejected before any write; previously some of these, such as a UNION whose WHERE reads it, silently inserted different rows. REPLACE and DO UPDATE are rejected before any write when their triggers or foreign key actions may change a table the SELECT reads. The value count is checked before the SELECT runs, also when it yields no row, with SQLite's messages (`2 values for 1 columns`, `table t has 2 columns but 1 values were supplied`, `all VALUES must have the same number of terms`, `SELECTs to the left and right of UNION do not have the same number of result columns`).
- INSERT/UPDATE/DELETE now compute a CTE, FROM subquery or view inside their subqueries once for the statement where SQLite 3.53/3.54 does, so it no longer sees writes made by earlier rows: one SQLite keeps whole (aggregate, DISTINCT, LIMIT, a compound other than UNION ALL, recursion) and that does not read the row, when it is expanded twice, reached from RETURNING, or follows an outer join, a CROSS JOIN or another such item. It is computed as the SELECT that names it twice starts, or, for a leading WITH, when every SELECT that names it fills it as it starts. Where SQLite would compute it at a later point that SQLike does not follow, such as a lone reference behind a WHERE term that reads none of its FROM, a statement whose item reads a table it changes is rejected before any write and when a catalog is built. Previously these were computed again for every row, and a leading WITH named twice from SET or RETURNING was always rejected. CROSS JOIN is recorded without changing catalog formats.
- CTE resolution follows SQLite: a CTE may read one declared later in the same WITH; a compound that reads itself in the FROM of its trailing UNION / UNION ALL arms is recursive without the RECURSIVE keyword, and the arms before them form the seed; CTEs the statement never reaches are not evaluated, so their errors no longer fail the statement. Non-recursive self references, cycles and other recursive shapes fail with SQLite's message (`circular reference`, `multiple references to recursive table`, `multiple recursive references`), and a duplicate WITH name fails with `duplicate WITH table name`. Previously the later duplicate won, some shapes returned wrong rows, and a seed of several arms hit the resource limit.
- LIMIT and OFFSET no longer see columns of their SELECT or an enclosing one, matching SQLite's `no such column`; UPDATE and DELETE with such a subquery used to write. Their subqueries can now read the SELECT's own CTEs.
- `format`/`printf` with both `+` and space flags now uses the flag written last, as SQLite does, instead of always preferring `+`.
- An aliased UPDATE without FROM (`UPDATE t AS d SET …`) now evaluates SET row by row as SQLite does, instead of computing every row's values before the first write, and is allowed in trigger bodies.
- `(VALUES …)` is accepted as a scalar subquery and as the right side of IN.
- INSERT/UPDATE/DELETE subqueries now see the same writes as SQLite 3.53/3.54. UPDATE and DELETE test WHERE for every row before the first write and do not test it again. A subquery that does not depend on the row runs once per statement, at first use; RETURNING runs it per row only when its SELECT names the target table in its own FROM. DELETE RETURNING is computed before AFTER triggers. Multi-row INSERT VALUES are evaluated first when INSERT triggers or RETURNING exist or a value reads the target table. Rows a trigger or foreign key action changed or deleted are read again before their own update or delete, so a self-referencing cascade no longer fails or returns removed rows. WITHOUT ROWID rows are read again by their original primary key, so a row whose key a cascade or trigger moved, or that a trigger replaced, is no longer updated or deleted. Inside a correlated subquery, a subquery that reads a CTE computed from the row runs per row, and each view reference keeps its own once result.

## [0.2.0] - 2026-11-20

**Breaking:** The default npm and MoonBit SQLike entries now provide a baseline engine. Applications using JSON, CTEs, triggers or window functions through the default entry must import `@mizchi/sqlike/full` or `mizchi/sqlike/full`. Each MoonBit entry has independent connection/statement types. See the [migration guide](docs/releases/v0.2.0.md#upgrade-from-012).

### Added

- Separate baseline, full and portable AOT engines, plus an optional JS native AOT entry. Custom builds select public API capabilities and can emit one linked JS/Wasm engine or MoonBit source for downstream linking.
- A Vite plugin that scans SQL catalogs, generates query types and size reports, and rebuilds on SQL changes. Browser code imports its generated catalog from `@mizchi/sqlike/aot`; mixing dynamic SQL or another prebuilt engine is rejected.
- Independent optional capabilities for aggregate ORDER BY, row-value comparisons, UPDATE FROM, virtual generated columns and the supported subset of `json_each`/`json_tree`. Add expression defaults, CREATE TABLE AS initialization, integer/string `format`/`printf` conversions and unambiguous single-MIN/MAX representatives.
- An optional incremental SQLite pager with replaceable memory/IndexedDB stores, atomic LTX outbox checkpoints, logical row-chunk snapshots, recovery, retry/ACK handling and checkpoint deferral at the pending-outbox limit.
- Opt-in connection-local SQL statement cache with bounded LRU/text retention, schema-generation invalidation and shared prepared SELECT/UPDATE plans. Preserve the uncached API and parser-free AOT/defined builds.
- SQLite-compatible `ceil`, `ceiling`, `floor` and `trunc`, with independent `mathRounding` catalog specialization. Preserve INTEGER/REAL storage classes and validate arity before execution.
- Experimental MoonBit JS package `mizchi/sqlike/experimental-typed` for prepared SELECT results as native positional values. Keep it outside the default runtime and npm exports; bindings retain the existing JSON format.
- Public `/aot/native` JS entry with typed bindings, reusable SELECT handles, native positional results, explicit finalization and transient binding/result cleanup. Catalog runtime builds accept opt-in `nativeResults: true`, retain SQL-parser removal and emit branded TypeScript handles.

### Changed

- Prune unused expression readers/evaluators, SELECT structures, FK/trigger readers and table access optimizer references in catalog builds. Share compact JSON struct readers while retaining existing catalog and persistence formats.
- Document current engine-only minified/Brotli sizes separately from historical browser-bundle and performance measurements. Publish the main README and npm/Mooncakes package READMEs in English; retain the Japanese root README.
- Write AOT, binary defined and positional SQL result cells directly to the existing JSON wire format, avoiding intermediate Json objects and Maps per cell. Retain the existing string/number formatter and object-row semantics.
- Split large secondary-index row arrays into bounded blocks to reduce key-movement costs. Preserve comparison rules, rollback behavior and storage formats.
- Skip identical row storage writes after evaluating UPDATE semantics, and avoid empty CHECK/trigger setup. Preserve changes, constraints, trigger effects and INTEGER/REAL distinctions.
- Avoid maximum-rowid scans for explicit INSERT keys and cache the live maximum for automatic allocation. Preserve AUTOINCREMENT sequence rules, negative rowids and rollback behavior.
- Use bounded leaves for large rowid-order caches to avoid shifting the entire cache on DELETE. Traverse ordered query ranges sequentially within leaves; preserve read order, trigger effects, rollback and replication formats.

### Fixed

- Recover Vite development builds after rapid corrective SQL saves by coalescing watcher events before compilation. Preserve failed CI check statuses through log pipelines and align CI/publishing with the tested MoonBit toolchain.
- Correct schema object-kind checks, reserved names, trigger namespaces and schema TEXT affinity. Reject unsupported physical `sqlite_schema` metadata instead of returning placeholders.
- Preserve schema/trigger replay ordering, statement atomicity and rejected-write state across the storage and synchronization adapters.

SQLite compatibility remains a tested subset; unsupported or ambiguous outputs may be rejected. See the [0.2.0 notes](docs/releases/v0.2.0.md).

## [0.1.2] - 2026-11-17

### Changed

- Execute fixed-schema UPDATEs and simple primary-key SELECTs through a separate prepared IR in JSON AOT and binary defined runtimes. Bind table/column slots, comparison rules, assignment targets, RETURNING projections and primary-key access once; read rows, parameters, indexes and connection state on each execution. Complex expressions retain the validated AST evaluator.

## [0.1.1] - 2026-11-17

### Added

- Catalog-driven AOT / defined runtime specialization: infer 27 core function families, seven JSON families, statement kinds, JOIN, CTE, recursive CTE, compound SELECT and JSON subtype dependencies. Reject catalogs requiring omitted implementations at load time.
- `analyzeCatalogRequirements()` in `@mizchi/sqlike/compiler`, plus optional `@mizchi/sqlike/drizzle/compiler` and `@mizchi/sqlike/drizzle/prepared` entries for precompiled Drizzle queries and named placeholders.
- SQLite subset support for `IS DISTINCT FROM`, bitwise operators, GLOB, char, sign, LIKE ESCAPE, scalar min/max, NULLS FIRST/LAST, named SQL binds, numeric literal separators and hexadecimal literals, and FROM subqueries with distinct result labels.
- Optional schema index metadata, aggregate FILTER, JSON arrows, and JSON array/object aggregates.
- English and Japanese README comparisons with reproducible minified / Brotli browser and catalog-runtime sizes, plus SQLite benchmark figures.

### Fixed

- Preserve JSON string escapes and JSON subtype through COLLATE, unary plus, TEXT casts, CASE and supported conditional functions. Explicitly reject unsupported subtype propagation through scalar subqueries or min/max in JSON VALUE arguments.
- Preserve SQLite error precedence when a malformed JSON patch target is followed by a NULL patch.
- Match SQLite's U+FFFE / U+FFFF handling in GLOB, LIKE and unicode, and enforce the function argument limit without applying it to SQL IN lists.

### Changed

- SQLike and Litestream npm and MoonBit packages use the same 0.1.1 version. npm publication uses the existing GitHub Actions OIDC workflow.
- Flat JSON construction-only catalog runtimes omit the SQL JSON parser, paths, editing, patching and aggregation. Runtime build tools remain repository tools; compiler analysis and the runtime injection APIs are available from npm.

Recompile fixed catalogs with the 0.1.1 compiler. SQLite compatibility remains a tested subset; unsupported SQL and ambiguous JSON subtype paths are rejected. See the [release notes](docs/releases/v0.1.1.md).

## [0.1.0] - 2026-11-16

### Added

- Separate `@mizchi/sqlike` and `@mizchi/litestream` npm packages, types, JS/Wasm assets and independent tarball consumers. Separate entries for dynamic SQL, parser-free binary execution, the compiler, Drizzle and LTX.
- Independent `mizchi/sqlike` and `mizchi/litestream` MoonBit modules supporting JS and Wasm GC.
- SQLite-subset dynamic SQL and AOT execution, RETURNING, indexes, basic triggers, FK, STRICT and RIGHT/FULL JOIN.
- Binary definitions for fixed DDL and prepared statements, parser-free execution, feature-selected builds and Oxc minification.
- Atomic IndexedDB row journals, column patches, generation CAS, offline reopening and recovery after lost ACKs.
- SQLite/SQLike/Turso synchronization adapters, application-defined apply/conflict policies, and Node relay, Durable Objects and P2P relay examples.
- LTX v3 generation/direct application and restore verification with upstream Litestream.
- Optional Drizzle adapters and migration validation with a pinned Drizzle Kit version.
- Native SQLite differential checks, unchanged-state checks after failures, Chromium persistence/sync E2E tests, and size/performance measurements.

### Changed

- Improve reads, updates, cloning and persistence with copy-on-write row pages, shared primary-key indexes, incremental updates and reused AOT column metadata.

See the [release notes](docs/releases/v0.1.0.md) for coverage and limitations. Universal SQLite compatibility is not claimed. Full-text search is optional; experimental LSM is excluded from normal bundles.

[0.1.0]: https://github.com/mizchi/sqlike/releases/tag/v0.1.0
[0.1.2]: https://github.com/mizchi/sqlike/releases/tag/v0.1.2
[0.1.1]: https://github.com/mizchi/sqlike/releases/tag/v0.1.1
[0.2.0]: docs/releases/v0.2.0.md
[Unreleased]: https://github.com/mizchi/sqlike/compare/v0.2.0...HEAD
