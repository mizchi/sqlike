# 本家が読まない行と式

2026-12-21、未リリース。SQLikeはAND / ORの両辺、WHEREの全ての項、FROMの全ての行の結果列を計算してからLIMIT / OFFSETで切っていた。本家は値が決まった時点で残りの式を計算せず、LIMITに届いた走査を止め、OFFSETで飛ばす行の結果列を計算しない。そのため壊れたJSONや`integer overflow`になる値を持つ行があると、本家が答える文がSQLikeでは失敗した（[#23](https://github.com/mizchi/sqlike/issues/23)の2）。実装は[evaluate.mbt](../../packages/sqlike/src/full/evaluate.mbt)の`and_or_value` / `holds` / `jumps`、[where_terms.mbt](../../packages/sqlike/src/full/where_terms.mbt)、[query.mbt](../../packages/sqlike/src/full/query.mbt)の`query_limit` / `early_cte` / `scan_stops` / `group_stops` / `aggregate_calls`、[compound.mbt](../../packages/sqlike/src/full/compound.mbt)の`compound_relation`、[subquery_once.mbt](../../packages/sqlike/src/full/subquery_once.mbt)の`subquery_relation`。

```sql
CREATE TABLE d(id INTEGER PRIMARY KEY, body);
INSERT INTO d VALUES(1, 'bad'), (2, '{"a":1}');
SELECT json(body) FROM d LIMIT 1 OFFSET 1;          -- 本家・現在: {"a":1}。以前: malformed JSON
SELECT (SELECT json(body) FROM d ORDER BY id DESC); -- 本家・現在: {"a":1}。以前: malformed JSON
SELECT id FROM d WHERE body LIKE '{%' AND json(body) IS NOT NULL; -- 本家・現在: 2。以前: malformed JSON
```

方針は、SQLikeが本家より多く評価するのは許し、少なく評価しないこと。本家がエラーにする文をSQLikeが成功させる向きは避ける。本家の計画（結合の順・索引・sorter）で評価する範囲が変わる所は、全てを評価する以前の動作を残す。

## SQLiteの規則

本家Node（3.53.4）と公式SQLite WASM（3.54.1）で同じ結果になることを確かめた。

- **値としてのAND / OR**（`exprCodeTargetAndOr`）: 両辺を計算する。ただし`sqlite3ExprSimplifiedAndOr`が、32 bitに収まる0以上の整数のliteral（10進・16進）とTRUE / FALSEで決まる辺を入れ子まで畳み、結果は`x AND x`の形に正規化される。subqueryを持つ辺は、他方で値が決まるときに計算しない（左だけがsubqueryを持つときは右を先に計算する）。計算しなかったときの値は整数の0か1。`-0`・`0.0`・`'0'`・`2147483648`は何も決めない。
- **条件としてのAND / OR**（`sqlite3ExprIfTrue` / `IfFalse`、`SQLITE_JUMPIFNULL`）: WHEREの項、CASE WHEN・iif、HAVING、集約のFILTER、ON、triggerのWHEN、部分索引では、値が決まった辺で止まる。左だけがsubqueryを持つときは右を先に試す（`exprEvalRhsFirst`）。NOTとIS [NOT] TRUE / FALSEはその中へ進む。CHECKはNULLを通す向きで同じく止まる。外部結合のONはliteralを畳まない（`EP_OuterON`）。windowのFILTERは入力の結果列なので（`windowAggStep`）、値としてのAND / ORになる。
- **WHEREの項**: WHEREをANDで項に分ける（COLLATEとlikely / unlikely / likelihoodの中も見る）。FROMの列を読まず、subqueryを持たず、決定的な項は走査の前に節の順で一度だけ試す。FROMがなければ全ての項がそれにあたる。索引のない1つの表の走査は、残りの項を節の順に試し、相関subqueryを持つ項を最後に回す。索引が満たす項は行を絞る。
- **LIMIT / OFFSET**（`computeLimitRegisters`）: 行を読む前にLIMITを計算し、0でなければOFFSETを計算する。型が合わなければ`datatype mismatch`。LIMIT 0の文は行を読まない。平坦化できず2回以上参照するCTEだけは、文の始めに計算する。
- **走査の打ち切り**: sorterを使わない文は、読んだ順に行を出す。OFFSETで飛ばす行の結果列は計算せず、LIMITに届けば走査を止める。ORDER BYがrowidかWITHOUT ROWIDの主キーの先頭の列（全て同じ向き）なら、その順の走査で満たす（逆向きなら逆に読む）。
- **集約**: groupはkeyの順に読み、ORDER BYがないか、GROUP BYと同じ昇順なら、LIMITに届いたgroupで止まる。各groupの集約は、HAVINGを満たさないgroupやOFFSETで飛ばすgroupも含めて全て計算する（`SELECT sum(abs(n)) FROM g GROUP BY k HAVING count(*) > 5`は`integer overflow`）。AND / OR・CASE・coalesce・iifが読まない集約（`SELECT 0 AND sum(abs(n)) FROM g`）と、subqueryに移る外側の集約も同じ。ただし`0 AND x`は、どちらの辺も関数を持たなければ構文解析で0に畳まれ（`sqlite3ExprAnd`）、`x`のsubqueryに移る集約も消える。OFFSETで飛ばすgroupは結果列を計算しない。GROUP BYと同じ項のDESCのORDER BYでは止まらないことがある（`GROUP BY id ORDER BY id DESC LIMIT 1`は全てのgroupを読む）。
- **scalar subqueryとEXISTS**: LIMITを`(LIMIT) <> 0`に、なければ1に置き換え、OFFSETは残す。この0はNUMERIC affinityを持つので（`sqlite3CodeSubselect`）、`'0'`・`' 0'`・`'0.0'`は0、`'x'`とBLOBは1になる。
- **compound**: ORDER BYのないUNION ALLは、各armがLIMIT / OFFSETの数を共有する。OFFSETで飛ばす行の結果列は計算せず、LIMITに届いた後のarmは実行しない。他の演算子のarmは一時表に全て計算する。

## SQLikeの対応

- **AND / OR**: `and_or_value`が値としての規則を、`holds` / `jumps`が条件としての規則を実装し、上の各所の呼び出しを置き換えた（windowのFILTERは値として計算する）。束縛済みの式（`bound_expression.mbt`）は、subqueryを持つか畳めるAND / ORを元の式のまま評価し、`bound_where_holds` / `bound_jumps`で同じ規則にする。
- **WHEREの項**: `where_plan`がWHEREを項に分け、FROMの列を読まない項（`constant_term`。`random`・`changes`・`last_insert_rowid`などは除く）を走査の前に試す。`scanned_table`が1つの表の走査で、`secondary_indexed`（索引か、INTEGER PRIMARY KEY以外のUNIQUE）がなく、subqueryを持つ項がないときだけ、項を節の順に試して最初の偽で止める。それ以外は全ての項を試す。SELECT・UPDATE・DELETE・INSERT SELECT・UPDATE FROMで使う。
- **LIMIT / OFFSET**: `query_limit`が、subqueryを持たないLIMIT / OFFSETを行を読む前に計算する（持つものはCTEを束ねた後）。LIMIT 0は、`early_cte`（FROMで1回だけ参照するのでないCTE）がなければ何も読まずに空を返す。
- **走査の打ち切り**: `scan_stops`が、FROMのない文か、索引のない1つの表をGROUP BY・DISTINCT・集約・windowなしで読み、ORDER BYがないかrowid（AS名で隠れていない名前）かWITHOUT ROWIDの主キーの先頭の列（`primary_directions`の向き）であるときに、走査の向きを返す。その文はWHEREを行ごとに試しながら、OFFSETの行を飛ばし、LIMITで止める。
- **集約**: `group_stops`（DISTINCT・windowがなく、ORDER BYがないかGROUP BYと同じ昇順）なら、groupの列挙をLIMITで止め、OFFSETのgroupを結果列なしで飛ばす。EXISTSはgroupをkeyの順に並べないので止めない。`aggregate_calls(lazy=true)`が、AND / OR・CASE・coalesce・ifnull・iifの中にあるか、scalar / INのsubqueryに移る集約を集め、全てのgroupでHAVINGの前に計算する。HAVINGがあるか止める文では、HAVINGで落ちるgroupとOFFSETで飛ばすgroupの残りの集約も計算する。残すgroupの残りの集約は結果列が計算するので、二度は計算しない。列とliteralだけを読むcount・min・max・avg・totalは失敗しないので除く。
- **scalar subqueryとEXISTS**: `subquery_relation`がIN以外のsubqueryのLIMITを本家と同じく置き換える。literalはその場で`limit_nonzero`に通し、他の式は`$nonzero`で包んで`query_limit`が計算する。以前は明示拒否していたEXISTSの小数のLIMITも、本家と同じく1行を読む。LIMIT / OFFSETを使わずsubqueryを使う構成（`CAP_EXPRESSION_SUBQUERY`）でもLIMITを計算し、どちらも使わない構成では打ち切りの処理を除く。
- **compound**: `compound_relation`は、最後の他の演算子より後のUNION ALLのarmを、残りのLIMITとOFFSETを渡して1つずつ実行し、LIMITに届けば止める。armが行を返さず、OFFSETが残っていれば、EXISTSと同じく結果列なしでarmの行を数えてOFFSETから引く（DISTINCTのarmは結果列が要るので普通に計算する）。armを足すごとに中間結果の100,000行の上限を確かめる。
- **サイズ**: mainからfull JS +22.8 KB（2.2%）、Wasm +18.2 KB（2.0%）、aot-crud JS +13.2 KB（2.8%）、Wasm +11.7 KB（2.7%）。Brotliでは最大5.1 KB（[記録](size-budget.md)）。このうちレビューの指摘の修正（集約・条件の順・subqueryのLIMITのaffinity）がfull JS 1.7 KB・Wasm 3.1 KB、aot-crud JS 0.5 KB・Wasm 1.5 KB。AND / ORとWHEREの項（どのprofileにもある）がfull JSの約10 KBとaot-crudの大半、LIMIT / OFFSETの打ち切り・groupの打ち切り・UNION ALLの共有・WITHOUT ROWIDの主キーの順が残りの約10.7 KB。後者は`CAP_QUERY_LIMIT_OFFSET`と`CAP_EXPRESSION_SUBQUERY`のどちらもない構成では除き、aot-crudではJS 1.9 KB・Wasm 3.8 KBになる（除く前はJS 13 KB）。

## 残る差

結合の順による2文、EXISTSに移る集約と、最後のエラーの文言のほかは、どれもSQLikeが本家より多く評価し、本家が答える文がSQLikeでエラーになる向き。

- 結合: 本家は項を外側のloopへ移し、結合の順を選び、LIMITで止める。SQLikeは組ごとに全ての項を試し、全ての組を作ってから切る。結合の順は計画で決まるので、本家だけがエラーにする文もある（`SELECT * FROM e JOIN g ON json(g.body)`で`e`が空のとき、本家は`g`を外側に回して失敗し、SQLikeは空を返す）。これは以前からの差。
- 平坦化されるFROMのsubquery・view・CTE（`SELECT * FROM (SELECT json(body) FROM g) LIMIT 1`）、2回以上参照する平坦化できるCTEのLIMIT 0、`MATERIALIZED`の指定（構文として未対応）。
- rowidと主キー以外のORDER BY（本家はsorterでLIMITの行だけを残す）、DISTINCT、window、GROUP BYのDESCのORDER BY。
- 索引を持つ表、subqueryを持つWHERE（全ての項を試す）、索引が満たすrowidの項（`json(body) AND id < 2`）、外部結合のONの定数の偽の項。
- 外側の集約を持ち上げたsubquery、行値のsubquery operand（明示拒否）、`random()`（未対応）。
- 集約の構文解析での畳み込み: `0 AND (SELECT sum(t.v))`を本家は構文解析で0に畳み、集約のないSELECTとして行ごとに0を返す。SQLikeは集約のSELECTとして移る集約を計算する（失敗するか1行を返す）。HAVINGの定数の項（`HAVING 0.0 AND …`）を本家はWHEREへ移して行を読まないが、SQLikeはgroupごとに集約を計算する。いずれも以前からの差。
- EXISTSに移る外側の集約（`SELECT EXISTS (SELECT sum(abs(t.v))) FROM t`）は、EXISTSが結果列を読まないので計算しない。本家は計算して失敗しうる。以前からの差で、本家がエラーにする文をSQLikeが成功させる向き。
- HAVINGで落ちるgroupの集約はHAVINGの後に計算する。2つの集約が違うエラーになる文は、本家と違う文言で失敗しうる（どちらも失敗し、変更は戻る）。

## 測定

50,000行（5,000 group）の表で、各文を7回実行した中央値。単位はms。同じ版を測り直した差は±10%ほどある。

| 文 | JS main | JS 現在 | Wasm main | Wasm 現在 |
| --- | ---: | ---: | ---: | ---: |
| `SELECT k, sum(v), count(*) FROM t GROUP BY k HAVING count(*) > 5`（全てのgroupを残す） | 341 | 334 | 256 | 270 |
| `SELECT k, sum(v), max(v) FROM t GROUP BY k HAVING count(*) > 50`（全てのgroupを落とす） | 251 | 297 | 198 | 232 |
| `SELECT k, sum(v), max(v) FROM t GROUP BY k` | 373 | 399 | 288 | 279 |
| `SELECT k, sum(v) FROM t GROUP BY k LIMIT 10` | 292 | 232 | 211 | 169 |
| `SELECT id, v FROM t WHERE v > 10 AND k > 100` | 271 | 275 | 269 | 241 |
| `SELECT id, v FROM t WHERE v % 7 = 0 AND k % 3 = 1 OR id < 5` | 216 | 183 | 171 | 153 |
| `SELECT id, v + 1 FROM t LIMIT 10 OFFSET 40000` | 353 | 108 | 298 | 78 |
| `SELECT id, v + 1 FROM t ORDER BY id DESC LIMIT 10` | 357 | 87 | 308 | 82 |
| `SELECT v FROM t UNION ALL SELECT k FROM t LIMIT 10` | 110 | 0.5 | 72 | 0.1 |
| `SELECT count(*) FROM (SELECT v FROM t UNION ALL SELECT k FROM t)` | 168 | 169 | 123 | 121 |
| `UPDATE t SET v = v + 1 WHERE v > 50 AND k < 2500` | 321 | 253 | 241 | 192 |

遅くなるのは、HAVINGで落ちるgroupの集約を本家と同じく計算する文だけ（全てのgroupを落とすとJS・Wasmとも約17%）。HAVINGの前に全てのgroupの集約を計算した版は、全てのgroupを残す文でもJS 19%・Wasm 11%遅くなったので、落ちるgroupだけに絞り、失敗しない集約を除いた。結果列が読まない集約も計算するよう直した版では、上の文はどれも直す前の版と測り直しの幅に収まった。外側の行ごとに実行する集約のsubquery（2,000行、`SELECT sum((SELECT max(v) + 1 FROM t AS i WHERE i.id = o.id)) FROM t AS o`）はmainのJSと比べて+4%、`LIMIT ?`のscalar subqueryは-40%。

## 検証

[テスト](../../tests/sqlike-evaluation-order.test.ts)で本家と比べる。

- 6経路（SQLike JS / Wasm、AOT JS / Wasm、defined JS / Wasm）の16文: literalとsubqueryで決まるAND / OR、CASE WHEN・iif・FILTER・HAVING・NOT・IS [NOT] TRUE・likelyの中の条件、RETURNINGの値。
- 6経路の11文: 節の順の項、FROMを読まない項、相関subqueryの中の項、UPDATE / DELETEのWHERE、外部結合のONのliteral。
- 6経路の25文: LIMIT・LIMIT 0・rowidの逆順のOFFSET・WITHOUT ROWIDの主キーの順、FROMのないOFFSET、scalar subqueryの暗黙のLIMIT 1と相関subquery・LIMIT 'x'・LIMIT 0・LIMIT '0'・LIMIT -1・式のLIMIT、UPDATEのSETのsubquery、GROUP BYのLIMITと集約のOFFSET、UNION ALLのLIMIT / OFFSETの共有と集約のarm、UNIONの後のUNION ALL、INSERT SELECTのLIMIT / OFFSET。
- JS / Wasmの7つの場合を文ごとの成否と結果で比べる: 何も決めないliteral、走査の前に試す項（空の表を含む）、LIMIT / OFFSETの型と順（`datatype mismatch`、LIMIT 0のOFFSET、subqueryのLIMITとそのaffinity）、条件で後に回るsubqueryの辺（CASE WHEN・iif・FILTER）と値としてのwindowのFILTER、全てのgroupで計算する集約（AND / OR・CASE・coalesce・iif・HAVINGの中、OFFSETで飛ばすgroupの移る集約、keyの順のEXISTS）、本家が読む行のエラー（LIMIT 2、DESC、HAVINGの前の集約、UNION ALLのLIMIT 2、DISTINCTのarm）、subqueryを持つWHERE。
- JS / Wasmで、LIMITを共有するUNION ALLが100,000行を超えれば`SQL result resource limit`で拒否し、100,000行までは返すこと。
- [query profile](../../tests/sqlike-query-profile.test.ts)のAOT・definedで、EXISTSの小数のLIMITが本家と同じく1行を読むこと。
- 両版の一致: 上の全ての文で本家Node（3.53.4）と公式SQLite WASM（3.54.1）が同じ結果になること。
- 調べた510文（[#23](https://github.com/mizchi/sqlike/issues/23)の例を含む）で、本家がエラーにする文をSQLikeが成功させるのは、上の結合の順による2文だけ。
