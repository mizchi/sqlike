# UNIQUEの衝突検査

2026-12-17、未リリース。INSERT / UPDATE / UPSERT / REPLACE、CREATE UNIQUE INDEX、SQLite画像のimportと論理画像の検証が、UNIQUE / PRIMARY KEYの衝突を表の全行の走査で調べていた（1万行のUNIQUE索引付き表のimportで約6分）。検査の順序もSQLike独自で、失敗の文言は表名だけだった。実装は[execute.mbt](../../packages/sqlike/src/full/execute.mbt)の`unique_indexes` / `first_unique_conflict`、[index_definition.mbt](../../packages/sqlike/src/full/index_definition.mbt)の`find_index_conflict` / `unique_failure`、[index_cache.mbt](../../packages/sqlike/src/full/index_cache.mbt)の`unique_index_rows`。表・画像・catalogの形式は変わらない。

```sql
CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, n);
INSERT INTO t VALUES(1,1,1,0),(2,2,2,0);
INSERT INTO t VALUES(3,1,2,0);  -- UNIQUE constraint failed: t.b（以前は t）
INSERT INTO t VALUES(3,1,2,0) ON CONFLICT DO UPDATE SET n=n+1;  -- id=2の行を更新（以前はid=1）
```

## SQLiteの規則

本家Node（3.53.4）とSQLite WASM（3.54.1）で同じ結果になることを確かめた。

- **検査の順序**: rowid（INTEGER PRIMARY KEY）を先に調べ、次に一意索引を新しいものから調べる。CREATE TABLEの制約（列のUNIQUE / PRIMARY KEY、表のUNIQUE / PRIMARY KEY）は書いた順に作られ、同じ列・collationの重複は最初の位置に残る。CREATE UNIQUE INDEXはそれらより新しい。WITHOUT ROWID表のINTEGER PRIMARY KEY（宣言型が`INTEGER`の1列で、DESCでないもの）の索引はCREATE TABLEの最後に作られ、最初に調べる。
- **ON CONFLICT**: 対象の索引をrowidより先に調べ、衝突すればその行にDO NOTHING / DO UPDATEを行う。衝突しなければrowid、残りの索引の順に調べ、衝突は制約違反になる。対象のないDO NOTHING / DO UPDATEは通常の順で最初に衝突した行に行う。DO UPDATEの更新はUPDATEとして検査する。
- **REPLACE**: 衝突する行を検査の順に削除する。削除による外部キー動作とDELETE trigger（recursive_triggersが有効な場合）もその順に起こる。
- **UPDATE**: 値が変わる索引（部分索引・式索引は常に）を同じ順に調べる。行自身は衝突しない。
- **文言**: `UNIQUE constraint failed: t.a`、複合keyは`t.a, t.b`（索引の列順）、式を含む索引は`index 'name'`（`'`は二重にする）、INTEGER PRIMARY KEYのない表のrowidは`t.rowid`。CREATE UNIQUE INDEXが重複で失敗する場合は新しい索引を名指す。NULLを含むkeyは衝突しない。部分索引は、述語を満たす行どうしだけが衝突する。

## SQLikeの対応

- **順序**: `unique_indexes`がINTEGER PRIMARY KEYを先頭に、表の制約とCREATE UNIQUE INDEXを新しい順に並べる。parserはPRIMARY KEYをUNIQUE制約の後に保存するため、整数でないPRIMARY KEYと別のUNIQUE制約を持つ表では位置がわからない。衝突が見つかった場合に限り、表のCREATE TABLE文を読み直し、PRIMARY KEYより前にあるUNIQUE制約の数（parserが記録する）から正しい順で調べ直す。衝突がなければ順序は結果に影響しない。
- **ON CONFLICT**: 対象は検査順で最初に一致する索引とする。その索引を先に調べ、次にrowid、残りの索引を調べる。以前は最初に見つかった衝突と対象の衝突が同じ行でなければ失敗していた。
- **索引の範囲検索**: 列だけの索引（部分索引を含む）は、問い合わせと共有する接続内の整列した索引のコピーで同じkeyの範囲を二分探索し、除外する行（UPDATEの行自身、検証中の行）を飛ばす。collation・DESCは索引の定義どおり、部分索引のコピーは述語を満たす行だけを持つ。式を含む索引は従来どおり全行を走査する。
- **構築の時期**: コピーの構築はO(N log N)のため、最初の検査は走査で答える。走査はkeyの配列を作らずに比べる。64行未満の表は走査を続け、それ以上の表では索引ごとに約log2(行数)回走査した後で構築する。構築後は行の追加・更新・削除がコピーを更新する（[増分更新](sqlike-incremental-index.md)）。述語の評価が失敗して構築できない場合は走査に戻る。
- **保持数**: コピーは最大8個（以前は4個で、上限に達すると全部を捨てた）。上限では古いschema cookieのもの、次に他の表の古いものから捨て、同じ表の索引どうしは追い出し合わない。走査した回数はschema変更とtransactionの取り消しで捨てる。文・transaction・savepointの取り消しはコピーを共有せず作り直す。
- **CREATE UNIQUE INDEX**: 新しい索引だけを調べ、その名前で失敗する。
- **SQLite画像のimport・論理画像の検証**: 同じ検査を使う。

## 計測

（計測中）

## 残る差

- `INSERT OR REPLACE` / `OR IGNORE … ON CONFLICT … DO UPDATE`は、対象以外の制約の衝突をREPLACE / IGNOREで解決せず、制約違反で失敗する（S07）。
- ON CONFLICTの対象は索引と同じ列順でなければならない（本家は順不同）。複数のON CONFLICT句と`UPDATE OR REPLACE` / `OR IGNORE`は構文エラー（trigger本体のUPDATEに外側の`INSERT OR …`が及ぶ形は本家と同じ）。いずれも書込前の明示的な失敗。
- 制約の`ON CONFLICT`句（`UNIQUE ON CONFLICT REPLACE`など。本家はREPLACEの索引を最後に調べる）は未対応のまま、CREATE TABLEで拒否する。

## 検証

[差分テスト](../../tests/sqlike-unique-conflict.test.ts)は、12の表構成の手順を本家Nodeと通常SQL / AOT / binary定義の各JS / Wasmで比べる。各文の結果またはエラーの文言と、最後の全表の内容が対象。rowid・PRIMARY KEYの位置（列・表の制約、重複、WITHOUT ROWIDの整数 / 非整数 / DESC / 複合key）、明示rowid、引用付きの名前と式索引、CREATE UNIQUE INDEXと表の制約、部分索引・NULL・NOCASE / RTRIM・数値の比較、ON CONFLICTの対象と順序、REPLACEの削除順（外部キーのcascadeとtrigger、trigger本体のUPDATEへ及ぶ外側のOR REPLACE / OR IGNOREを含む）を含む。数百行の表では整列したコピーを使う状態で、挿入・更新・削除・失敗した文・REPLACE / IGNORE、NOCASE / DESC / 複合 / 部分索引の出入り、9個のUNIQUE列、triggerで交互に書く2表を確かめる。JS / Wasmでは、CREATE UNIQUE INDEXの成否と文言、transaction・savepointの取り消し後の衝突、SQLite画像のimport後の検査も比べる。全手順で3.53.4と3.54.1が一致することも確かめる。
