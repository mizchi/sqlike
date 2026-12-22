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
| Native SQLite, JS/Wasm, Node, Chromium, types and differential/output gates | Passed: 99 MoonBit tests per target, 1,069 Node tests, 73 Chromium tests and both audit gates, with native Litestream |
| Engine sizes, README figures and graph proof | Passed: minimum/CRUD/entry/browser reports refreshed; README tables and figures regenerated and checked; 8 Z3 obligations passed for 130 nodes and 168 dependency edges; size budget unchanged |
| Exact npm tarballs and independent consumers | Passed: `pnpm test:npm`, 6 checks on both 0.3.0 tarballs |
| Mooncakes archives and independent JS/Wasm consumers | Passed with `moon package` instead of `moon publish --dry-run` (see below): 172 SQLike files and 18 Litestream files |
| 0.2.0 compatibility against the published package | Passed: images round-trip; documented downgrade and catalog behaviour confirmed |
| Fresh Linux CI on the final release commit | Pending PR |
| npm Trusted Publishing settings | Not checked: needs the owner's npm login |

The differential audit covered 601 cases and 3,606 results in each of Node and Chromium: 3,598 matches, four AOT compile rejections and four inapplicable cases, with zero failing checks. The SQLite output gate found observed successful outputs matching on JS, Wasm GC and Chromium JS, with 522 matched probes and 215 atomic rejections on Node (520 and 217 in Chromium); unverified inventory remains. These checks establish the documented subset, not universal SQLite compatibility.

`just release-pack` stopped at `moon publish --dry-run`, which requires a registry login. `moon package` built the same archives without one (`_build/publish/mizchi-sqlike-0.3.0.zip`, `mizchi-litestream-0.3.0.zip`), and `scripts/check-release-pack.ts` then verified their metadata, licenses and external JS/Wasm consumers. Run `just release-pack` once with the owner's login before publishing.

The [local evidence manifest](../../measurements/release-preparation-0.3.0.json) records archive digests and report hashes. Generated archives must be rebuilt and rechecked if their source or public README changes.

## Size and speed against 0.2.0

The engines grew with the SQLite-compatibility work, which lives in the shared core and stays in catalogs that use none of the new SQL. With the same scripts and feature profiles as 0.2.0, minified JS grew 25% for the SELECT-only AOT without tables, 28% for the execute-only CRUD AOT and 37% for the baseline and full engines; Brotli grew by similar amounts. `size-budget.json` has tracked each change since December 19 (full JS +86.7 KB since then, of which +35.4 KB came from evaluation order in #25 and +27.7 KB from random() and PRAGMA in #26); the earlier +205 KB came from #12–#17, before the budget existed.

0.2.0 and 0.3.0 were benchmarked back to back on the same container with the unchanged `bench-sqlite.ts`, alternating twice. Native SQLite stayed within 0.96–1.05 of itself except for the indexed update (1.09–1.13). Ordinary SQL calls on a few rows are 1.17–1.54 times slower on JS and 1.05–1.21 times on Wasm GC; fetching all 5,000 rows is 5–7% faster. The likely cause is per-call parsing and preparation, which has not been profiled. Both results are in the release notes; whether to accept them before publishing is tracked in TODO.

The README performance figures now come from this container. The 0.2.0 figures came from an Apple M5, so their absolute values are not comparable.

## 0.2.0 compatibility

Checked with `@mizchi/sqlike@0.2.0` from npm and the 0.3.0 npm build:

- A 0.2.0 JSON image with a table and an index opens in 0.3.0 with `user_version` 0, and 0.3.0 writes it back byte for byte.
- A 0.3.0 image with `user_version` 7 opens in 0.2.0 with its rows. After a 0.2.0 write and save, 0.3.0 reads `user_version` 0.
- 0.2.0 rejects `PRAGMA user_version` with `unsupported PRAGMA: user_version`.
- A binary catalog compiled by 0.3.0 from SQL that 0.2.0 supports runs on 0.2.0. Catalogs using `random()` or an EXCLUDE frame fail on 0.2.0 with `unsupported SQL function or arity: random` and `unsupported SQL window frame: rows exclude current row`.

## Before publication

Decide on the size and speed results above. Review and merge the release-preparation PR after its four Linux CI jobs pass on the final commit. Run `just release-pack` with the owner's Mooncakes login and check the npm Trusted Publishing settings.

Tag creation and push, npm OIDC publication, Mooncakes publication, anonymous registry consumers, provenance and GitHub Release assets are publication steps. Record their actual results separately after they run. Do not reuse 0.2.0 publication evidence as proof that 0.3.0 has shipped.
