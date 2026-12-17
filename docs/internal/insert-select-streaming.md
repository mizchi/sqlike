# INSERT SELECTの逐次挿入

2026-12-17、未リリース。SQLite 3.53.4 / 3.54.1がINSERT SELECTの行を1行ずつ挿入する場合に合わせた。以前は常にSELECTを先に計算したため、SELECTの`last_insert_rowid()`は前の行の挿入を見ず、後の行のSELECTのエラーが前の行の制約違反より先に出た。実装は[insert_select.mbt](../../packages/sqlike/src/full/insert_select.mbt)の`insert_select_streams`と、`select_relation_in`が行を渡す`SelectStream`。catalogのIRと形式は変わらない。

```sql
-- t(a INTEGER PRIMARY KEY, b)に(7, 0)がある。bは7, 8, 9（先に計算すると7, 7, 7）
INSERT INTO t(b) SELECT last_insert_rowid() FROM u;
```

## SQLiteの規則

二つの版で同じ動作になることを、本家Node（3.53.4）とSQLite WASM（3.54.1）で確かめた。

- **一時表を使う条件**: 対象表にINSERT triggerがある、RETURNINGがある、SELECTが対象表を読む。この場合はSELECTを一時表へ計算し終えてから挿入する。それ以外は行を計算するたびに挿入する。
- **SELECTの計算順**: 一つのarmはWHEREを判定し、OFFSETで飛ばす行は結果列を計算せず（DISTINCTがあれば計算して比較した後で飛ばす）、計算した行を挿入してから次の行を読む。UNION ALLの鎖はarmごとに順に進み、LIMIT / OFFSETは鎖全体で数える。GROUP BYなしの集約は全行を読んでから1行を返す。FROMの結合とONも行ごとに進み、FROM subqueryは平坦化されるかco-routineなら行ごとに進む。
- **計画で決まる形**: ORDER BYはsorterを使えば全行を先に計算し、索引の順で読めれば行ごとに進む。UNION / INTERSECT / EXCEPTとcompoundのORDER BYは、ORDER BYがなくてもarmを索引の順に読むmergeで行ごとに進むことがある。GROUP BYの結果列とwindowの値は、groupや行を返すたびに計算する。
- **見える値**: `last_insert_rowid()`は前の行の挿入を見る。`changes()`は文の前の値のまま。行に依存しないsubqueryは最初に使う時点で一度だけ計算する。後の行が失敗しても、前の行が設定した`last_insert_rowid()`は残る。
- **REPLACEとDO UPDATE**: 衝突行の削除・更新が起こすtriggerと外部キー動作は、SELECTがまだ読んでいない行を変えうる。SELECTのscanはその変更を見る。

## SQLikeの対応

一時表を使う条件に当たる文と、GROUP BYなしの集約だけのSELECTは、以前と同じく先に計算する。それ以外は次のように進める。

- 一つのarmで、GROUP BY・HAVING・集約・window・ORDER BYがないSELECTは、FROMの結合を作った後、行ごとにWHERE・OFFSET・結果列・DISTINCT・LIMITを本家の順で処理し、各行を挿入してから次の行へ進む。
- ORDER BYのないUNION ALLの鎖は、文のCTEを用意し、LIMIT / OFFSETを先に計算してから、armを順に進める。上の形のarmは行ごと、その他のarmは全行を計算してから1行ずつ渡す。
- 値の個数は、SELECTを動かす前に結果列の数で確かめる。文言は本家の`2 values for 1 columns`、`table t has 2 columns but 1 values were supplied`、`all VALUES must have the same number of terms`、`SELECTs to the left and right of UNION do not have the same number of result columns`に揃えた。SELECTが行を返さない場合も拒否する。INSERTのSELECTは、対象列・ON CONFLICTの対象などの検査の後に動かす。
- 上記以外の形（ORDER BY、GROUP BY、window、UNION ALL以外のcompound、compoundのORDER BY）は全行を先に計算する。

本家と計算時点が揃わない形は書込前に拒否する。

- `unsupported INSERT SELECT: last_insert_rowid() is read while rows are inserted`: 行ごとに進められない形（上の計画で決まる形を含む）で`last_insert_rowid()`を読む場合、またはFROM項（FROM subquery・CTE本体・view本体・ON）の中で読む場合。SQLikeはFROM項を先に作るため、その中では前の行の挿入を見られない。UNION ALLの鎖では、GROUP BYなしの集約のarmが読むのは受理する。LIMIT / OFFSETの式は行を読む前に一度だけ計算するため受理する。
- `unsupported INSERT SELECT: the SELECT reads a table that REPLACE may change while rows are inserted`（DO UPDATEも同様）: REPLACEの削除またはDO UPDATEが変えうる表をSELECTが読む場合。変わる表は、対象表のDELETE trigger（recursive_triggersが有効な場合）またはUPDATE trigger、外部キー動作、それらが起こすtriggerの本体のINSERT / UPDATE / DELETEが書く表を辿って求める。ON UPDATE動作と`UPDATE OF`のtriggerは、更新が親keyや列リストの列を設定しうる場合だけ数える。trigger本体の文はREPLACEで行を削除しうるものとして扱い、viewへ書く文があればすべての表とする。SELECTが先に計算される形（GROUP BYなしの集約）は拒否しない。

拒否は実行時、行を書く前に行い、表と`last_insert_rowid()`は変わらない。AOT / binary定義のcatalogでも同じく実行時に拒否する。判定はその時点のschemaとPRAGMA（`foreign_keys`、`recursive_triggers`）に従うため、catalog構築では拒否しない。

## 残る差

- FROMの結合、ON、FROM subqueryは行を挿入する前に作る。そこで起こるエラーは本家では前の行の挿入の後に出るため、失敗後の`last_insert_rowid()`が異なる（本家は前の行の値、SQLikeは文の前の値）。メッセージと表の内容は同じ。
- GROUP BYとwindowのSELECT、UNION ALLの鎖のその種のarmは全行を先に計算する。後のgroupのエラーが前のgroupの制約違反より先に出る。
- `INSERT OR FAIL`は未対応のまま（`unsupported conflict algorithm`）。
- `INSERT OR REPLACE … ON CONFLICT … DO UPDATE`は、ON CONFLICTの対象以外の制約の衝突をREPLACEで解決せず、制約違反で失敗する（本家は置き換える）。
- UNIQUEの失敗の文言は本家の`UNIQUE constraint failed: t.a`ではなく`UNIQUE constraint failed: t`。
- 失敗した文の後の`changes()`は、prepare時のエラーでも0になる（本家は前の値を保つ）。実行時のエラーでは本家も0。
- windowを使うSELECTの行の順序（ORDER BYなし）は入力の順で、本家のwindowのsort順と異なる。挿入するrowidの順もそれに従う。
- 先頭のWITH（`WITH … INSERT`）は構文エラーのまま。

## 検証

[差分テスト](../../tests/sqlike-insert-select-streaming.test.ts)は、受理する48例を本家Nodeと通常SQL / AOT / binary定義の各JS / Wasmで比較する。文の結果、`changes()`、`last_insert_rowid()`、関係する全表の内容が対象。行ごとのWHERE / DISTINCT / LIMIT / OFFSET / 結合、行に依存するsubqueryとしないsubquery、UNION ALLの鎖のLIMIT / OFFSETと集約のarm、先に計算する形（集約・RETURNING・対象表を読む・INSERT trigger）、REPLACE / DO UPDATE / DO NOTHINGと外部キー・`UPDATE OF` triggerを含む。失敗する12例は、エラー（UNIQUEは表名・列名を除く）と失敗後の状態を同じ6経路で比べる。拒否する18例は、本家が受理すること、6経路で拒否し表と`last_insert_rowid()`が変わらないことを確かめる。recursive_triggersの有無によるREPLACEの判定、値の個数の検査と文言、全78例での3.53.4と3.54.1の一致も確かめる。
