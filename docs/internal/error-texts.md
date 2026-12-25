# アプリが解析するエラー文言

2026-12-24、未リリース。アプリは制約の失敗やschemaの誤りをエラー文言で見分ける（CHECKの名前で入力の欄を選ぶ、`no such function`で拡張の有無を判断する、など）。0.3.0のSQLikeは多くの失敗を独自の文言で返していた。CHECKの失敗は表の名前を、STRICTは`datatype constraint failed: s.x`を、未知の関数は`unsupported SQL function or arity`を、名前の衝突は`schema object already exists`を返していた（[#23](https://github.com/mizchi/sqlike/issues/23)の6）。

```sql
CREATE TABLE c(a CHECK(a > 0), b, CONSTRAINT k CHECK(b < 10));
INSERT INTO c VALUES(0, 1);
-- 本家・現在: CHECK constraint failed: a > 0
-- 以前:       CHECK constraint failed: c
INSERT INTO c VALUES(1, 11);
-- 本家・現在: CHECK constraint failed: k
SELECT NoSuch(1);
-- 本家・現在: no such function: NoSuch
-- 以前:       unsupported SQL function or arity: nosuch
SELECT nosuch(zz) FROM c;
-- 本家・現在: no such column: zz（関数の誤りより名前の誤りが先）
```

## SQLiteの規則

本家Node（3.53.4）と公式SQLite WASM（3.54.1）で確かめた。

- **CHECK**: `CHECK constraint failed: X`のXは、`CONSTRAINT k`の名前があればその名前、なければ式の原文（前後の空白を除いた書いた通りの文字列）。列のCHECKも表のCHECKも同じで、宣言順に最初に失敗したものを返す。名前は`CONSTRAINT`の直後の名前で、間に別の制約があっても次のCHECKに付く。
- **STRICT**: `OP_TypeCheck`が`cannot store TEXT value in INT column s.x`と書く。値の型は`INT` / `REAL` / `TEXT` / `BLOB`で、列の型は宣言した通り。拡張コードは`SQLITE_CONSTRAINT_DATATYPE`。
- **型の不一致**: INTEGER PRIMARY KEY・rowid・LIMIT / OFFSETに整数にならない値を与えると、どれも`datatype mismatch`だけを返す。
- **名前の衝突**: `table "T" already exists` / `view v already exists`（CREATEに書いた通りの名前と引用）、`index i already exists`、`there is already a table named v`（索引の名前が表かviewと同じ）、`there is already an index named i`、`trigger tr already exists`。
- **種類の違い**: `use DROP VIEW to delete view v`、`use DROP TABLE to delete table t`。INSERT / UPDATE / DELETEがviewを書くと`cannot modify v because it is a view`。INSERTの列の並びにない名前は`table T has no column named zz`（Tは文に書いた表の名前）。
- **表の定義**: `table "q" has more than one primary key`、`PRIMARY KEY missing on table q`（WITHOUT ROWID）、`AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY`、`AUTOINCREMENT not allowed on WITHOUT ROWID tables`、列・引数・subqueryを読むDEFAULTは`default value of column [a] is not constant`。`sqlite3StartTable`は名前を列の定義より先に調べ、名前が使われていれば定義を作らないので、これらと重複した列・外部キー・STRICTの型などの定義の誤りは、IF NOT EXISTSなら何もせず、なければ`table t already exists`に代わる。構文エラーはその後も読む。
- **索引とtrigger**: ない表へのCREATE INDEX / CREATE TRIGGERは`no such table: main.x`、viewの索引は`views may not be indexed`、viewのBEFORE / AFTERのtriggerは`cannot create BEFORE trigger on view: v`、表のINSTEAD OFのtriggerは`cannot create INSTEAD OF trigger on table: t`。
- **関数**: `resolveExprStep`が名前を解決するときに、`no such function: X`、`wrong number of arguments to function X()`、`misuse of aggregate function X()`、`misuse of window function X()`、`X() may not be used as a window function`を記録する。Xは書いた通りの綴り（`%#T`）。集約でない関数のFILTERは`FILTER may not be used with non-aggregate X()`、引数が1つでないDISTINCTの集約は`DISTINCT aggregates must have exactly one argument`。`f(*)`は引数のない`f()`の呼び出しで（parse.y）、`random(*)`や`row_number(*) OVER ()`は値を返し、`abs(*)`は`wrong number of arguments to function abs()`。OVERの付いた呼び出しの引数の数が合わないとき、名前の最初の定義が集約でなければ（`abs`、scalarの定義が先の`min` / `max`）`wrong number`ではなく`X() may not be used as a window function`。
- **どの誤りを返すか**: 1つの結果列（WHEREなどの1つの式）の中で、関数の誤りは記録して、その関数の引数に進む。後の関数の誤りは前の記録を上書きする。列の誤りはそこで解決を止める。記録がある間は、名前・関数・subquery以外の節点（定数、演算子、CASE、INのリスト、行値）で解決を止める。関数は誤りのない呼び出しも含めて自身の引数の中の停止を受け止め（`WRC_Prune`）、後の兄弟の関数はまだ記録でき、その後の列もまだ解決する（`abs(1, nosuch())`は`abs`の誤り、`abs(a, nosuch())`は`nosuch`の誤り、`coalesce(abs(), 1) + missing`は`no such column: missing`）。LIKEとGLOBも関数で、`x LIKE y`は`like(y, x)`としてyから解決する。subqueryは記録があってもSELECTを解決してから止める。`IN (SELECT …)`は左辺の前にSELECTを解決する。結果列は1つずつ解決し、誤りのある最初の列で終わる。結果列はWHEREの前に、UPDATEのSETはWHEREの前に解決する。`json_object()`の奇数の引数、`json_set()`などの偶数の引数、誤った行値の文言は解決の後に出るので、他の誤りを上書きしない。
- **ダブルクォートの名前**: 修飾のない`"zz"`がどの列にも一致しないと`no such column: "zz" - should this be a string literal in single-quotes?`。`[zz]`、`` `zz` ``、`t."zz"`には付かず、同じ文の別の場所で`"zz"`と書いても、引用のない`zz`には付かない（`EP_DblQuoted`は参照ごと）。
- **その他の文言**: `sub-select returns 2 columns - expected 1`、`row value misused`、`IN(...) element has 3 terms - expected 2`、`HAVING clause on a non-aggregate query`、`too many SQL variables`、`variable number must be between ?1 and ?32766`、`bad JSON path: 'a'`、`json_object() requires an even number of arguments`、`json_set() needs an odd number of arguments`、`all VALUES must have the same number of terms`、`a NATURAL join may not have an ON or USING clause`。

## SQLikeの対応

- **CHECKの名前**（`error_text.mbt`の`check_constraint_name`）: 失敗したCHECKの位置から、表の保存したSQLを字句として読み、名前か式の原文を取り出す。名前はCONSTRAINTの後の列の定義の終わりまで、最後の列の後では最初の表の制約まで続き、列の追加と表の制約の間のコンマで消える（`sqlite3AddColumn`と同じ）。ALTER TABLEが書き換えた表のSQLから読むので、名前の変更や追加した列に従い、parserのないAOT / definedのruntimeも同じ文言を返す。読めないときは表の名前を返す。
- **関数の表**: 本家の`pragma_function_list`の名前・引数の数・集約かwindowかを文字列の表に持つ。SQLikeが実装しない関数か引数の数のとき、本家にない名前は`no such function`、本家に名前はあってその数がないものは`wrong number of arguments`、windowだけの関数は`misuse of window function`とする。本家が実行できる呼び出しは、SQLike独自の`unsupported SQL function or arity: X`のまま拒否する。
- **`f(*)`**: parserは`count`以外の`f(*)`を引数のない呼び出しとして読む。`count(*)`は内部の表し方のまま。
- **綴り**: parserは関数の呼び出しを読むとき、正規化した名前と引数の数ごとに最初の綴りを、その字句解析の番号とともに覚える（`call_spellings`）。文言は同じ字句解析の、同じ数の呼び出しの綴りを使うので、`abs(1), ABS()`は`ABS()`と書く。準備の前に呼び出しを作り直す処理（集約を除いた式など）があるので、構文木の節点ではなく名前と数で引く。
- **誤りを待つ**（`prepare.mbt`の`prepare_expression`）: 一番外の呼び出しが深さと待っている誤りを持つ。関数の誤りは`defer_function_error`が記録して引数を準備し、本家が止まる節点（`walk_stops_at`）は記録があれば内部の`prepare abort`で止まる。subqueryはその前にSELECTを準備する。関数の節点（`prepare_function_node`: 呼び出し、window、`x LIKE y`）は、引数の中の停止を受け止めて続ける。LIKEは本家の引数の順にyから準備する。終わりに、名前の誤り（`no such column`など）が起きていればそれを、なければ待っている誤りを返す。subqueryと結果列のtemplateは自身の深さで準備する（`prepare_isolate`）。
- **ダブルクォート**: parserは`"…"`のtokenから作った修飾のない列の参照の節点を覚え（1024を超えたら消す）、準備でその節点の列が見つからないときに限り本家の注記を付ける。誤りの時だけ照合するので、成功する文の速さは変わらない。
- **CREATE TABLEの名前を先に**: 実行する文の構文解析（`Parser`の`deferring`）では、表の定義の誤り（`refuse_definition`で投げる、本家が`sqlite3StartTable`の後に調べるもの）を受け止め、文の終わりまで読み飛ばして`RefusedTable`（名前、IF NOT EXISTS、名前までのCREATEの文、誤り）にする。実行はまず名前を調べ、空いていれば定義の誤りを返す。`Connection::prepare`は本家と同じく準備の時に調べる。保存したSQLを読み直す処理（ALTERの後の検査、image、import）は従来通りその場で失敗する。実行の時に調べる定義（照合順序、無効にした機能、生成列）も名前の後に移した。
- **拡張コード**: `SQLITE_CONSTRAINT_*`の判定を文言の先頭（`CHECK constraint failed`、`cannot store `など）で行う。以前は文言のどこかに含むかで判定していたので、`UNIQUE constraint`を含む名前のCHECKがUNIQUEの失敗に見えた。triggerの`RAISE(ABORT, 'cannot store …')`は文言が同じでも`SQLITE_CONSTRAINT_TRIGGER`のまま。
- **compileしたcatalog**: 問合せはbuildの時に解決するので、関数の表・綴り・誤りを待つ処理は`CAP_CATALOG_SPECIALIZED`で除く。実行時に起きる制約の文言（CHECKの名前、STRICT、NOT NULL、UNIQUE、`datatype mismatch`）は全てのruntimeが返す。

## 測定

**サイズ**（[記録](size-budget.md)）: mainからfull JS +19.9 KB（1.67%）・Brotli +4.8 KB（2.21%）、Wasm +15.1 KB（1.43%）・Brotli +5.7 KB（1.79%）。baseline・defined・aotはJS +12.7〜14.1 KB（1.35〜1.41%）、Wasm +11.4〜14.9 KB（1.29〜1.60%）。`aot-crud`はJS +3.1 KB（0.63%）・Brotli +0.7 KB、Wasm +3.6 KB（0.81%）・Brotli +1.0 KB で、その多くは実行時に要るCHECKの名前の読み取り（JS約2.1 KB）。レビューの修正（CREATE TABLEの名前を先に調べる処理、関数の節点での停止の受け止め、引用の節点）でfull JSが+3.3 KB、Wasmが+0.8 KB増えた。full Wasmは書き方で数KB揺れ、`window_call_error`で最初の定義を部分文字列として切り出す形では+7.7 KB大きかったので、文字を直接読む形にした。

**速さ**: full JSで3,000回ずつ実行した1文あたりの時間（µs）。9回測った最小を、mainと交互に3回（preparedは2回）実行した中の最小。

| 文 | main | 現在 |
| --- | ---: | ---: |
| 毎回違う動的SQL: 関数6つ・subquery・CASEのSELECT | 82.9 | 88.3 |
| 毎回違う動的SQL: 1行を読むSELECT | 32.2 | 33.2 |
| 毎回違う動的SQL: 1行のINSERT | 15.0 | 16.0 |
| preparedの1行を読むSELECT | 7.02 | 6.95 |
| preparedの1行のINSERT | 10.09 | 10.15 |

preparedの文は変わらない。動的SQLの字句解析・構文解析・準備は3〜6%遅い。割り当て（GCの回数）とdeoptは変わらず、呼び出しごとに増えた処理（綴りの記録、誤りを待つ包み、subqueryの深さ）を外したbuildでも戻らなかったので、コードが増えたことによるJITの差と見ている。レビューの修正の後に同じ方法で測り直した時は、環境の揺れ（数%）が大きく、mainとの差は読み取れなかった（最小で、動的SQLの3つが89.6→90.2、34.1→34.1、17.4→16.1、preparedが7.08→7.34、11.63→11.88 µs）。

## 検証

[テスト](../../tests/sqlike-error-texts.test.ts)で本家と比べる。

- 4経路（本家Node 3.53.4、公式SQLite WASM 3.54.1、SQLike JS / Wasm）の15の主題・651の場合（`tests/fixtures/sqlite-error-texts.json`）: 全ての制約を持つ表への各種の文、CHECKの名前（引用・注釈・ALTER・CONSTRAINTの位置）、STRICT、名前の衝突と種類・対象・定義、書いた通りの名前、関数の誤り、どの誤りを返すかと解決が止まる節点、DROPの種類と句をまたぐ誤りの順、列の名前・行値・結合・HAVING・parameter・JSONのpath、subquery・JSONの引数の数・VALUES・compound、`f(*)`と引数の数が合わないwindowの呼び出し、名前を定義より先に調べるCREATE TABLE・呼び出しごとの綴りと引用・誤りのない呼び出しとLIKEの後も続く解決。各文の結果（行か文言）と最後のschemaが全て一致する。
- 文言そのもの: 代表的な27の文言を固定する（片方が変わればここで読める）。
- SQLike独自の拒否: 本家が実行できる`abs(DISTINCT a)`、`strftime()`、`(1, 2) = (SELECT 1, 2)`が、本家の文言に見えない独自の文言で失敗すること。
- 6経路（SQLike JS / Wasm、AOT JS / Wasm、defined JS / Wasm）: CHECKの名前、STRICT、NOT NULL、UNIQUE、LIMIT / OFFSETの`datatype mismatch`を本家と比べる。コードを返す経路では、STRICTの誤りが`SQLITE_CONSTRAINT_DATATYPE`、同じ文言のRAISEが`SQLITE_CONSTRAINT_TRIGGER`で、本家の拡張コードと同じこと。
- `Connection::prepare`（`interface_test.mbt`）: 既存の表へのIF NOT EXISTSの定義の誤りは何もせず、IF NOT EXISTSがなければ`table t already exists`、新しい表なら準備の時に定義の誤り。
- 調査: 上とは別に作った659の場合を本家と比べ、575が一致した。残る84の差は下の通り。

## 残る差

- **構文エラー**: 本家は`near "X": syntax error`・`incomplete input`・`unrecognized token: "X"`。SQLikeは独自の文言（`SQL syntax: expected …`、`unsupported or trailing SQL: …`、`unterminated SQL quote`など）。既存の表へのCREATE TABLEの名前の後の構文エラーは、本家が`table t already exists`、SQLikeが構文エラー。IF NOT EXISTSで既存の表に定義の誤りとその後の構文エラーがある文は、本家が構文エラー、SQLikeは定義の誤りの後を読まないので何もしない。
- **SQLikeが未対応として拒否する文**: 本家が実行する文を独自の文言で拒否する。`AS`を省いた列の別名（`SELECT 1 x`）、viewの列の並び、`COLLATE`の未知の名前、`UPDATE OR IGNORE`、制約のない`CONSTRAINT k`、コンマのない表の制約の並び（`UNIQUE(a) CHECK(a > 0)`）、CHECKの`ON CONFLICT`、REGEXP / MATCH / INDEXED BY、`abs(DISTINCT a)`、引数のない`count()`、`strftime()`などの未実装の関数と引数の数、REINDEX / VACUUM / ANALYZE / EXPLAIN / ATTACH、未知のPRAGMA、INSERTの重複した列。
- **本家が拒否しSQLikeが受け付ける文**: 表の制約とコンマの後の列の定義（本家は構文エラー）、非集約の`SELECT … HAVING 1`。
- **誤りの順**: UPDATEのSETとWHEREの両方に誤りがあるとき、複数行のVALUESの後の行の列の誤りと前の行の関数の誤りの順が本家と違う場合がある。
- **定義の時に検査する式**: 未知の関数を読むDEFAULTを本家はCREATEで受け付け、使う時に失敗する。SQLikeはCREATEで`no such function`。未知の関数の索引の式は`non-deterministic or unsupported index expression`。
- **ALTER TABLEの制約**: SQLikeは`ALTER TABLE … ADD CONSTRAINT k CHECK(…)`を列の追加として表のSQLに足す。既存の行の違反は本家が`constraint failed`、SQLikeが`CHECK constraint failed`。式の誤りは本家が`no such column: zz`など、SQLikeが`error in table q after add column: …`。本家が`constraint k already exists`で拒否する同じ名前の制約を、SQLikeは重ねて足す。名前のない`ADD CHECK(…)`とDROP CONSTRAINTは未対応として拒否する（TODOのS06）。
- **schemaの名前**: `main.t`のように修飾した名前は構文として拒否する（本家は`table t already exists`、`no such table: main.x`など）。
- **綴りとダブルクォートの記録**: 文の準備の途中でviewやtriggerの本体を字句解析すると、その後の関数は小文字の名前になる。1つの文で同じ名前と引数の数の呼び出しを違う綴りで書くと、最初の綴りを使う。準備の前に作り直した列の参照（集約を除いた式など）には注記が付かない。
- **WHEREの集約**: 集約の問合せのWHEREの集約を本家は`misuse of aggregate: sum()`、SQLikeは`misuse of aggregate function sum()`と書く（集約でない問合せでは両方とも後者）。
- **JSON**: `json_extract('{}', '$.a[')`を本家はNULLにし、SQLikeは`bad JSON path`で失敗する。引数のない`json_set()`や引数1つの`json_extract()`を本家はNULLにし、SQLikeは未対応として拒否する。
- **bindingの数**: SQLikeはbindingの数が足りない文を準備の前に`SQL binding count mismatch`で拒否するので、本家がNULLとして実行する文や、準備の誤りを返す文と違う。
