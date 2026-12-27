# 開発者向けドキュメント

実装経緯、設計、互換性監査、計測、改善計画、リリース作業をまとめる。利用方法は[ユーザー向けガイド](../README.md)を参照。

現在の残タスク・優先順・完了条件は[TODO.md](../../TODO.md)を入口にする。各ページの過去のチェックリストや測定は、その段階の記録として残す。

| ドキュメント | 内容 |
| --- | --- |
| [aot-ltx-plan.md](aot-ltx-plan.md) | 事前コンパイル実行と LTX 生成 |
| [aot-ltx-upload.md](aot-ltx-upload.md) | R02: AOT LTXをNode relay / DOへ送る |
| [aot-outbox-backpressure.md](aot-outbox-backpressure.md) | 満杯時のcheckpoint保留・SQL保存継続・ACK回収後の同期 |
| [aot-performance.md](aot-performance.md) | AOT のサイズと速度 |
| [aot-minimum-size.md](aot-minimum-size.md) | 最小JS AOTのcodec・集約処理の削減と残存箇所 |
| [aot-expression-size.md](aot-expression-size.md) | 5分類の式からdecoder・prepare・evaluateをまとめて除去 |
| [aot-structure-size.md](aot-structure-size.md) | FK・triggerのreaderとFROM・ORDER BY・DISTINCT・LIMITの除去 |
| [aot-compact-size.md](aot-compact-size.md) | struct readerの共通化・FROMなしoptimizer除去と、次の費用の境界 |
| [aot-catalog-parts-size.md](aot-catalog-parts-size.md) | INSERT SELECT・AS名の解決・CHECK・ON CONFLICT・catalogの行・索引のSQLの読み戻しをquery partに分け、使わないcatalogのAOTから除去 |
| [aot-catalog-format.md](aot-catalog-format.md) | JSON / binary catalogとCell JSON / typed ABIの4通りのAOTの量、JSONのparserが外れる条件、binary readerの拒否の位置 |
| [backend-contract.md](backend-contract.md) | Litestream の DB 契約 |
| [column-delta.md](column-delta.md) | S01: 変更列だけの永続差分 |
| [development.md](development.md) | 開発・検証の記録 |
| [semantic-lint.md](semantic-lint.md) | jev-lintの対象・ルール・APIキー不要のCI検証とリファクタ |
| [do-consumer-sql.md](do-consumer-sql.md) | C02のDO対応: CTE、列RETURNING、metadata |
| [drizzle.md](drizzle.md) | Drizzle・RETURNING・migration |
| [indexeddb-compatibility.md](indexeddb-compatibility.md) | IndexedDB と SQLite 互換性の評価 |
| [incremental-pager.md](incremental-pager.md) | S02初期範囲: UPDATEのページ生成・既存checkpoint接続・原子LTX保存と同条件の計測 |
| [incremental-pager-idb.md](incremental-pager-idb.md) | 実IndexedDB: 通常更新とlogical compactionの時間・提出record・メモリ |
| [incremental-logical-checkpoint.md](incremental-logical-checkpoint.md) | 変更行chunkだけのcheckpoint・世代CAS・原子的GCと比較 |
| [logical-snapshot-chunks.md](logical-snapshot-chunks.md) | 論理snapshotのbinary行分割・旧JSON移行・原子保存と計測 |
| [ltx-page-checksums.md](ltx-page-checksums.md) | ページ単位のbinary CRC・旧JSON移行と同じbundleによる比較 |
| [indexeddb-persistence.md](indexeddb-persistence.md) | IndexedDB の差分保存とページ保存の比較 |
| [json-abi.md](json-abi.md) | JSON境界とmizchi/x/jsonの評価 |
| [lsm-experiment.md](lsm-experiment.md) | MoonBit LSM 実験 |
| [minification.md](minification.md) | JSの追加圧縮の比較 |
| [moon-sql.md](moon-sql.md) | MoonBit 製 SQL エンジン |
| [npm-release.md](npm-release.md) | npm配布 |
| [p0-results.md](p0-results.md) | P0の実施結果とP01着手前の計測基準 |
| [p01-aot-results.md](p01-aot-results.md) | P01: AOTの実行準備と結果変換の改善 |
| [predefined-binary.md](predefined-binary.md) | 固定DDLとprepared statementのバイナリ初期化 |
| [release-acceptance.md](release-acceptance.md) | 0.1.0の受入プロファイルとP0チェックリスト |
| [release-0.2.0-preparation.md](release-0.2.0-preparation.md) | 0.2.0候補の英語化・配布検証と公開前の残確認 |
| [release-0.2.0-verification.md](release-0.2.0-verification.md) | 0.2.0のCI・npm / Mooncakes・provenance・公開assetの検証 |
| [release-0.3.0-preparation.md](release-0.3.0-preparation.md) | 0.3.0候補の計測・検証と公開前の残確認 |
| [releasing.md](releasing.md) | リリース手順 |
| [roadmap-0.1.0.md](roadmap-0.1.0.md) | 0.1.0 の対応範囲と受入条件 |
| [row-store.md](row-store.md) | P02: 変更表内のコピーをページ単位にする |
| [runtime-size.md](runtime-size.md) | バンドルサイズの計測記録 |
| [size-budget.md](size-budget.md) | CIでJS / Wasmのサイズを記録と比べる予算と更新手順 |
| [readme-charts.md](readme-charts.md) | READMEの比較図・数値表の再生成と検証 |
| [schema-expressions.md](schema-expressions.md) | 式DEFAULT、CTAS初期行、binary kind 7と評価コスト |
| [schema-metadata.md](schema-metadata.md) | 名前衝突、schema affinity、物理metadataの拒否とadapter列挙契約 |
| [in-list-performance.md](in-list-performance.md) | 行値metadata・IN索引・slot集約のpaired速度と容量 |
| [in-select-performance.md](in-select-performance.md) | 非相関IN SELECT（一般RHS・DML）の再利用、保持予算と計測 |
| [dml-subquery-visibility.md](dml-subquery-visibility.md) | INSERT / UPDATE / DELETEのsubquery可視性と評価順 |
| [insert-select-streaming.md](insert-select-streaming.md) | INSERT SELECTの逐次挿入、`last_insert_rowid()`と失敗の順序、拒否条件 |
| [unique-conflict.md](unique-conflict.md) | UNIQUEの衝突検査の順序・文言・ON CONFLICT、索引のコピーによる範囲検索と構築の時期 |
| [window-order.md](window-order.md) | windowを使うSELECTの出力順・値の計算順、ORDER BYが結果列を指す項のコピーと残る差 |
| [group-order.md](group-order.md) | GROUP BYのgroupの順、本家が捨てるFROMのsubquery・view・CTEのORDER BYと平坦化、残る差 |
| [group-resolution.md](group-resolution.md) | GROUP BYの列番号・AS名、WHERE / ON / HAVINGのAS名、collation付きkey、集約の結果列のsubqueryと外側の集約 |
| [describe-types.md](describe-types.md) | DDLからのクエリ型推論（declared / sound）、本家で確かめた型・出所の規則、健全性の検査と見つかった値の差 |
| [foreign-key-check-order.md](foreign-key-check-order.md) | `PRAGMA foreign_key_check`の表・行・外部キーの順序、schemaのhash表と読み直しの規則、32-bitと画像で残る差 |
| [foreign-key-writes.md](foreign-key-writes.md) | 書き込みの外部キーの検査を文の準備で行う規則（親の表がない子、keyのない親、外部キーの動作とtriggerのcompileの順）、残る差 |
| [foreign-key-counters.md](foreign-key-counters.md) | 外部キーの違反を文が書く行ごとに数える規則（3つの数、子と親の比べ方、DROP TABLEの暗黙のDELETE）、速さ、残る差 |
| [primary-key-order.md](primary-key-order.md) | WITHOUT ROWIDの主キーの向き（表の制約のDESC、同じ列のUNIQUE、INTEGER PRIMARY KEYとの違い）と走査順、索引のmetadata、SQLite画像のimport、残る差 |
| [alter-table.md](alter-table.md) | ALTER TABLEの検査の順序と文言、view・trigger・索引の書き換え、失敗後の読み直し、triggerの本体の名前、残る差 |
| [index-order.md](index-order.md) | 1つの表を読むSELECTの索引の選択（WHEREの項・loopの候補・経路の選択・DISTINCT / GROUP BY / window）と行の順、`indexOrder`の能力、サイズと速さ、残る差 |
| [write-order.md](write-order.md) | UPDATE / DELETEの対象を書く順（rowid・主キーの索引の順）、RETURNING・trigger・外部キーのactionの順、順が見えない文の保存順の書き込みと最初の失敗、TEXTの比較、残る差 |
| [evaluation-order.md](evaluation-order.md) | 本家が計算しない式と読まない行：値と条件のAND / OR、WHEREの項の順、LIMIT / OFFSETの計算の順と走査・groupの打ち切り、scalar subqueryの暗黙のLIMIT、UNION ALLのLIMIT / OFFSETの共有、残る差 |
| [sqlite-sequence.md](sqlite-sequence.md) | `sqlite_sequence`の表（作る時と形、文が読み書きする計数器と順、DROP / RENAMEと拒否、保存形式と0.3.0の状態、compileしたcatalog、`autoincrement`の能力）、サイズと速さ、残る差 |
| [error-texts.md](error-texts.md) | アプリが解析するエラー文言（CHECKの名前、STRICT、名前の衝突と種類、表の定義、関数の誤りとどの誤りを返すか、ダブルクォートの注記）、SQLikeの対応、サイズと速さ、残る差 |
| [datetime-functions.md](datetime-functions.md) | 日時関数の規則（本家の`date.c`の値・時刻の値・修飾子・出力、3.53.4と3.54.1の違い）、SQLikeの移植と明示拒否、サイズ、残る差 |
| [decimal-text.md](decimal-text.md) | 10進の文字列をREALに読む規則（本家の`sqlite3AtoF`が読む有効数字と指数、変換が正しく丸めることの確認）、SQLikeの対応、サイズと速さ、残る差 |
| [random-and-pragma.md](random-and-pragma.md) | random / randomblobの乱数源と鍵入れ、文1回のsubqueryと平坦化による再計算の拒否、`PRAGMA user_version` / `journal_mode`と値の構文、容量 |
| [sqlike-app-features.md](sqlike-app-features.md) | 一般的なアプリ向けの追加機能 |
| [sqlike-development.md](sqlike-development.md) | SQLike の互換性と速度 |
| [sqlike-feature-profiles.md](sqlike-feature-profiles.md) | 機能を選択するランタイム |
| [sqlike-build-contract.md](sqlike-build-contract.md) | baseline / full / AOT、2種類の出力、依存グラフとZ3の検証範囲 |
| [sqlike-incremental-index.md](sqlike-incremental-index.md) | 二次索引の増分更新 |
| [sqlike-index-trigger.md](sqlike-index-trigger.md) | 複合 index・部分 / 式 index・基本 trigger |
| [sqlike-optimization-plan.md](sqlike-optimization-plan.md) | SQLike 改善計画 |
| [sqlike-secondary-index.md](sqlike-secondary-index.md) | 単一列の二次索引による範囲検索 |
| [sqlite-conformance.md](sqlite-conformance.md) | 本家 SQLite との SQL 差分テスト |
| [sqlite-differential-findings.md](sqlite-differential-findings.md) | SQLite差分の修正と性能改善 |
| [sqlite-feature-audit.md](sqlite-feature-audit.md) | SQLite 全機能の互換性監査 |
| [sqlite-output-compatibility.md](sqlite-output-compatibility.md) | 出力互換を優先する契約 |
| [sqlite-performance.md](sqlite-performance.md) | SQLite WASM と SQLike の速度差・最適化候補 |
| [status-and-improvement-plan.md](status-and-improvement-plan.md) | 現在の対応範囲・最適化と改善対象 |
| [staged-sqlite-compatibility.md](staged-sqlite-compatibility.md) | 不足するSQLite互換機能の導入順・任意機能の境界・サイズ差 |
| [wasm-performance.md](wasm-performance.md) | SQLike の JS / Wasm GC 実行速度 |
| [web-platform-size.md](web-platform-size.md) | Web 標準による削減候補 |
