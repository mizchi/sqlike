# `sqlite_sequence`の表

2026-12-24、未リリース。本家は最初のAUTOINCREMENTの表を作るとき、その直後に`sqlite_sequence`を作り、AUTOINCREMENTの表ごとにそれまでの最大のrowidを1行で記録する。普通の表としてSQLで読み書きでき、次のrowidは表の最大のrowidとその行の値の大きい方+1になる。0.3.0のSQLikeは表ごとの計数器を内部に持つだけで表がなく、AUTOINCREMENTを戻す文と表を読む道具が`no such table: sqlite_sequence`で失敗した（[#23](https://github.com/mizchi/sqlike/issues/23)の5）。

```sql
CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, v);
INSERT INTO t(v) VALUES('a'), ('b');
SELECT * FROM sqlite_sequence;
-- 本家・現在: ('t', 2)
-- 以前:       no such table: sqlite_sequence
DELETE FROM t;
UPDATE sqlite_sequence SET seq = 0 WHERE name = 't';
INSERT INTO t(v) VALUES('c');
SELECT id FROM t;
-- 本家・現在: 1（計数器を戻した）
```

## SQLiteの規則

本家Node（3.53.4）と公式SQLite WASM（3.54.1）で確かめた。

- **作る時と形**: 最初のAUTOINCREMENTの表のCREATE TABLEが、その表の直後に`CREATE TABLE sqlite_sequence(name,seq)`を作る。schema_versionはCREATEごとに1増える。列に型はなく、同じ名前の行が複数あってもよい。AUTOINCREMENTの表を全て消しても残り、transactionの取消では一緒に消える。
- **文の始め**（`sqlite3AutoincrementBegin`）: 文が挿入しうるAUTOINCREMENTの表ごとに、`name`がその表の名前とBINARYで等しいTEXTの最初の行（rowidの順）を読み、`seq`を`CAST(seq AS INTEGER)`と同じく整数にした値を計数器（`memId`）にする。`'12'`は12、`' 120abc'`は120、`130.7`は130、`x'313735'`は175、`'1e3'`は1、NULLと`'abc'`は0。行がなければ0。
- **rowidの割当て**: 新しいrowidは表の最大のrowidと計数器の大きい方+1。計数器が最大の値なら`database or disk is full`。明示したrowidは計数器を`max(計数器, rowid)`にする。
- **`sqlite_sequence`の行のrowid**: 文の終わりに足す行は普通の行と同じく最大のrowid+1で、最大のrowidが既にあれば使われていないrowidを乱数で探す。
- **文の終わり**（`sqlite3AutoincrementEnd`）: 成功した文は、登録の逆の順（後に登録した表から）に書く。始めに行がなかった表は、計数器が0でも`max(rowid)+1`に新しい行を足す。行があった表は、計数器が読んだ値より大きいときだけ、その行を`(name, 計数器)`のTEXTと整数で書き換える。
- **登録の順**: INSERTは自身の表、BEFOREのtrigger、upsertのUPDATEの処理か、外部キーかrecursive_triggersが有効でREPLACEしうる表ではREPLACEのDELETEの処理、AFTERのtrigger。UPDATE / DELETEはtriggerを新しいものから、次に外部キーの動作。同じ表は1回で、WHENが偽のtriggerも登録する。
- **DROP TABLE**: 外部キーが有効なら、表自身のtriggerを除いたDELETEを先に行い、外部キーの動作と子のtriggerが`sqlite_sequence`に書く。その後、名前が表の正規の名前と等しい行を消す。
- **RENAME**: 表の古い正規の名前の行を、AUTOINCREMENTかどうかによらず、書いた通りの新しい名前に変える。
- **拒否**: `table sqlite_sequence may not be dropped`（DROP TABLE / DROP TABLE IF EXISTS / DROP VIEW、大文字小文字によらない）、`table sqlite_sequence may not be indexed`（索引の名前の検査の前）、`cannot create trigger on system table`（triggerの名前の検査の後）、`table sqlite_sequence may not be altered`、`object name reserved for internal use`。

## SQLikeの対応

- **表**（`sequence_table.mbt`）: `Store.tables`の普通の表で、最初のAUTOINCREMENTの表の直後に置く。定義はparserを使わずに組み立て、parserが`sequence_table_sql`から作る表と同じであることをwhitebox testで確かめる。parserのないAOT / definedのruntimeも同じ表を復元できる。
- **計数器**: `Table.sequence`は文の中では本家の`memId`、文の外では行の値の整数を持つ。`sequence_present`は行があるかを持つ。保存形式はこの2つも運ぶ。
- **文の始めと終わり**: `execute_data_statement`の始めに`sequence_begin`が、本家と同じ順で表を登録して行を読み（`TriggerRuntime.sequence_slots`）、成功した終わりに`sequence_end`が逆の順で書く。insert_rowsも自身の表を登録する（登録済みなら何もしない）。書いた後の計数器は行の値と同じなので、SQLが`sqlite_sequence`の行を書いた文（行を書く関数が`sequence_written`を立てる）だけが、終わりに全ての計数器を行から読み直す。失敗した文はtransactionの取消で行も戻る。
- **DROP / RENAME**: DROP TABLEは外部キーの削除（`foreign_drop_table`）を`sequence_drop_begin`と`sequence_end`で囲み、その後に表の行を消す。ALTER TABLE RENAMEは読み直しの後に行の名前を変える。ALTERの書き換えは`sqlite_`で始まる表のSQLを変えない。
- **保存形式**: JSON画像、flushのfullとdelta、AOTのsnapshot、binaryの状態は表と行をそのまま運び、読むときに`sqlite_sequence`の定義が本家の作る表と同じかを確かめる（`sequence_validate`、違えば`invalid sqlite_sequence definition`）。表のない状態（0.3.0が保存したもの）を読むと、最初のAUTOINCREMENTの表の直後に表を足し、行のある計数器から表の順に行を作る。表を数えずに計数器を位置で並べた古いdeltaも受け付け、行を計数器から作り直す。表のある状態のdeltaとsnapshotは、適用の後に計数器が行より大きい表の行を計数器に合わせる（`sequence_applied`）。SQLiteのfileからimportした表を0.3.0は書かずに保存したので、その後に進んだ計数器がここで行に入る。
- **compileしたcatalog**: 最初のAUTOINCREMENTの表の直後の空の`sqlite_sequence`を除いて書く（`sequence_strip`）。既存のcatalogのartifact・defined schemaの内容・schemaId・programIdは0.3.0と同じで、読込で表を戻す。programIdは表を戻す前のschemaから計算する（`sequence_unrestored`）ので、0.3.0が保存したAOTの画像とflushもidの検査を通る。
- **SQLiteのfile**: importは`sqlite_sequence`を普通の表として行をそのまま読む（TEXTの`'40'`、NULLやBLOBの名前の行も）。0.3.0は行を計数器に畳み、不正な値を`corrupt SQLite: AUTOINCREMENT sequence`で拒否した。exportは表の行をそのまま書く。
- **能力**（`autoincrement`）: AUTOINCREMENTの表を持つcatalogだけが新しいquery part `autoincrement`を使う。それ以外のcatalogからbuildしたruntimeは`CAP_QUERY_AUTOINCREMENT`で表の処理を除去し、AUTOINCREMENTの表か`sqlite_sequence`を持つcatalogを`catalog capability disabled: query autoincrement`で拒否する。動的SQLのruntimeは常に含む。

## 測定

**サイズ**（[記録](size-budget.md)）: mainからfull JS +10.3 KB（0.88%）・Brotli +1.8 KB（0.85%）、Wasm +7.5 KB（0.72%）・Brotli +2.0 KB（0.63%）。baseline・defined・aotはJS +10.0〜12.2 KB（0.97〜1.23%）、Wasm +7.1〜10.5 KB（0.77〜1.32%）。AUTOINCREMENTの表のない`aot-crud`はJS +1.1 KB（0.22%）、Wasmは変わらない（+12 B）。

**速さ**: full JSで1行の文を3,000回ずつ実行した1文あたりの時間（µs、27回の最小）。

| 文 | main | 現在 |
| --- | ---: | ---: |
| AUTOINCREMENTのない表への`INSERT` | 22.7 | 22.6 |
| AUTOINCREMENTの表への`INSERT` | 20.6 | 22.8 |
| AUTOINCREMENTの表への`INSERT`（AFTER INSERTのtriggerが別のAUTOINCREMENTの表に挿入） | 31.0 | 34.4 |
| AUTOINCREMENTのない表の`UPDATE` | 25.1 | 24.8 |
| AUTOINCREMENTの表の`UPDATE` | 25.6 | 24.6 |

AUTOINCREMENTの表に挿入する文は、本家と同じく文ごとに`sqlite_sequence`の行を書く分（表ごとに約2 µs）遅くなる。AUTOINCREMENTの表を持たないdatabaseの文と、挿入しない文は変わらない。

## 検証

[テスト](../../tests/sqlike-sequence.test.ts)で本家と比べる。

- 3経路（本家、SQLike JS / Wasm）の18の台本・約300文: 作る時と形、行の値の読み方、衝突・upsert・REPLACE、0の行と明示したrowid、triggerと外部キーの動作の登録の順（WHENが偽のtrigger、upsertのUPDATEのtrigger、DROP TABLEの外部キーの動作とその子のtrigger、IGNOREとREPLACEで別に数えるtrigger、文の方針によらずABORTで動く外部キーの動作）、DROP / RENAME、transactionとsavepointの取消、拒否する文、viewやCREATE TABLE ASで読む文。失敗は文言まで比べる。
- 両版の一致: 全ての台本で本家Node（3.53.4）と公式SQLite WASM（3.54.1）が同じ結果になること。
- 6経路（SQLike JS / Wasm、AOT JS / Wasm、defined JS / Wasm）: 3つのAUTOINCREMENTの表とtriggerを持つcatalogの書込と`sqlite_sequence`の読取。
- compileしたcatalog: artifactとdefined schemaに空の表がなく、読込後に表を読めること。
- 0.3.0の状態: 表を除いた画像とflushのfull / deltaから表と行を作り、次のrowidが正しいこと（JS / Wasm）。mainの旧版で保存したAOTの画像とflushのfull / delta、definedのsnapshot（`tests/fixtures/sqlike/pre-sequence-states.json`）が、同じartifactとprogramIdで読め、表の行と次のrowidが正しいこと（AOT / defined、JS / Wasm）。
- 定義の検査: SQLの文と列が揃っていても型・NOT NULL・列の数が違う`sqlite_sequence`の画像を拒否すること。
- 最大のrowid: `sqlite_sequence`の行が最大のrowidを超える文を、普通の表と同じく`rowid allocation limit`で拒否し、状態が変わらないこと。
- SQLiteのfile: 値を書き換えた本家のfileのimportが本家と同じ行を読み、AOTのexport（page size 512）を本家が同じ行として読むこと。
- 能力: `autoincrement`の推論、AUTOINCREMENTのないcatalogのruntimeに表の処理がないことと、AUTOINCREMENTの表を持つcatalogの拒否、持つcatalogのruntimeの結果（AOT / defined、JS / Wasm）。

## 残る差

- **最大のrowidの後の行**: `sqlite_sequence`に足す行のrowidが最大の値を超えるとき、本家は乱数で空いたrowidを選ぶ。SQLikeは普通の表と同じく`rowid allocation limit`で文を失敗させ、文の前の状態を保つ。
- **0.3.0への戻し**: 0.3.0は、この版がAUTOINCREMENTの表を持つcatalogに保存したAOTの画像・flush・definedのsnapshotを`AOT image schema mismatch`・`flush schema mismatch`・`invalid defined snapshot metadata`で拒否する。動的SQLの状態は読むが、`sqlite_sequence`を書かない普通の表として扱い、自身の計数器から数える。この版がその状態を読み直すと、行を計数器に合わせる。
- **0.3.0の状態から作る行**: 0.3.0は表を保存しなかったので、作る行は表の順で、rowidは1から振り直す。本家の行の順（書いた順）、同じ名前の重複した行、SQLで書いた不正な値は戻らない。
- **schemaの名前**: `main.sqlite_sequence`のようにschemaで修飾した名前は、他の表と同じく拒否する。
- **他の未対応**: `PRAGMA table_list`、`pragma_table_info`などの表値関数、`PRAGMA integrity_check`、INSTEAD OFのtrigger、WITHで始まるINSERT、`total_changes()`は他の表と同じく未対応で、`sqlite_sequence`にも使えない。
