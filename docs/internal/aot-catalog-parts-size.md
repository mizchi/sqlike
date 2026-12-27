# catalogが使わないSQLの処理をAOTから外す

2026-12-27（JST）。0.3.0以降の互換性修正（INSERT SELECTの逐次挿入、AS名の解決、索引の順、エラー文言など）で、最小構成のAOTにも、そのcatalogが実行しない処理が残っていた。catalogのtyped IRから必要性を判定できる6つの処理を、query partとして分けた。そのpartを使わないcatalogのruntimeから、処理をlink時に除去する。

| engine単体 | minified JS: 前 → 後 | 削減率 | Brotli: 前 → 後 | 削減率 |
| --- | ---: | ---: | ---: | ---: |
| 最小SELECT | 322,485 → 296,400 B | 8.09% | 65,443 → 60,092 B | 8.18% |
| Vite既定のSELECT | 337,165 → 296,400 B | 12.09% | 67,887 → 60,092 B | 11.48% |
| 最小CRUD | 433,778 → 400,047 B | 7.78% | 85,876 → 79,327 B | 7.63% |
| Vite既定のCRUD | 463,729 → 431,065 B | 7.04% | 90,719 → 84,413 B | 6.95% |

条件は[最小構成の調査](aot-minimum-size.md)と同じ。4 exportの実行専用portable AOT、OXC minify、Brotli quality 11。host・catalog・Vite metadata・アプリコードは含まない。変更前はmainの6b38e2fで測った（[変更前](../../measurements/aot-catalog-parts-before.json)、[変更後](../../measurements/aot-minimum-current.json)）。各minified engineとhostで、int64のbindとCRUDの状態遷移をnative SQLiteに照合した。

## 分けた処理

| query part | catalogが使う条件 | 使わないruntimeから外す処理 |
| --- | --- | --- |
| `insertSelect` | INSERTの行をSELECTから得る | INSERT SELECTの逐次挿入、SELECTの行を値に直す経路、列数の検査 |
| `resultNames` | GROUP BYが結果列を番号で指す、またはON / WHERE / HAVING / GROUP BYがsubqueryの外でAS名を読む | `resolve_result_names`の書き換え（AS名の式のコピー、番号の範囲の検査、遅らせるエラー） |
| `check` | 表がCHECK制約を持つ | CHECKの評価と、表のSQLから制約の名前を読む処理 |
| `upsert` | INSERTがON CONFLICTを持つ（DO NOTHINGを含む） | 衝突の対象の索引の照合（部分索引のWHEREの比較）、DO UPDATE / DO NOTHINGの経路、upsertのUPDATEの外部キー・triggerの準備 |
| `catalogRows` | catalogの表が行を持つ（CREATE TABLE AS） | 読込時の行の検査（生成列の計算、NOT NULL・CHECK・UNIQUEの検査） |
| `indexOrder`（既存） | rowid以外の索引を持つ | 新たに、WITHOUT ROWIDの主キーの比較と、表のSQLから主キーのDESC・UNIQUE制約の位置を読む処理 |

ORDER BYのAS名、subqueryの中のAS名、`INSERT OR REPLACE` / `OR IGNORE`は、これらのpartを使わない。番号のGROUP BYは、collationや単項の`+` / `-`を付けた形も含む。

判定は`runtime_query_requirements.mbt`の関数が行う。build時の推論（`RuntimeUsage`）と読込時の検査（`FeatureCheck`）は同じ関数を呼ぶ。生成されるreaderは`Insertion`と`Table`ごとに必要なpartを調べ、partを欠くruntimeは`catalog capability disabled: query <part>`で読込を拒否する。`catalogRows`だけはtyped IRの外にある行が条件なので、`program_runtime_requirements`が推論し、`prepare_compiled_program`が読込時に行の有無を調べる。restoreする画像やsnapshotの行は、従来どおり全て検査する。

`resultNames`はAS名をsubqueryへ持ち上げる前の形で判定する。持ち上げはsubqueryの中だけを書き換えるので、subqueryの外の節が番号やAS名を持つかは変わらない。`indexOrder`を使わないcatalogでは、主キーは全てrowidの別名であり、表のSQLを読む処理は実行されない。この処理に定数の分岐を加えて除去した。

baselineと動的SQLのengineでは全てのpartが有効で、処理は変わらない。catalogを持つruntimeでは、catalogが使うpartは従来どおり有効で、成功した値・型・列名・順序、エラー、失敗後の状態も変わらない。

## 内訳

最小CRUDの各段階の値（minified JS / Brotli）。

| 段階 | 最小CRUD | 最小SELECT |
| --- | ---: | ---: |
| 変更前 | 433,778 / 85,876 | 322,485 / 65,443 |
| `insertSelect` | 420,266 / 83,366 | 322,727 / 65,389 |
| `resultNames` | 413,500 / 82,075 | 315,799 / 63,852 |
| `indexOrder`の範囲を広げる | 407,046 / 81,087 | 312,371 / 63,414 |
| `check`・`upsert` | 400,905 / 79,523 | 310,247 / 62,810 |
| `catalogRows` | 400,047 / 79,327 | 296,400 / 60,092 |

`catalogRows`の効果はSELECTだけのcatalogで大きい。行の検査は書き込みと同じ制約の検査を参照するため、表のないcatalogでも式の評価器、UNIQUEの衝突の検索、主キーの索引が残っていた。Vite既定のSELECTは、これらを除くと最小SELECTと同じ出力になる。書き込みを持つcatalogでは、制約の検査は書き込みで必要なので減らない。

## まだ大きい部分

最小CRUDの未minifyの出力で、到達可能性から見た残りの大きい処理は次のとおり。いずれも、そのcatalogが使う処理ではない。

| 処理 | 未minifyで外れる量 |
| --- | ---: |
| compileしたprogramのJSON reader（`CompiledProgram`以下のFromJson） | 約166 KB |
| program IDを求めるための再シリアライズ（ToJson） | 約66 KB |
| JSONの数のparse（`strconv`のparse_double、Eisel-Lemireの表） | 約81 KB |

AOTのcatalogはJSONで渡り、program IDは読んだprogramを再びJSONにした文字列から求める。入力の文字列から求めると、正規の形でない入力でprogram IDが変わる。数のparseは、REALのbindを`sql_real`へ渡す前の値を決める。SQLike独自の変換に置き換えると、正しく丸められない値でbindの値が変わり得る。どれもAPIと既存の値を保ったまま外すことはできない。binary catalog（defined）と同じ読込をAOTにも使う形と、JSのtyped ABIを組み合わせた形を[比べた](aot-catalog-format.md)。

## 検証

`tests/sqlike-runtime-parts.test.ts`は次を確かめる。

- 各partが、それを使うcatalogからだけ推論されること。
- partを使わないcatalogのruntime.jsに、そのpartの処理が残らないこと。
- そのruntimeがJS / Wasm、portable AOT / binary definedの両方で、partを使うcatalogを読込時に拒否すること。
- 全てのpartを持つruntimeで、各catalogの結果がnative SQLiteと一致すること。拒否、制約の失敗の文言、部分索引をON CONFLICTの対象にする場合、WITHOUT ROWIDの主キーのDESCを含む。

既存の能力・差分のテストと、`just build-graph-check`（宣言した依存閉包のZ3検証）も通した。

```sh
just explore-aot-size
node --import tsx --test tests/sqlike-runtime-parts.test.ts
just build-graph-check
just size-check
```
