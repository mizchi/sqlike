# UNIQUEの衝突検査

2026-12-17、未リリース。INSERT / UPDATE / UPSERT / REPLACE、CREATE UNIQUE INDEX、SQLite画像のimportと論理画像の検証が、UNIQUE / PRIMARY KEYの衝突を表の全行の走査で調べていた（1万行のUNIQUE索引付き表のimportがJSで約6分）。検査の順序もSQLike独自で、失敗の文言は表名だけだった。実装は[execute.mbt](../../packages/sqlike/src/full/execute.mbt)の`unique_indexes` / `first_unique_conflict`、[index_definition.mbt](../../packages/sqlike/src/full/index_definition.mbt)の`find_index_conflict` / `unique_failure`、[index_cache.mbt](../../packages/sqlike/src/full/index_cache.mbt)の`unique_index_rows`。表・画像・catalogの形式は変わらない。

```sql
CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, n);
INSERT INTO t VALUES(1,1,1,0),(2,2,2,0);
INSERT INTO t VALUES(3,1,2,0);  -- UNIQUE constraint failed: t.b（以前は t）
INSERT INTO t VALUES(3,1,2,0) ON CONFLICT DO UPDATE SET n=n+1;  -- id=2の行を更新（以前はid=1）
```

## SQLiteの規則

本家Node（3.53.4）とSQLite WASM（3.54.1）で同じ結果になることを確かめた。

- **検査の順序**: rowid（INTEGER PRIMARY KEY）を先に調べ、次に一意索引を新しいものから調べる。CREATE TABLEの制約（列のUNIQUE / PRIMARY KEY、表のUNIQUE / PRIMARY KEY）は書いた順に作られ、同じ列・collationの重複は最初の位置に残る。CREATE UNIQUE INDEXはそれらより新しい。WITHOUT ROWID表のINTEGER PRIMARY KEY（宣言型が`INTEGER`の1列で、DESCでないもの）の索引はCREATE TABLEの最後に作られ、最初に調べる。
- **ON CONFLICT**: 対象は列と、部分索引ならWHEREが索引と同じ式で一致するものに限る（本家の式比較と同じく、subqueryを含むWHEREは一致しない。`==`と`=`、`!=`と`<>`は同じ演算子）。対象の索引をrowidより先に調べ、衝突すればその行にDO NOTHING / DO UPDATEを行う。衝突しなければrowid、残りの索引の順に調べ、衝突は制約違反になる。対象のないDO NOTHING / DO UPDATEは通常の順で最初に衝突した行に行う。DO UPDATEの更新はUPDATEとして検査する。
- **REPLACE**: 衝突する行を検査の順に削除する。削除による外部キー動作とDELETE trigger（recursive_triggersが有効な場合）もその順に起こる。削除の後、triggerが新たに衝突する行を書いていれば、もう一度調べて制約違反で失敗する（REPLACEは繰り返さない）。
- **UPDATE**: 値が変わる索引（部分索引・式索引は常に）を同じ順に調べる。行自身は衝突しない。
- **文言**: `UNIQUE constraint failed: t.a`、複合keyは`t.a, t.b`（索引の列順）、式を含む索引は`index 'name'`（`'`は二重にする）、INTEGER PRIMARY KEYのない表のrowidは`t.rowid`。CREATE UNIQUE INDEXが重複で失敗する場合は新しい索引を名指す。NULLを含むkeyは衝突しない。部分索引は、述語を満たす行どうしだけが衝突する。

## SQLikeの対応

- **順序**: `unique_indexes`がINTEGER PRIMARY KEYを先頭に、表の制約とCREATE UNIQUE INDEXを新しい順に並べる。parserはPRIMARY KEYをUNIQUE制約の後に保存するため、整数でないPRIMARY KEYと別のUNIQUE制約を持つ表では位置がわからない。衝突が見つかった場合に限り、表のCREATE TABLE文を文字単位で走査し、列一覧の最上位でPRIMARY KEYより前にあるUNIQUEの数から正しい順で調べ直す（引用した名前・文字列・コメント・括弧の中は数えない。lexer・parserを使わないため、それらを含まないAOTのbuildは大きくならない）。衝突がなければ順序は結果に影響しない。
- **ON CONFLICT**: 対象は検査順で最初に一致する索引とする。その索引を先に調べ、次にrowid、残りの索引を調べる。以前は最初に見つかった衝突と対象の衝突が同じ行でなければ失敗していた。
- **索引の範囲検索**: 列だけの索引（部分索引を含む）は、問い合わせと共有する接続内の整列した索引のコピーで同じkeyの範囲を二分探索し、除外する行（UPDATEの行自身、検証中の行）を飛ばす。collation・DESCは索引の定義どおり、部分索引のコピーは述語を満たす行だけを持つ。式を含む索引は従来どおり全行を走査する。
- **構築の時期**: コピーの構築はO(N log N)のため、最初の検査は走査で答える。走査はkeyの配列を作らずに比べる。64行未満の表は走査を続け、それ以上の表では索引ごとに約log2(行数)回走査した後で構築する。構築後は行の追加・更新・削除がコピーを更新する（[増分更新](sqlike-incremental-index.md)）。述語の評価が失敗して構築できない場合は走査に戻る。
- **保持数**: コピーが8個に達すると（以前は4個で、全部を捨てた）、古いschema cookieのもの、次に他の表の古いものから8個未満になるまで捨てる。同じ表の索引どうしは追い出し合わないため、9個以上のUNIQUE索引を持つ表は全部のコピーを持つ（各コピーは行の参照の配列）。走査した回数はschema変更とtransactionの取り消しで捨てる。文・transaction・savepointの取り消しはコピーを共有せず作り直す。
- **CREATE UNIQUE INDEX**: 新しい索引だけを調べ、その名前で失敗する。
- **SQLite画像のimport・論理画像の検証**: 同じ検査を使う。計測で見つけた別の不具合として、SQLite画像の読込はセル・freeblockの間の隙間を1つずつ3 bytes以下に制限していたため、4万行以上のUNIQUE索引付き画像を壊れたものとして拒否していた。SQLiteは解放したセルの再利用で隣り合うfragmentを残し、`checkTreePage`もページ全体のfragmentの合計をヘッダと照合するだけなので、合計だけを照合するようにした（[moon-sql](moon-sql.md)、[テスト](../../tests/sqlite-file.test.ts)）。

## 計測

2026-12-17、Intel Xeon 2.30GHz / Node v24.22.2 / SQLite 3.53.4。各形は新しくimportした接続で1回だけ実行する。importが全行を検査する間に索引のsorted copyを作るため、計る検査はそのコピーを使う。importは単独で測り、各文のprepareを含む。結果は毎回本家の値と照合する。表は`t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, b INTEGER)`で、keyはすべて異なる。単位はms。

5,000行（前は[050da08](https://github.com/mizchi/sqlike/commit/050da08d32202f85160d2e31067e94bc09e6d0ce)）:

| 形 | JS 前→後 | Wasm 前→後 | SQLite |
| --- | ---: | ---: | ---: |
| import | 87,973→474 | 4,881→70.8 | 0.0 |
| INSERT 1文 | 13.9→1.0 | 1.2→0.2 | 0.1 |
| 1行INSERT×1000 | 15,371→107 | 957→19.6 | 3.1 |
| `UPDATE t SET a=a\|\|'x'` | 55,992→255 | 3,524→22.9 | 3.4 |
| `CREATE UNIQUE INDEX tb ON t(b)` | 51,654→16.6 | 5,897→6.8 | 0.6 |
| `INSERT INTO c SELECT * FROM t` | 29,418→218 | 1,462→25.8 | 0.8 |

50,000行（前はimportだけで行数の2乗の時間がかかるため測らない。SQLite画像の読込の修正前はimportできなかった）:

| 形 | JS | Wasm | SQLite |
| --- | ---: | ---: | ---: |
| import | 6,006 | 505 | 0.8 |
| INSERT 1文 | 1.1 | 0.2 | 0.1 |
| 1行INSERT×1000 | 127 | 18.1 | 3.5 |
| `UPDATE t SET a=a\|\|'x'` | 5,291 | 300 | 35.1 |
| `CREATE UNIQUE INDEX tb ON t(b)` | 176 | 66.9 | 6.4 |
| `INSERT INTO c SELECT * FROM t` | 4,320 | 347 | 9.8 |

importは全行を同じ検査で確かめ、その間に作ったコピーが接続に残る。このためINSERT 1文と1行INSERT×1000は表の大きさによらない。1,000〜50,000行の結果と、表の大きさごとの全形は[計測結果](../../measurements/unique-conflict-paired.json)にある。再計測は`just unique-conflict-bench --before-dir=<050da08のfull.js / full.wasm / sources.json> --output=measurements/unique-conflict-paired.json`（既定の`--rows=1000,5000,10000,50000`、`--before-limit=5000`）。

計測したengineは、PRIMARY KEYの位置をCREATE TABLE文の文字の走査で数える変更の前のもの（それまではparserで読み直していた）。計測の表はINTEGER PRIMARY KEYを持つため、その処理は走らない。

import・UPDATE・INSERT SELECTはまだ行数より速く伸びる（JSで10,000→50,000行が9〜12倍）。索引のコピーの更新とimportの他の処理のどちらによるかは切り分けていない。

## 残る差

- `INSERT OR REPLACE` / `OR IGNORE … ON CONFLICT … DO UPDATE`は、対象以外の制約の衝突をREPLACE / IGNOREで解決せず、制約違反で失敗する（S07）。
- ON CONFLICTの対象は索引と同じ列順でなければならない（本家は順不同）。複数のON CONFLICT句と`UPDATE OR REPLACE` / `OR IGNORE`は構文エラー（trigger本体のUPDATEに外側の`INSERT OR …`が及ぶ形は本家と同じ）。いずれも書込前の明示的な失敗。
- 制約の`ON CONFLICT`句（`UNIQUE ON CONFLICT REPLACE`など。本家はREPLACEの索引を最後に調べる）は未対応のまま、CREATE TABLEで拒否する。

## 検証

[差分テスト](../../tests/sqlike-unique-conflict.test.ts)は、12の表構成の手順を本家Nodeと通常SQL / AOT / binary定義の各JS / Wasmで比べる。各文の結果またはエラーの文言と、最後の全表の内容が対象。rowid・PRIMARY KEYの位置（列・表の制約、重複、WITHOUT ROWIDの整数 / 非整数 / DESC / 複合key、引用した`"unique"`列・文字列・コメント・CONSTRAINT名を含む文）、明示rowid、引用付きの名前と式索引、CREATE UNIQUE INDEXと表の制約、部分索引・NULL・NOCASE / RTRIM・数値の比較、ON CONFLICTの対象と順序、REPLACEの削除順（外部キーのcascadeとtrigger、trigger本体のUPDATEへ及ぶ外側のOR REPLACE / OR IGNOREを含む）を含む。数百行の表では整列したコピーを使う状態で、挿入・更新・削除・失敗した文・REPLACE / IGNORE、NOCASE / DESC / 複合 / 部分索引の出入り、9個のUNIQUE列、triggerで交互に書く2表を確かめる。JS / Wasmでは、CREATE UNIQUE INDEXの成否と文言、transaction・savepointの取り消し後の衝突、SQLite画像のimport後の検査も比べる。全手順で3.53.4と3.54.1が一致することも確かめる。
