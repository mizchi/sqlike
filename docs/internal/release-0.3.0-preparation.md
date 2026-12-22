# 0.3.0 release preparation

Prepared on December 22, 2026. This is a local release candidate, **not a publication record**. No tag has been created and nothing has been published to npm or Mooncakes. An anonymous npm check found 0.2.0 as `latest` for both `@mizchi/sqlike` and `@mizchi/litestream`.

## Scope and version

The proposed version is 0.3.0. Since 0.2.0 (PRs #12–#26), SQLike follows SQLite 3.53.4 and 3.54.1 in more statements. Some statements that used to run now fail as in SQLite, some error messages and row orders changed, and the Vite declarations are typed. The npm entries, MoonBit packages, catalog formats and image formats are unchanged. The [release notes](../releases/v0.3.0.md) list the changes an application can observe.

The private root workspace, both npm packages, both MoonBit modules and the AOT example (with both of its dependencies) use 0.3.0. `scripts/check-npm-release-version.ts v0.3.0` accepts the aligned candidate.

## Verification status

All checks ran in a Linux x64 cloud container (Intel Xeon @ 2.10GHz, 4 vCPUs, Node 24.22.2, MoonBit `0.10.21+06da1ed44`, Chromium 158.0.8127.88, native SQLite 3.53.4, Litestream 0.5.18).

| Check | Status |
| --- | --- |
| Frozen pnpm installation and MoonBit dependency update | Passed |
| npm/tag version consistency for `v0.3.0` | Passed |
| Fresh P0 measurements and report hashes | Passed: `just p0-measure`, then `just p0-check`; `check-p0.ts --record` reports current source and artifact hashes |
| Native SQLite, JS/Wasm, Node, Chromium, types and differential/output gates | Passed: 100 MoonBit tests per target, 1,071 Node tests, 73 Chromium tests and both audit gates, with native Litestream |
| Engine sizes, README figures and graph proof | Passed: minimum/CRUD/entry/browser reports refreshed; README tables and figures regenerated and checked; 8 Z3 obligations passed for 130 nodes and 168 dependency edges; the build matches `size-budget.json`, which this PR lowered for the CRUD AOT (−2.2% JS, −2.8% Wasm) and raised by at most 0.4% for the other engines |
| Exact npm tarballs and independent consumers | Passed: `pnpm test:npm`, 6 checks on both 0.3.0 tarballs |
| Mooncakes archives and independent JS/Wasm consumers | Passed with `moon package` instead of `moon publish --dry-run` (see below): 172 SQLike files and 18 Litestream files |
| 0.2.0 compatibility against the published package | Passed: images round-trip; documented downgrade and catalog behaviour confirmed |
| Fresh Linux CI on the final release commit | Pending PR |
| npm Trusted Publishing settings | Not checked: needs the owner's npm login |

The differential audit covered 601 cases and 3,606 results in each of Node and Chromium: 3,598 matches, four AOT compile rejections and four inapplicable cases, with zero failing checks. The SQLite output gate found observed successful outputs matching on JS, Wasm GC and Chromium JS, with 522 matched probes and 215 atomic rejections on Node (520 and 217 in Chromium); unverified inventory remains. These checks establish the documented subset, not universal SQLite compatibility.

`just release-pack` stopped at `moon publish --dry-run`, which requires a registry login. `moon package` built the same archives without one (`_build/publish/mizchi-sqlike-0.3.0.zip`, `mizchi-litestream-0.3.0.zip`), and `scripts/check-release-pack.ts` then verified their metadata, licenses and external JS/Wasm consumers. Run `just release-pack` once with the owner's login before publishing.

The [local evidence manifest](../../measurements/release-preparation-0.3.0.json) records archive digests and report hashes. Generated archives must be rebuilt and rechecked if their source or public README changes.

## Size and speed against 0.2.0

The first candidate (92d2a8d) was slower than 0.2.0 on calls that touch a few rows and larger in every build. Both were profiled before publishing, and the fixes keep every successful value, type, column name, order and failure of the SQLite subset.

**Speed.** A Node CPU profile of the benchmark's SQL-text calls spent 65% of its samples in identifier folding on the first candidate and 59% on 0.2.0: both lowered a name with an upper-case letter through a UTF-8 round trip. ASCII text now folds directly, and other text keeps the round trip, so the result is the same string; `optimization_wbtest.mbt` compares both paths, also on non-ASCII and NUL-marked names. The benchmark passes SQL text on each call, which SQLike parses each time, so its gains come mainly from this change. The first candidate also repeated the new result-name resolution (`resolve_result_names`), the output-order judgement (`select_judge`) and the random() check on each call of a prepared SELECT: a prepared handle, the optional statement cache or an AOT catalog. The prepared plan now keeps them for the statement it was built from, at depth 0 and without an outer row or CTE, and an UPDATE keeps its prepared WHERE and SET. `tests/sqlike-group-resolution.test.ts` runs each cached statement twice in a row, past the 64-entry cache and across a schema change, against native SQLite.

0.2.0 and the fixed candidate were then benchmarked back to back on the same container with the unchanged `bench-sqlite.ts`, alternating twice. Native SQLite stayed within 0.90–1.09 of itself. Calls on a few rows take 0.28–0.40 of 0.2.0's time on JS and 0.72–0.93 on Wasm GC; SUM + COUNT over 5,000 rows takes 0.88 and 0.98, and fetching all rows 0.97 and 1.00. Compiled catalogs stayed within 0.76–1.13 of 0.2.0; the largest slowdown is a constant SELECT on JS, about 1 µs per call. The first candidate measured 1.17–1.54 (JS) and 1.05–1.21 (Wasm GC) on the same rows.

**Size.** The growth comes from the SQLite-compatibility work in the shared core. Moonc removes code behind a false capability constant only when the constant comes first in `&&` or `||`, so code that resolves FROM, ORDER BY and aggregates now sits behind constants written first; load-time validation of a catalog-specialized engine rejects any construct whose capability is off, so the gated code only runs for constructs that are present. `tests/sqlike-catalog-profile.test.ts` checks that a catalog without FROM, ORDER BY or aggregates omits those functions and still returns the native rows on JS and Wasm. With the same scripts and feature profiles as 0.2.0, minified JS now grows 18% for the SELECT-only AOT without tables (25% in the first candidate), 24% for the execute-only CRUD AOT (28%), 21% for the CRUD AOT with a primary-key index and optimizers (23%) and 37% for the baseline and full engines (unchanged); Brotli grows by similar amounts. The rest is result naming, alias substitution, IN (SELECT) and conflict checks that every catalog runs. Removing the INSERT … SELECT analysis from CRUD catalogs (about 42 KB of unminified JS) needs a new capability in the catalog contract and is left for later.

`size-budget.json` has tracked each change since December 19 (full JS +89.1 KB since then, of which +35.4 KB came from evaluation order in #25, +27.7 KB from random() and PRAGMA in #26 and +2.4 KB from the per-call caches here, while the CRUD AOT lost 10.9 KB of JS and 12.5 KB of Wasm); the earlier +205 KB came from #12–#17, before the budget existed.

The README performance figures now come from this container. The 0.2.0 figures came from an Apple M5, so their absolute values are not comparable.

## 0.2.0 compatibility

Checked with `@mizchi/sqlike@0.2.0` from npm and the 0.3.0 npm build:

- A 0.2.0 JSON image with a table and an index opens in 0.3.0 with `user_version` 0, and 0.3.0 writes it back byte for byte.
- A 0.3.0 image with `user_version` 7 opens in 0.2.0 with its rows. After a 0.2.0 write and save, 0.3.0 reads `user_version` 0.
- 0.2.0 rejects `PRAGMA user_version` with `unsupported PRAGMA: user_version`.
- A binary catalog compiled by 0.3.0 from SQL that 0.2.0 supports runs on 0.2.0. Catalogs using `random()` or an EXCLUDE frame fail on 0.2.0 with `unsupported SQL function or arity: random` and `unsupported SQL window frame: rows exclude current row`.

## Before publication

The size growth above was accepted for 0.3.0 on December 22. Review and merge the release-preparation PR after its four Linux CI jobs pass on the final commit. Run `just release-pack` with the owner's Mooncakes login and check the npm Trusted Publishing settings.

Tag creation and push, npm OIDC publication, Mooncakes publication, anonymous registry consumers, provenance and GitHub Release assets are publication steps. Record their actual results separately after they run. Do not reuse 0.2.0 publication evidence as proof that 0.3.0 has shipped.
