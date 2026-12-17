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
| scalar | 5,000 | 64 | 550.700 | 3.062 | 528.640 | 1.200 | 0.297 |
| scalar | 100,000 | 8 | 2292.198 | 20.067 | 2060.764 | 12.196 | 4.312 |
| 行値 | 5,000 | 64 | 696.290 | 28.435 | 585.293 | 10.263 | 0.359 |
| 行値 | 100,000 | 8 | 3126.072 | 473.992 | 2478.023 | 153.795 | 5.748 |
| compound | 5,000 | 64 | 1364.743 | 6.211 | 1150.437 | 1.663 | 0.281 |
| compound | 100,000 | 8 | 3985.736 | 16.473 | 3200.914 | 10.566 | 4.930 |
| UPDATE | 5,000 | 64 | 40.021 | 13.004 | 29.852 | 5.636 | 0.574 |
| UPDATE | 100,000 | 8 | 538.771 | 117.500 | 463.501 | 90.824 | 4.917 |

同じ環境で、同じscriptをmain（bd6bb6b）のengineに対して実行した結果。変更前はcompoundのRHSをcacheせず、UPDATEはRHSを対象行ごとに実行していた。この表の右2列は上表の変更後cache。

| 対象 | 行数 | RHS行数 | 変更前JS再実行 | 変更前JS cache | 変更前Wasm再実行 | 変更前Wasm cache | 変更後JS cache | 変更後Wasm cache |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| compound | 5,000 | 64 | 1435.212 | 1349.135 | 1221.856 | 1229.353 | 6.211 | 1.663 |
| compound | 100,000 | 8 | 4474.527 | 4280.904 | 3505.804 | 3486.531 | 16.473 | 10.566 |
| UPDATE | 5,000 | 64 | 572.002 | 607.775 | 554.089 | 535.494 | 13.004 | 5.636 |
| UPDATE | 100,000 | 8 | 2397.367 | 2334.965 | 2113.855 | 2176.962 | 117.500 | 90.824 |

上表のUPDATEの「再実行」列も、RHSを文に一度だけ評価して逐次比較する。[変更前の計測](../../measurements/in-select-before-general-rhs.json)。

[SQL・全サンプル・heap観測・source / 成果物hash](../../measurements/in-select-paired.json)。

同じ速度計測artifactのengine単体容量。単位KiB、JSはOXC minify、Brotli quality 11。host・catalog・loaderは除外する。

| 対象 / target | cacheなし | cacheあり | なしBrotli | ありBrotli |
| --- | ---: | ---: | ---: | ---: |
| scalar / js | 389.55 | 403.09 | 75.78 | 77.66 |
| scalar / wasm | 351.84 | 365.57 | 112.16 | 115.54 |
| row / js | 398.19 | 412.95 | 77.24 | 79.37 |
| row / wasm | 360.64 | 374.43 | 115.02 | 118.52 |
| compound / js | 398.91 | 412.45 | 77.46 | 79.60 |
| compound / wasm | 363.61 | 376.99 | 115.22 | 118.76 |
| update / js | 383.88 | 395.65 | 75.30 | 77.00 |
| update / wasm | 348.94 | 359.64 | 111.35 | 114.18 |

同じ環境・同じcatalogでmain（bd6bb6b）と比べた変更の容量。subqueryのない最小CRUDはJS +1.18 / Wasm +1.71 KiB（Brotli +0.36 / +0.55）。WITHOUT ROWID表を元の主キーで読み直す処理を含み、triggerとFKを持たないbuildからは除かれる。WHERE IN SELECTを持つUPDATEは、cacheなしでJS +6.72 / Wasm +6.58 KiB（Brotli +1.16 / +2.16）。一度だけの評価と非相関の判定を含む。SELECTのIN SELECTはcacheありでJS -0.41 KiBになった。

## 残る改善

NULL候補の残余走査、行値キーの生成、一般sourceの列slot化、cacheを含む実allocation / peak計測を残す。INSERT SELECTの逐次挿入（triggerもRETURNINGもなく対象表を読まない場合）は未対応。相関のある式を非相関として扱う高速化や、設定予算から全体heapの上限を推定する方法は採らない。
