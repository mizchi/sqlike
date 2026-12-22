# 本家が読まない行と式

2026-12-21、未リリース。SQLikeはAND / ORの両辺、WHEREの全ての項、FROMの全ての行の結果列を計算してからLIMIT / OFFSETで切っていた。本家は値が決まった時点で残りの式を計算せず、LIMITに届いた走査を止め、OFFSETで飛ばす行の結果列を計算しない。そのため壊れたJSONや`integer overflow`になる値を持つ行があると、本家が答える文がSQLikeでは失敗した（[#23](https://github.com/mizchi/sqlike/issues/23)の2）。実装は[evaluate.mbt](../../packages/sqlike/src/full/evaluate.mbt)の`and_or_value` / `holds` / `jumps`、[where_terms.mbt](../../packages/sqlike/src/full/where_terms.mbt)の`where_plan` / `propagated_columns` / `fix_reads` / `having_to_where`、[query.mbt](../../packages/sqlike/src/full/query.mbt)の`query_limit` / `early_cte` / `scan_stops` / `group_stops` / `aggregate_calls`、[compound.mbt](../../packages/sqlike/src/full/compound.mbt)の`compound_relation`、[subquery_once.mbt](../../packages/sqlike/src/full/subquery_once.mbt)の`subquery_relation`。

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
- **INとBETWEEN**（`sqlite3ExprCodeIN`、`exprCodeBetween`）: 値が2つ以下のINのリストと、定数でない値を持つリストは、左の項の後に値を順に比べ、最初に一致した所で止まる（`IN_INDEX_NOOP`。関数を持つ定数も`OP_Once`の中でその場で計算する）。3つ以上の値がどれも定数のリストは、全ての値を先に計算する。条件としてのBETWEENは`x >= a AND x <= b`として、xを1度計算して決まった辺で止まり、値としてのBETWEENは3つとも計算する。左の項が索引の列なら、本家は索引を引くためにINの全ての値を先に計算することがある（`rowid IN (1, abs(-9223372036854775808))`は行の前に失敗する）。
- **WHEREの項**: WHEREをANDで項に分ける（COLLATEとlikely / unlikely / likelihoodの中も見る）。FROMの列を読まず、subqueryを持たず、決定的な項は走査の前に節の順で一度だけ試す。FROMがなければ全ての項がそれにあたる。索引のない1つの表の走査は、残りの項を節の順に試し、相関subqueryを持つ項を最後に回す。索引が満たす項は行を絞る。
- **定数の伝播**（`propagateConstants`）: SELECTのWHEREの頂点がANDなら、最上位の項の`列 = 定数`（`==`も。ISと、likely()・COLLATEの中のANDは除く）が、その列を他の項で定数に置き換える。列はFROMの裸の列（`c COLLATE BINARY = 'x'`は除く）、定数はsubquery・変わる関数・置き換えていない列を持たず、affinityのない式（CASTと列は除き、その名の列を指すTRUE / FALSEも列として除く。`upper('x')`・`'x' || ''`・`likely(c)`・parameterは含む）で、比較の照合順序はBINARY（NOCASEの列も`= 'x' COLLATE BINARY`なら置き換える）。後の項が先に列を決め、INTEGER PRIMARY KEYとrowidは同じ列。置き換えた定数は列のaffinityを持ち（TEXTの列では`-9223372036854775808`が文字列になり、`abs`はREALを返す）、BLOB affinityの列は比較（=・==・<・<=・>・>=・IS）の直接の項でだけ置き換える（右の項は左がTEXT affinityでないとき。列を指すTRUE / FALSEも同じ）。列を決める限り置き換えを繰り返すので、前の回に置き換えた列を読む定数も列を決める（`c = 'x' AND d = c || ''`は`d`も決め、`d = c`は決めない）。内部結合のONの項も列を決める（LEFT JOINのONと、RIGHT JOINがあれば全てのONは除く）。置き換えでFROMの列を読まなくなった項は、上の走査の前に試す項になる（空の表でも試す）。置き換えた列（`EP_FixedCol`）は読まれた時にその場で定数を計算するので、CASE・AND / OR・coalesce・iif・IN・BETWEENが読まない列の定数は計算しない。定数は置き換えるたびに複製する（`sqlite3ExprDup`）ので、前の列を2回読む定数の鎖（`c1 = coalesce(c0, c0) AND c2 = coalesce(c1, c1) …`）は列の数について指数的に大きくなり、22列で約8秒かかる。subquery・CTE・compoundのarm・INSERT SELECT・UPDATE FROM・平坦化したsubqueryのどのSELECTでも行い、UPDATE・DELETEでは行わない。
- **LIMIT / OFFSET**（`computeLimitRegisters`）: 行を読む前にLIMITを計算し、0でなければOFFSETを計算する。型が合わなければ`datatype mismatch`。LIMIT 0の文は行を読まない。平坦化できず2回以上参照するCTEだけは、文の始めに計算する。
- **走査の打ち切り**: sorterを使わない文は、読んだ順に行を出す。OFFSETで飛ばす行の結果列は計算せず、LIMITに届けば走査を止める。ORDER BYがrowidかWITHOUT ROWIDの主キーの先頭の列（全て同じ向き）なら、その順の走査で満たす（逆向きなら逆に読む）。
- **集約**: groupはsorterからkeyの順に読み、ORDER BYがないか、GROUP BYと同じ昇順なら、LIMITに届いたgroupで止まる。GROUP BYの列の索引（DESCを含む）やWITHOUT ROWIDの主キーがあれば、その順にgroupを読むことがある。各groupの集約は、HAVINGを満たさないgroupやOFFSETで飛ばすgroupも含めて全て計算する（`SELECT sum(abs(n)) FROM g GROUP BY k HAVING count(*) > 5`は`integer overflow`）。AND / OR・CASE・coalesce・iif・INのlist・BETWEENの境界が読まない集約（`SELECT 0 AND sum(abs(n)) FROM g`、`SELECT 1 IN (1, sum(abs(n))) FROM g`）と、subqueryに移る外側の集約も同じ。ただし`0 AND x`は、どちらの辺も関数を持たなければ構文解析で0に畳まれ（`sqlite3ExprAnd`。LIKE・GLOB・CURRENT_TIMEは関数で、INのlistは関数でない）、`x`のsubqueryに移る集約も消える。OFFSETで飛ばすgroupは結果列を計算しない。GROUP BYと同じ項のDESCのORDER BYでは止まらないことがある（`GROUP BY id ORDER BY id DESC LIMIT 1`は全てのgroupを読む）。
- **HAVINGの項のWHEREへの移動**（`havingToWhere`）: GROUP BYがあれば、HAVINGのANDの項のうち、整数の0（`0x0`を含む）とFALSEでなく、定数とBINARYの照合順序のGROUP BYの項（列は名前を解決して比べ、COLLATEで包んだ全体も同じ項とみなす。TRUE / FALSEも、同じ名前の列があればその列）だけを決定的な関数（LIKE・GLOBを含む）で読み、集約・subquery・外側の列を持たない項を、WHEREの最後へ移してHAVINGのその場所を1にする。移った項は行ごとに試すので、その項が落とすgroupはできず、集約も計算しない（`SELECT k, sum(abs(n)) FROM g GROUP BY k HAVING k = 'json'`は答える）。GROUP BYがなければ移さない。
- **EXISTSのgroup**: EXISTSはORDER BYとDISTINCTを捨て（`IgnorableOrderby`）、keyの順に読んだgroupの集約を、結果列のものも含めて全て計算し、最初に残すgroupで止まる（`SELECT EXISTS (SELECT sum(abs(n)) FROM g GROUP BY k)`は`integer overflow`）。ORDER BYの集約は計算しない。
- **scalar subqueryとEXISTS**: LIMITを`(LIMIT) <> 0`に、なければ1に置き換え、OFFSETは残す。この0はNUMERIC affinityを持つので（`sqlite3CodeSubselect`）、`'0'`・`' 0'`・`'0.0'`は0、`'x'`とBLOBは1になる。
- **compound**: ORDER BYのないUNION ALLは、各armがLIMIT / OFFSETの数を共有する。OFFSETで飛ばす行の結果列は計算せず、LIMITに届いた後のarmは実行しない。他の演算子のarmは一時表に全て計算する。

## SQLikeの対応

- **AND / OR**: `and_or_value`が値としての規則を、`holds` / `jumps`が条件としての規則を実装し、上の各所の呼び出しを置き換えた（windowのFILTERは値として計算する）。部分索引のWHEREは、行を索引に入れるか（`index_values`）、UNIQUEの衝突を探す同じkeyの行（`find_index_conflict`）、整列した索引のコピー、SQLiteの画像への書出し（`sqlite_export`）のどれでも`holds`で試す。束縛済みの式（`bound_expression.mbt`）は、subqueryを持つか畳めるAND / ORを元の式のまま評価し、`bound_where_holds` / `bound_jumps`で同じ規則にする。
- **WHEREの項**: `where_plan`がWHEREを項に分け、FROMの列を読まない項（`constant_term`。`random`・`changes`・`last_insert_rowid`などは除く）を走査の前に試す。`scanned_table`が1つの表の走査で、`secondary_indexed`（索引か、INTEGER PRIMARY KEY以外のUNIQUE）がなく、subqueryを持つ項がないときだけ、項を節の順に試して最初の偽で止める。それ以外は全ての項を試す。SELECT・UPDATE・DELETE・INSERT SELECT・UPDATE FROMで使う。
- **定数の伝播**: `where_plan(propagate=true)`が、1つの表を読むSELECT（INSERT SELECTの逐次挿入とrowidの点検索を含む）で、`propagated_columns`により本家と同じ列を同じ回の順に決め、`constant_term`がそれらの列と定数だけを読む項を走査の前に試す項にする。`fix_reads`は置き換えた列を`$fixed`（列の位置・列・定数）として項に書き込み、評価が`$fixed`に届いた時に定数を計算して列のaffinityを与え、その項を1度試す間は値を覚えておく（`constants_hold`）。affinity・照合順序・行値の項としては列のまま扱う。列ごとの`$fixed`は1度だけ作って共有し、条件の辺がsubqueryを持つかの判定（`has_subquery`）は`$fixed`の中を見ない（定数はsubqueryを持たない）ので、定数の鎖でも本家のように指数的には増えない。列を決める回は鎖の長さだけあり、各回が全ての項を見るので、計画は項の数の2乗に比例する（32列で数ms）。`truth_column`は、その名の列を指すTRUE / FALSEを、列を決める項の両辺とBLOBの列の規則で列として扱う。点検索（`bound_point.mbt`）は以前、行がなければ走査の前の項を試さず、INSERT SELECTの逐次挿入は全ての項を試していた。
- **INとBETWEEN**: 左の項が行の列を読まない（定数・外側の列・置き換えた列）とき、値が2つ以下のINは順に比べて最初の一致で止まり（`evaluate_call`）、条件としてのBETWEENは決まった辺で止まる（`jumps`）。左の項が行の列を読むときは本家が索引を引くために先に計算することがあり、3つ以上の値のINは本家が全てを定数と見なすか（置き換えた列も定数）で変わるので、どちらも全てを計算する以前の動作を残す。
- **LIMIT / OFFSET**: `query_limit`が、subqueryを持たないLIMIT / OFFSETを行を読む前に計算する（持つものはCTEを束ねた後）。LIMIT 0は、`early_cte`（FROMで1回だけ参照するのでないCTE）がなければ何も読まずに空を返す。
- **走査の打ち切り**: `scan_stops`が、FROMのない文か、索引のない1つの表をGROUP BY・DISTINCT・集約・windowなしで読み、ORDER BYがないかrowid（AS名で隠れていない名前）かWITHOUT ROWIDの主キーの先頭の列（`primary_directions`の向き）であるときに、走査の向きを返す。その文はWHEREを行ごとに試しながら、OFFSETの行を飛ばし、LIMITで止める。
- **集約**: 索引（`secondary_indexed`）のない1つのrowid表を読み、`group_stops`（DISTINCT・windowがなく、ORDER BYがないかGROUP BYと同じ昇順）なら、groupの列挙をLIMITで止め、OFFSETのgroupを結果列なしで飛ばす。本家が索引かWITHOUT ROWIDの主キーの順にgroupを読みうる文は止めず、全てのgroupの集約を計算する。`aggregate_calls(lazy=true)`が、AND / OR・CASE・coalesce・ifnull・iif・INのlist・BETWEENの境界の中にあるか、scalar / INのsubqueryに移る集約を集め、全てのgroupでHAVINGの前に計算する。HAVINGがあるか止める文では、HAVINGで落ちるgroupとOFFSETで飛ばすgroupの残りの集約も計算する。残すgroupの残りの集約は結果列が計算するので、二度は計算しない。列とliteralだけを読むcount・min・max・avg・totalは失敗しないので除く。
- **HAVINGの項のWHEREへの移動**: `having_to_where`が本家と同じ項をWHEREの最後へ移してから、上のWHEREの項の規則で試す。GROUP BYの項との比較は、結果列の検査（`validate_group_output`）と同じく名前を解決した式（`resolved_expression_json`）で行い、subqueryを持つ項はどれとも等しくしない。TRUE / FALSEは、同じ名前の列（外側の列を含む）があればその列として扱う。構文解析で0になる`0 AND x`は`folds_to_zero`が、関数の有無は`calls_function`が判定する。`random`・`randomblob`・`changes`・`total_changes`・`last_insert_rowid`は`constant_term`と同じ`volatile_function`で除く。
- **EXISTSのgroup**: EXISTSはORDER BY以外の集約（`aggregate_calls(orders=false)`）を、読む全てのgroupで計算する。止められる文（上と同じ条件で、ORDER BYとDISTINCTを除く）ではgroupをkeyの順に並べ、最初に残すgroupで止まる。それ以外は並べずに全てのgroupを読む。
- **scalar subqueryとEXISTS**: `subquery_relation`がIN以外のsubqueryのLIMITを本家と同じく置き換える。literalはその場で`limit_nonzero`に通し、他の式は`$nonzero`で包んで`query_limit`が計算する。以前は明示拒否していたEXISTSの小数のLIMITも、本家と同じく1行を読む。LIMIT / OFFSETを使わずsubqueryを使う構成（`CAP_EXPRESSION_SUBQUERY`）でもLIMITを計算し、どちらも使わない構成では打ち切りの処理を除く。
- **compound**: `compound_relation`は、最後の他の演算子より後のUNION ALLのarmを、残りのLIMITとOFFSETを渡して1つずつ実行し、LIMITに届けば止める。armが行を返さず、OFFSETが残っていれば、EXISTSと同じく結果列なしでarmの行を数えてOFFSETから引く（DISTINCTのarmは結果列が要るので普通に計算する）。armを足すごとに中間結果の100,000行の上限を確かめる。
- **サイズ**: mainからfull JS +35.4 KB（3.5%）、Wasm +26.5 KB（2.9%）、aot-crud JS +21.9 KB（4.7%）、Wasm +17.2 KB（4.0%）。Brotliでは最大8.4 KB（[記録](size-budget.md)）。このうち1回目のレビューの指摘の修正（集約・条件の順・subqueryのLIMITのaffinity）がfull JS 1.7 KB・Wasm 3.1 KB、aot-crud JS 0.5 KB・Wasm 1.5 KB。2回目の修正（部分索引の条件、HAVINGの項の移動、EXISTSのgroup、索引とWITHOUT ROWIDの表でgroupを止めないこと）はfull JS +4.1 KB・Wasm −2.2 KB（Brotli +0.6 KB・+1.0 KB）で、GROUP BYを持たないaot-crudはほぼ変わらない。3回目の修正（定数の伝播と点検索の走査の前の項）はfull JS +5.1 KB・Wasm +8.2 KB、aot-crud JS +5.1 KB・Wasm +4.7 KB（Brotli最大1.8 KB）。4回目の修正（TRUE / FALSEが名指す列、読まれた時にだけ計算する定数、INとBETWEEN）はfull JS +3.2 KB・Wasm +2.0 KB、aot-crud JS +3.3 KB・Wasm +1.7 KB（Brotli最大1.1 KB）。5回目の修正（INのlistとBETWEENの境界の集約、列を決める項の右の辺とBLOBの列の規則のTRUE / FALSE、`$fixed`の中を見ないsubqueryの判定、行を読まない左の項の判定の近道）はfull JS +0.3 KB・Wasm +0.2 KB、aot-crud JS +0.3 KB・Wasm −0.7 KB（Brotli最大0.2 KB）。AND / ORとWHEREの項（どのprofileにもある）がfull JSの約10 KBとaot-crudの大半、LIMIT / OFFSETの打ち切り・groupの打ち切り・UNION ALLの共有・WITHOUT ROWIDの主キーの順が残りの約10.7 KB。後者は`CAP_QUERY_LIMIT_OFFSET`と`CAP_EXPRESSION_SUBQUERY`のどちらもない構成では除き、aot-crudではJS 1.9 KB・Wasm 3.8 KBになる（除く前はJS 13 KB）。

## 残る差

結合の順による2文、EXISTSに移る集約、定数の伝播の範囲と、最後のエラーの文言のほかは、どれもSQLikeが本家より多く評価し、本家が答える文がSQLikeでエラーになる向き。

- 結合: 本家は項を外側のloopへ移し、結合の順を選び、LIMITで止める。SQLikeは組ごとに全ての項を試し、全ての組を作ってから切る。結合の順は計画で決まるので、本家だけがエラーにする文もある（`SELECT * FROM e JOIN g ON json(g.body)`で`e`が空のとき、本家は`g`を外側に回して失敗し、SQLikeは空を返す）。これは以前からの差。
- 平坦化されるFROMのsubquery・view・CTE（`SELECT * FROM (SELECT json(body) FROM g) LIMIT 1`）、2回以上参照する平坦化できるCTEのLIMIT 0、`MATERIALIZED`の指定（構文として未対応）。
- rowidと主キー以外のORDER BY（本家はsorterでLIMITの行だけを残す）、DISTINCT、window、GROUP BYのDESCのORDER BY。
- 索引を持つ表かWITHOUT ROWIDの表のGROUP BYは、LIMITやEXISTSでも全てのgroupの集約を計算する。本家は索引か主キーの順にgroupを読んで止まることがあり、その順はSQLikeの出力の順とも違う（S05の残る差）。
- 索引を持つ表、subqueryを持つWHERE（全ての項を試す。索引を使う本家は索引が持つ列だけを読む項を先に試し、部分索引の外の行は読まない。`CREATE INDEX pu ON p(u) WHERE k = 1 AND abs(n) > 0`の後の`SELECT id FROM p WHERE k = 1 AND abs(n) > 0`は、本家は索引の行を返し、SQLikeは索引の外の行の`abs(n)`で`integer overflow`になる）、索引が満たすrowidの項（`json(body) AND id < 2`）、外部結合のONの定数の偽の項。
- 定数の伝播: SQLikeは1つの表を読むSELECTでだけ行い、結合・UPDATE FROM・平坦化されるFROMのsubquery / view / CTEでは行わない。本家はそれらでも決まった項を走査の前に試すので、空の表を読む`SELECT * FROM e JOIN g WHERE e.c = 'x' AND json(e.c)`や`SELECT * FROM (SELECT * FROM e) WHERE c = 'x' AND json(c)`は本家だけが失敗する。行の列も読む項では、置き換えた列を本家は定数で、SQLikeは行の値で読むので、`c = '{}'`の行に`WHERE (json(c) IS NOT NULL OR n) AND c = 'x'`は本家が失敗し、SQLikeは空を返す（`c = 'x'`が前の項なら、その項を通る行の値は定数と同じ）。どれも以前からの差で、本家がエラーにする文をSQLikeが成功させる向き。
- INとBETWEEN: 左の項が行の列を読むIN（`x IN (1, abs(y))`）、定数でない値を持つ3つ以上の値のIN（`1 IN (1, 2, abs(y))`）、左の項が行の列を読む条件としてのBETWEEN（`x BETWEEN 9 AND abs(y)`）は全てを計算するので、索引を引かない本家が答える文がSQLikeでは失敗する。以前からの差。
- JSONのpath: 本家は`json_extract(x, '$[')`のような壊れたpathにNULLを返し、SQLikeは`bad JSON path`で失敗する。関数の差で以前からあるが、定数の伝播で走査の前に試す項になると、どの行も通らない文でも表れる。
- 外側の集約を持ち上げたsubquery、行値のsubquery operand（明示拒否）。`random()`の評価の回数は[乱数とPRAGMA](random-and-pragma.md)。
- 集約の構文解析での畳み込み: `0 AND (SELECT sum(t.v))`を本家は構文解析で0に畳み、集約のないSELECTとして行ごとに0を返す。SQLikeは集約のSELECTとして移る集約を計算する（失敗するか1行を返す）。以前からの差。
- EXISTSに移る外側の集約（`SELECT EXISTS (SELECT sum(abs(t.v))) FROM t`）は、EXISTSが結果列を読まないので計算しない。本家は計算して失敗しうる。以前からの差で、本家がエラーにする文をSQLikeが成功させる向き。
- HAVINGで落ちるgroupの集約はHAVINGの後に計算する。2つの集約が違うエラーになる文は、本家と違う文言で失敗しうる（どちらも失敗し、変更は戻る）。

## 測定

50,000行（5,000 group）の表で、各文を7回実行した中央値。単位はms。同じ版を測り直した差は±10%ほどある。

| 文 | JS main | JS 現在 | Wasm main | Wasm 現在 |
| --- | ---: | ---: | ---: | ---: |
| `SELECT k, sum(v), count(*) FROM t GROUP BY k HAVING count(*) > 5`（全てのgroupを残す） | 301 | 287 | 227 | 226 |
| `SELECT k, sum(v), max(v) FROM t GROUP BY k HAVING count(*) > 50`（全てのgroupを落とす） | 249 | 295 | 185 | 205 |
| `SELECT k, sum(v) FROM t GROUP BY k HAVING k < 100`（WHEREへ移る項） | 234 | 213 | 188 | 183 |
| `SELECT k, sum(v) FROM t GROUP BY k HAVING k < 100 AND count(*) > 5` | 229 | 186 | 169 | 160 |
| `SELECT k, sum(v), max(v) FROM t GROUP BY k` | 352 | 360 | 289 | 276 |
| `SELECT k, sum(v) FROM t GROUP BY k LIMIT 10` | 255 | 205 | 202 | 156 |
| `SELECT EXISTS (SELECT sum(v) FROM t GROUP BY k)` | 219 | 218 | 155 | 159 |
| `SELECT EXISTS (SELECT k FROM t GROUP BY k HAVING count(*) > 50)`（groupを残さない） | 225 | 256 | 155 | 162 |
| `SELECT id, v FROM t WHERE v > 10 AND k > 100` | 264 | 253 | 249 | 238 |
| `SELECT id, v FROM t WHERE v % 7 = 0 AND k % 3 = 1 OR id < 5` | 200 | 182 | 164 | 149 |
| `SELECT id, v + 1 FROM t LIMIT 10 OFFSET 40000` | 329 | 106 | 256 | 78 |
| `SELECT id, v + 1 FROM t ORDER BY id DESC LIMIT 10` | 356 | 103 | 271 | 70 |
| `SELECT v FROM t UNION ALL SELECT k FROM t LIMIT 10` | 99 | 0.5 | 75 | 0.1 |
| `SELECT count(*) FROM (SELECT v FROM t UNION ALL SELECT k FROM t)` | 196 | 182 | 118 | 106 |
| `UPDATE t SET v = v + 1 WHERE v > 50 AND k < 2500` | 315 | 234 | 229 | 187 |

遅くなるのは、HAVINGで落ちるgroupの集約を本家と同じく計算する文（全てのgroupを落とすとJS 19%・Wasm 11%）と、最初に残すgroupで止まるためにgroupをkeyの順に並べるEXISTS（groupを残さないとき、3回の平均でJS 13%・Wasm 5%）。HAVINGの項をWHEREへ移す文は、落ちるgroupを作らないので速くなる。HAVINGの前に全てのgroupの集約を計算した版は、全てのgroupを残す文でもJS 19%・Wasm 11%遅くなったので、落ちるgroupだけに絞り、失敗しない集約を除いた。結果列が読まない集約も計算するよう直した版では、上の文はどれも直す前の版と測り直しの幅に収まった。外側の行ごとに実行する集約のsubquery（2,000行、`SELECT sum((SELECT max(v) + 1 FROM t AS i WHERE i.id = o.id)) FROM t AS o`）はmainのJSと比べて+4%、`LIMIT ?`のscalar subqueryは-40%。

## 検証

[テスト](../../tests/sqlike-evaluation-order.test.ts)で本家と比べる。

- 6経路（SQLike JS / Wasm、AOT JS / Wasm、defined JS / Wasm）の16文: literalとsubqueryで決まるAND / OR、CASE WHEN・iif・FILTER・HAVING・NOT・IS [NOT] TRUE・likelyの中の条件、RETURNINGの値。
- 6経路の11文: 節の順の項、FROMを読まない項、相関subqueryの中の項、UPDATE / DELETEのWHERE、外部結合のONのliteral。
- 6経路の8文: 部分索引のWHEREが索引から外す行（`abs()`が溢れる値）と同じkeyの行のINSERT・UPDATE・DELETE。
- 6経路の8文: 定数の伝播で走査の前に試す項（索引を持つ表、`abs()`が溢れる値、前の回に置き換えた列を読む定数、CASEとcoalesceが読まない列の定数、点検索、scalar subqueryの中）。
- 6経路の28文: LIMIT・LIMIT 0・rowidの逆順のOFFSET・WITHOUT ROWIDの主キーの順、FROMのないOFFSET、scalar subqueryの暗黙のLIMIT 1と相関subquery・LIMIT 'x'・LIMIT 0・LIMIT '0'・LIMIT -1・式のLIMIT、UPDATEのSETのsubquery、GROUP BYのLIMITと集約のOFFSET、WHEREへ移るHAVINGの項（AS名・LIKE）、keyの順に読むEXISTSとそのORDER BYの集約、UNION ALLのLIMIT / OFFSETの共有と集約のarm、UNIONの後のUNION ALL、INSERT SELECTのLIMIT / OFFSET。
- JS / Wasmの14の場合を文ごとの成否と結果で比べる: 何も決めないliteral、走査の前に試す項（空の表を含む）、LIMIT / OFFSETの型と順（`datatype mismatch`、LIMIT 0のOFFSET、subqueryのLIMITとそのaffinity）、条件で後に回るsubqueryの辺（CASE WHEN・iif・FILTER）と値としてのwindowのFILTER、全てのgroupで計算する集約（AND / OR・CASE・coalesce・iif・HAVINGの中、OFFSETで飛ばすgroupの移る集約、keyの順のEXISTS）、本家が読む行のエラー（LIMIT 2、DESC、HAVINGの前の集約、UNION ALLのLIMIT 2、DISTINCTのarm）、subqueryを持つWHERE、WHEREへ移るHAVINGの項と移らない項（`-0`・`0x0`・FALSE・構文解析で0になる`0 AND x`と関数を持つので畳まれないもの、subquery、GROUP BYのない文、NOCASEの列とCOLLATE BINARY、相関、EXISTS、subqueryのGROUP BYの項、`"true"`という列、FULL JOINのUSINGの列）、EXISTSのgroupの順（ORDER BY・LIMIT / OFFSET・HAVING、DESCの索引とWITHOUT ROWIDのDESCの主キーでは止めない）、部分索引のUNIQUE検査（既存の行に作る索引、同じkeyの行の重複）、定数の伝播（`=`・`==`とIS、照合順序とCOLLATE、CAST・`upper()`・`likely()`の定数、affinityとBLOBの列、INTEGER PRIMARY KEYとrowid、前の回に置き換えた列を読む定数とlikely()の中のAND、点検索、LIMIT 0、scalar subquery、INSERT SELECT、行わないUPDATE / DELETE）、読まれた時にだけ計算する置き換えた列の定数（CASE・AND / OR・coalesce・iif・2つと3つの値のIN・BETWEEN、INSERT SELECT）と、行の列を読まない左の項のINとBETWEEN（値として、条件として、CHECK）、INのlistとBETWEENの境界の集約（結果列・HAVING・ORDER BY・GROUP BY・scalar subquery・LIMIT 0）、列を指すTRUE / FALSE（TEXTの左の項の右のBLOBの列、`=`・IS・`>=`と入れ子の比較、列を決める項の右の辺、外側の列）。SQLikeだけで、32列の定数の鎖（`coalesce`と`+`、`>`とBETWEENの項）を空の表と1行の表で試す。
- AOT JS / Wasmとdefinedの部分索引をSQLiteの画像に書き出し、本家の`PRAGMA integrity_check`が通り、索引の行が本家と同じであること。
- JS / Wasmで、LIMITを共有するUNION ALLが100,000行を超えれば`SQL result resource limit`で拒否し、100,000行までは返すこと。
- [query profile](../../tests/sqlike-query-profile.test.ts)のAOT・definedで、EXISTSの小数のLIMITが本家と同じく1行を読むこと。
- 両版の一致: 上の全ての文で本家Node（3.53.4）と公式SQLite WASM（3.54.1）が同じ結果になること。
- 調べた1,383文（[#23](https://github.com/mizchi/sqlike/issues/23)の例とレビューの指摘を含む）で、本家がエラーにする文をSQLikeが成功させるのは、上の結合の順による2文、EXISTSに移る外側の集約の4文と、定数の伝播を行わない結合・UPDATE FROM・平坦化されるsubquery / CTEと、行の列も読む項の14文だけ（どれもmainと同じ）。
