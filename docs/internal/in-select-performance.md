# IN SELECTの再利用と保持予算

2026-11-18、未リリース。2026-12-17に一般RHSとDMLのIN SELECTへ拡張した。`inSelect`は意味上のquery part、`inSelectLookup`は個別に無効化できるoptimizer。literal / bind INの`inListLookup`とは分ける。固定catalogから推論し、不要なAOT / binaryのJS / Wasmから実装を除去する。

## 範囲

- 外側の行を読まない非相関RHSを再利用する。JOIN・集約・GROUP BY / HAVING・compound・CTE・FROM subquery・view・内側のsubqueryを含めてよい。非相関であることは、外側の行を読めないものとしてRHSのprepare検証を通すことで判定する。ON・WHERE・GROUP BY・HAVING・ORDER BY・LIMIT・compoundの各項・CTE・内側のsubqueryまで名前を解決するため、構文の形で列挙するより広く、相関を取り違えない。scalar / 行値の双方で、最初に必要となった時点で一度だけ実体化して検索構造を作る。
- 空集合、NULL候補、int64 / REAL境界、列affinity、BINARY / NOCASE / RTRIMを従来と同じ比較規則で扱う。scalarのaffinity / collationはcompoundなら最後の項から取る。行値のNULL候補はhashだけで判定せず残余比較する。行値IN右辺のcompoundは従来どおり明示拒否。
- 外側のsourceにはJOIN・view・CTE等を使える。INリストのliteral / bind cacheも一般sourceへ広げ、FULL JOINの統合列が持つ比較規則を保つ。
- 列だけを左辺にするIN SELECT条件とCOUNT / SUM / AVG / TOTALでは、`aggregateScan`と併用して物理slotを読む。全入力のEnvironmentとgroup配列を作らない。
- INSERT / UPDATE / DELETEでは、SQLiteと同じく行に依存しないsubqueryを文ごとに一度、最初に使われた時点で評価する（[可視性と評価順](dml-subquery-visibility.md)）。WHERE・SET・UPSERT・RETURNINGのIN SELECTは、その保持結果の上に検索構造を作る。書込途中の表を読むRHSも、SQLiteが固定する時点の値で固定する。RETURNINGで対象表を直接読むRHSは行ごとに評価し、再利用しない。
- literal / bind INは従来どおり文単位で再利用する。UPDATE FROMのsource条件・SETと、対象行のRETURNINGも別scopeで準備する。

相関RHSは汎用経路で行ごとに評価する。SELECTではbudget不足のRHSも行ごとに評価する。DMLでは一度だけの評価が意味上必要なため、保持した結果を逐次比較する。

Program / StatementはAST・列位置・比較metadataだけを保持する。cache frameには実行ごとのbindと現在のStoreを使い、次回execute・restoreへ検索値を持ち越さない。空表・未選択CASEは検索構造を作らず、budget不足でも左辺を二度評価しない。

## 保持量の契約

同じSELECT / DML評価scopeのINリストとIN SELECTで、**4,096 entry / 推定256 KiB**を共有する。保持前に値型・TEXT / BLOBのpayload・行幅を見積もり、超える場合はそのframeを無効にして逐次比較する。cache自体を永続snapshotへ出さない。

これはJavaScript / Wasmの実heap量の厳密な上限ではない。概算にはキー・payloadの余裕を持たせるが、allocatorやMapの実装依存分までは計測していない。RHSを一度実体化する一時配列、一般SELECTの行environment、DB全体、nested SELECTの別scopeはこの予算の外にある。大きい右辺で保持を断った場合、繰り返し走査の時間は増える。

ベンチマークはGC後baselineとの差と各呼出後のheap観測を記録する。Wasm GCを含む完全な使用量、実行中peak、RSSの上限・削減保証としては使わない。browserの永続化・RPC・IDB費用は計時に含めない。

## 検証

[非相関・相関・一般source・一般RHS・大payload](../../tests/sqlike-in-select.test.ts)、[DMLとrollback](../../tests/sqlike-dml-in.test.ts)、[書込可視性](../../tests/sqlike-dml-visibility.test.ts)、[AOT / binary、JS / Wasm、再bind・restore・DML・除去](../../tests/sqlike-in-select-profile.test.ts)、[内部の予算境界](../../packages/sqlike/src/full/in_select_wbtest.mbt)を検査する。共有差分corpusはoptimizerを無効にしたfullも比較する。

計測は`just bench-in-select`。RHSが64行の5千行と8行の10万行を使い、遅い対照の実行時間を抑える。同じソース・catalog・4 exports・他のoptimizer設定で`inSelectLookup`だけを切り替える。準備・seed・bindのJSON化を除き、結果のJSON読込を含める。warmup後の3サンプルの中央値を記録する。compoundは`UNION`の右辺、UPDATEは同じ右辺をWHEREに持つUPDATEと直後の`changes()`読込を測る。

単位はms / 文、中央値。Intel Xeon 2.10GHz（cloud container）、Node v24.22.2、SQLite 3.53.4。11月18日のApple M5の記録とは環境が異なり、比較しない。

| 対象 | 行数 | RHS行数 | JS再実行 | JS cache | Wasm再実行 | Wasm cache | SQLite prepared |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| scalar | 5,000 | 64 | 555.512 | 3.470 | 501.276 | 1.273 | 0.279 |
| scalar | 100,000 | 8 | 2320.274 | 15.108 | 1957.105 | 10.449 | 5.240 |
| 行値 | 5,000 | 64 | 702.867 | 28.999 | 607.134 | 11.055 | 0.388 |
| 行値 | 100,000 | 8 | 3653.947 | 443.095 | 2653.963 | 144.396 | 4.677 |
| compound | 5,000 | 64 | 1381.433 | 5.540 | 1125.260 | 1.869 | 0.278 |
| compound | 100,000 | 8 | 3935.222 | 14.439 | 3265.251 | 9.217 | 4.645 |
| UPDATE | 5,000 | 64 | 39.475 | 12.214 | 28.040 | 5.560 | 0.512 |
| UPDATE | 100,000 | 8 | 526.694 | 123.884 | 421.382 | 82.039 | 5.095 |

同じ環境で、同じscriptをmain（bd6bb6b）のengineに対して実行した結果。変更前はcompoundのRHSをcacheせず、UPDATEはRHSを対象行ごとに実行していた。この表の右2列は上表の変更後cache。

| 対象 | 行数 | RHS行数 | 変更前JS再実行 | 変更前JS cache | 変更前Wasm再実行 | 変更前Wasm cache | 変更後JS cache | 変更後Wasm cache |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| compound | 5,000 | 64 | 1435.212 | 1349.135 | 1221.856 | 1229.353 | 5.540 | 1.869 |
| compound | 100,000 | 8 | 4474.527 | 4280.904 | 3505.804 | 3486.531 | 14.439 | 9.217 |
| UPDATE | 5,000 | 64 | 572.002 | 607.775 | 554.089 | 535.494 | 12.214 | 5.560 |
| UPDATE | 100,000 | 8 | 2397.367 | 2334.965 | 2113.855 | 2176.962 | 123.884 | 82.039 |

上表のUPDATEの「再実行」列も、RHSを文に一度だけ評価して逐次比較する。[変更前の計測](../../measurements/in-select-before-general-rhs.json)。

[SQL・全サンプル・heap観測・source / 成果物hash](../../measurements/in-select-paired.json)。

同じ速度計測artifactのengine単体容量。単位KiB、JSはOXC minify、Brotli quality 11。host・catalog・loaderは除外する。

| 対象 / target | cacheなし | cacheあり | なしBrotli | ありBrotli |
| --- | ---: | ---: | ---: | ---: |
| scalar / js | 390.86 | 404.44 | 75.92 | 77.92 |
| scalar / wasm | 354.30 | 367.95 | 112.69 | 116.45 |
| row / js | 399.50 | 414.30 | 77.49 | 79.72 |
| row / wasm | 361.63 | 376.81 | 115.01 | 119.24 |
| compound / js | 400.37 | 413.95 | 77.59 | 79.75 |
| compound / wasm | 365.61 | 379.06 | 116.01 | 119.44 |
| update / js | 385.19 | 397.00 | 75.51 | 77.19 |
| update / wasm | 351.25 | 362.15 | 112.07 | 114.93 |

[変更前の計測](../../measurements/in-select-before-general-rhs.json)（main bd6bb6b、同じfixture）と比べた変更の容量。UPDATE fixture（右辺のINSERT・UPDATE・`changes()`）はcacheなしでJS +11.77 / Wasm +12.94 KiB（Brotli +2.43 / +3.44）、cacheありでJS +10.38 / Wasm +12.34 KiB（Brotli +2.11 / +3.57）。compound fixtureはcacheなしでJS +11.63 / Wasm +11.76 KiB（Brotli +2.00 / +3.88）。一般RHSの再利用、文ごとに一度だけの評価と非相関の判定、INSERT VALUESの先行評価と対象表を読むかの判定、view参照ごとの照合、変更行の読み直しを含む。この計測にないcatalogは同じ環境でmainと並べてbuildした。subqueryのない最小CRUD（INSERT・主キーUPDATE / DELETE / SELECT）はJS +1.25 / Wasm +1.65 KiB（Brotli +0.34 / +0.48）。WITHOUT ROWID表を元の主キーで読み直す処理を含み、triggerとFKを持たないbuildからは除かれる。IN SELECTのCOUNTだけのSELECTはcacheなしでJS +1.38 / Wasm +1.54 KiB、cacheありでJS +0.05 / Wasm +0.13 KiB。

## 残る改善

NULL候補の残余走査、行値キーの生成、一般sourceの列slot化、cacheを含む実allocation / peak計測を残す。INSERT SELECTの逐次挿入（triggerもRETURNINGもなく対象表を読まない場合）は未対応。相関のある式を非相関として扱う高速化や、設定予算から全体heapの上限を推定する方法は採らない。
