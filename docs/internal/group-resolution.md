# GROUP BYの列番号・AS名・collation付きkeyと集約の結果列のsubquery（未リリース）

GROUP BYの列番号・AS名、WHERE / ON / HAVINGのAS名、collation付きのGROUP BY key、集約の結果列のsubquery、外側のSELECTへ移る集約、subqueryから読むAS名を、SQLite 3.53.4 / 3.54.1と同じ規則で解決する。以前のSQLikeはこれらを`unsupported SQL`や`no such column`で拒否していた。動的SQL、JSON AOT、binary定義のJS / Wasmで同じ結果になる。IRとcodecは変えていない。

```sql
SELECT g, count(*) FROM t GROUP BY 1;                       -- 1列目のgでまとめる
SELECT lower(g) AS k, count(*) FROM t GROUP BY k;           -- AS名
SELECT g, count(*) FROM t GROUP BY g COLLATE BINARY;        -- 結果列gはgroup key
SELECT v AS k FROM t WHERE k > 1;                           -- WHEREのAS名
SELECT v, (SELECT x FROM m WHERE m.id = t.v) FROM t GROUP BY v;
SELECT (SELECT sum(t.w)) FROM t;                            -- tの集約。1行を返す
SELECT v AS k FROM t WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k);
```

## 名前の解決

本家はSELECTの名前を`resolveSelectStep`で解決する。SQLikeは同じ規則で、各SELECTを実行・検証する前にGROUP BY・WHERE・ON・HAVINGの式を結果列のコピーへ置き換える（`resolve_result_names`）。置き換えはSELECTごとに一度だけ行う。コピーした整数を列番号として読み直さないためである。置き換えのために作ったFROMのscope（CTE・view・FROMのsubqueryの雛形）は置き換えた後の検証でも使い、作り直さない。viewが前のviewをAS名で読む連鎖でも、準備はviewの段数に比例する（以前は段ごとに倍になった）。

- **GROUP BYの列番号**: COLLATEを外した項が32bitに収まる整数（16進、単項の`+` / `-`、括弧を含む。`sqlite3ExprIsInteger`）なら、その番号の結果列のコピーにする。`*`は展開した列で数える。項の一番外のCOLLATEはコピーに付ける（`GROUP BY 1 COLLATE BINARY`）。`1.0`・`'1'`・`likely(1)`・`1 + 0`・`?`・`4294967297`は列番号ではなく定数で、全行が一つのgroupになる。
- **範囲外の番号**: 1〜65535の外は項を読んだ時点で、結果列の数を超えるものはGROUP BYの全項を解決した後で、`1st GROUP BY term out of range - should be between 1 and N`。結果列・HAVING・WHERE・ORDER BY・それより前のGROUP BYの項のエラーが先に出る。1〜65535の外の番号より後の項は解決しない（`GROUP BY 0, r`はwindowのAS名`r`より先に範囲外になる）。
- **AS名**: 修飾のない名前がそのSELECTのFROMのどの列（rowidを含む）にもなければ、明示したAS名（大文字小文字を区別しない。同名なら最初の列）の結果列のコピーにする。FROMの列が優先し、外側のSELECTの列よりはAS名が優先する。`t.k`のような修飾名はAS名に一致しない。WHERE・ON・GROUP BY・HAVINGのどこでも、式の中でも読む。結果列の中からは読まない（`no such column`）。`TRUE`・`FALSE`も名前として同じ順に読み、AS名にも列にもなければ真偽値になる（`sqlite3ExprIdToTrueFalse`。`SELECT 0 AS "true" WHERE true`は0行）。
- **エラー**: GROUP BYの項（列番号・AS名のコピーを含む）は順に解決し、window関数はその項で`misuse of window function row_number()`、未知の名前は`no such column`にする。集約関数は全項を解決した後で`aggregate functions are not allowed in the GROUP BY clause`にする（`resolveOrderGroupBy`。`GROUP BY count(*), 0`は範囲外が先）。WHERE・ON・GROUP BY・HAVINGがAS名でwindow関数を読めば`misuse of aliased window function r`。WHEREのAS名が集約関数を指す形は、本家の`misuse of aggregate: count()`に対してSQLikeは`misuse of aggregate function: count`で拒否する。
- **順序**: 本家と同じく結果列・HAVING・WHERE・ON・ORDER BY・GROUP BYの順に名前を解決し（本家はONをWHEREの後ろの項として解決する。以前のSQLikeはONを最初に検査していた）、集約の結果列の検査（bare column・代表行）はその後に行う。GROUP BYの項はその中で順に検査する（`GROUP BY nosuch, r`は`no such column: nosuch`、`GROUP BY r, nosuch`は`misuse of aliased window function r`）。`SELECT g AS k, count(*) FROM t GROUP BY t.k`は`no such column: t.k`になる。未対応の関数を読む形（`SELECT id, max(random()) FROM t`）は、以前の`bare column`でなく未対応関数のエラーで拒否する。

ORDER BYのAS名・列番号・式の中のAS名は以前から本家と同じく解決している（[window-order.md](window-order.md)）。ORDER BYの単独の名前は、COLLATEの下（`ORDER BY c COLLATE BINARY`）でも`TRUE` / `FALSE`（`ORDER BY true`）でも、FROMの列より先にAS名の結果列を読む。以前は集約するSELECTでこれを`bare column`で拒否し、`SELECT n AS "true" FROM f ORDER BY true`は列`"true"`で並べていた。LIMIT・OFFSETは囲むSELECTの列もAS名も読まない（`LIMIT (SELECT k)`は`no such column: k`、AS名`"true"`があっても`LIMIT (SELECT true)`は真偽値）。

## 集約の結果列

集約するSELECTの結果列・HAVING・ORDER BYは、GROUP BYの項と等しい式からなるか、単一MIN / MAXの一意な代表行（[aggregate-representative.md](aggregate-representative.md)）を読むときだけ受理する。項との比較は次の点で本家の`sqlite3ExprCompare`に近づけた。

- GROUP BYの項の一番外のCOLLATEは外して比べる。`GROUP BY g COLLATE BINARY`はgroupの全行でgが同じ値なので結果列`g`を受理し、`GROUP BY g COLLATE NOCASE`はNOCASEの列`g`のGROUP BYと同じく最初の行の値を返す。
- 列は解決した表で比べる。`SELECT t.g … GROUP BY g`と`SELECT g … GROUP BY t.g`は同じkeyになる。
- 外側のSELECTの列はgroupごとに一つの値なので、bare columnとして拒否しない（`(SELECT count(*) + t.v FROM m)`）。外側の列を名指す`TRUE` / `FALSE`も同じ。

### subquery

本家は集約の結果列のsubqueryに、groupの最初の行（MIN / MAXがあればその行）の列を渡す。その行のGROUP BYの列の値はgroupの値で、collation・affinityも列のまま使う（`m.x = t.g`はm.xのBINARY、`t.g = m.x`はgのNOCASEで比べる）。

SQLikeは、このSELECTのFROMの列のうちGROUP BYの項が名指す列（COLLATEの下の列を含む）だけを読めるscopeで、subqueryを検証する。通れば受理し、従来の集約と同じく各groupの最初の行で評価する。読めない列に触れるsubqueryは`unsupported SQL: subquery in aggregate output`で拒否する。MIN / MAXのあるSELECTは代表行の同点検査がsubqueryの読む列を見ないため、このSELECTの列を読まないsubqueryだけを受理する。結果列・HAVING・ORDER BYのscalar subquery・EXISTS・IN SELECTに同じ規則を使う。

- `GROUP BY true`は列`"true"`があればその列のkeyになり、`GROUP BY f."true"`と同じkeyとして比べる。
- RIGHT / FULL JOIN USINGの列は、修飾のない名前（両側を合わせた値）と修飾名（片側の値）が同じgroupの中で異なりうる。両方をGROUP BYに書いたときだけ、subqueryからどちらの名前でも読める。INNER / LEFT JOINでは同じ値なので、どちらか一方で足りる。
- ORDER BYは、FROMの列にない名前をそのORDER BYが名指すAS名の結果列として読む（`ORDER BY k + 1`、`ORDER BY (SELECT k)`）。本家はこれを結果の行の値として読むので、結果列がwindowを含まず、集約の結果列として受理できる式（GROUP BYの項・集約・代表行）なら受理する。集約の結果列を読むsubquery（`ORDER BY (SELECT c)`、`c`は`count(*)`）とMIN / MAXのあるSELECTのもの（`SELECT v AS k, max(w) … ORDER BY (SELECT k)`）も受理する。以前はこの二つを拒否していた。

### 外側の集約

本家は、集約関数の引数が読む列のうち最も内側のものが外側のSELECT Sの列で、その間のSELECTの列を読まなければ、その集約をSの集約にする（`sqlite3ReferencesSrcList`）。`SELECT (SELECT sum(t.w)) FROM t`は全行の合計の1行を返す。引数の中のsubqueryも、それが読む列を数える（`sum(t.w + (SELECT 0))`はtの集約）。`TRUE`・`FALSE`も列を名指せば数える（`sum(true)`）。subquery自身のFROMの列を読む引数（`sum(m.x + t.v)`）とwindow関数は移らない。以前のSQLikeはこれを行ごとに計算し、その後`unsupported SQL: outer aggregate in subquery`で拒否していた。

SQLikeは各SELECTの名前を解決するとき（`lift_outer_names`）、subqueryの中のこの形の集約を、Sのgroupごとに一度計算する内部の参照（`$outer`。Sまでの段数と番号を持つ）に置き換える。subqueryを評価すると、参照はSの行のscopeで集約を計算し、そのgroupの値を覚える。CTEの本体とcompoundのarmは段に数えない。参照の型・collation・affinity・JSON subtypeは元の集約をSのscopeで求めたものになる。

- **Sが集約になるか**: 本家はSが集約するかを結果列を解決した直後に決める。結果列のsubqueryに移る集約はSを集約にする（`SELECT (SELECT max(t.v) FROM m) FROM t`は1行）。HAVING・ORDER BYのsubqueryに移る集約は、Sが既に集約ならSのgroupで計算する（`HAVING (SELECT count(t.id)) > 1`、`ORDER BY (SELECT max(t.w))`）。集約するSELECTの結果列の検査（bare column・代表行）は、移った集約をSの集約として数える。単一のMIN / MAXが移った場合は代表行も選ぶ（`SELECT g, (SELECT max(t.v)) FROM t GROUP BY g`）。
- **置けない場所**: 本家は移った集約を置けない場所でコード生成時に失敗する。SQLikeは準備で同じ文言にする。WHERE・ON・集約しないSELECTのORDER BYのものは`misuse of aggregate: sum()`、GROUP BYのものは`aggregate functions are not allowed in the GROUP BY clause`、Sの集約の引数の中のもの（`sum((SELECT max(t.v)))`）は`misuse of aggregate: max()`、windowのあるSELECTに移るものは`misuse of aggregate: sum()`。
- **INSERT SELECT**: 移った集約のあるSELECTは、他の集約と同じく全行を読んでから行を挿入する。
- **trigger・view・DML**: NEW / OLDは段に数えない。viewやFROMのsubqueryの中の移る集約、UPDATE・DELETEの中のsubqueryのものも同じ規則で計算する。

### subqueryから読むAS名

本家は名前を内側の名前のscopeから順に探し、各SELECTでFROMの列を、続いてそのSELECTのAS名を見る（`lookupName`。AS名は結果列を解決した後のHAVING・WHERE・ON・ORDER BY・GROUP BYで読める）。WHERE・ON・GROUP BY・HAVINGのsubqueryの名前は、間のどのFROMにもなければ囲むSELECTのAS名になる（`WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k)`）。以前のSQLikeはこの名前を`unsupported SQL: result alias in subquery: k`で拒否していた（その前はさらに外のFROMの同名の列を読んでいた）。

SQLikeはこの名前を、結果列の式を置いた場所で読む参照（`$outer`の番号-1、HAVINGでは-2）に置き換える。参照は読まれた時に、Sの行のscopeで結果列のコピーを計算する。コピーのエラーは読んだ時にだけ出る（`abs(-9223372036854775807 - v) AS k`は、kを読む行で`integer overflow`）。collation・affinity・JSON subtypeは結果列のものを使う（`g AS k … WHERE k = m.x`はgのNOCASE）。subqueryの中でAS名の結果列を読む形も同じ参照になるので、AS名のコピーが持ち込むsubquery（`SELECT (SELECT (SELECT v) AS v WHERE v = 2) FROM t`）もその結果列の場所で解決する。

- **集約・window**: HAVINGのコピーはSのgroupの集約を計算する（`HAVING (SELECT c) > 1`、`c`は`count(*)`）。WHERE・ON・GROUP BYのsubqueryがAS名で集約を読めば`misuse of aggregate: count()`、windowを読めば`misuse of aliased window function r`（本家と同じ）。
- **LIMIT・OFFSET**: 以前どおり囲むSELECTのAS名を読まない（`no such column: k`）。

## 残る差

- **EXISTSの結果列**: 本家はEXISTSの結果列を計算しないので、そこに移る集約やAS名で読む集約が置けない場所でもエラーにならない（`WHERE EXISTS (SELECT sum(t.w))`、`WHERE EXISTS (SELECT c)`）。SQLikeは`unsupported SQL: outer aggregate in subquery`・`result alias in subquery: c`で拒否する。
- **FROMのsubquery・CTEが読むAS名**: 間にFROMのsubqueryやCTEを挟んで囲むSELECTのAS名を読む形（`EXISTS (SELECT 1 FROM (SELECT k AS z))`）は`result alias in subquery: k`で拒否する。`TRUE`・`FALSE`の名前だけは、本家と同じくそこからも囲むSELECTのAS名を読む（`SELECT 0 AS "true" WHERE (WITH c AS (SELECT true AS z) SELECT z FROM c) = 0`）。
- **CTEの本体・FROMのsubqueryの集約**: subqueryのCTEの本体やFROMのsubqueryにある、外側の列を読む集約（`SELECT (WITH c AS (SELECT sum(t.w) AS s) SELECT s FROM c) FROM t`、`SELECT (SELECT s FROM (SELECT sum(t.w) AS s)) FROM t`）を、本家はtの集約にする。SQLikeは移す前に本体を準備するので`outer aggregate in subquery`で拒否する。本体の中で閉じる集約は移す対象を探さないので、CTEを何段重ねても準備は段数に比例する。
- **subqueryのGROUP BYの集約**: subqueryのGROUP BYにあって外側のSELECTに移る集約（`SELECT (SELECT count(*) FROM m GROUP BY max(t.w)) FROM t`）を本家は受理する。SQLikeは`aggregate functions are not allowed in the GROUP BY clause`で拒否する。
- **AS名を読む集約の引数**: 移る集約の引数がAS名を読む形（`HAVING (SELECT sum(k) FROM m)`）は`outer aggregate in subquery`で拒否する。
- **引数の中のCTE・compound・json_each**: 外側の列を読む集約の引数に、CTE・compound・`json_each` / `json_tree`を持つsubqueryがあれば（`sum(t.w + (SELECT 0 UNION ALL SELECT 1))`）、読む列を数えずに`outer aggregate in subquery`で拒否する。
- **RIGHT / FULL JOIN USINGの片方の名前**: 片方の名前だけをGROUP BYに書いて、subqueryからもう一方の名前を読む形（`SELECT (SELECT k), count(*) FROM l FULL JOIN q USING(k) GROUP BY l.k`）は、両側を合わせた値と片側の値が同じgroupの中で異なりうるので、下のbare columnと同じく拒否する。
- **bare column**: GROUP BYの項と等しくない列（`SELECT g, count(*) FROM t GROUP BY lower(g)`、定数の`GROUP BY 'k'`、`*`）と、GROUP BYの列以外を読むsubqueryは、MIN / MAXの代表行がない限り従来どおり拒否する。本家はgroupの最初の行の値を返す。MIN / MAXがあるSELECTの、このSELECTの列を読むsubqueryも拒否する。移る集約と並ぶbare column（`SELECT v, (SELECT sum(t.w)) FROM t`）、HAVINGのsubqueryがAS名で読む式のbare column（`count(*) + v AS c … HAVING (SELECT c) > 1`）も同じ。
- **読まれない集約のエラー**: 本家は集約をgroupごとに確定するので、結果が読まない分岐の集約（`CASE WHEN 1 THEN 0 ELSE sum(v) END`、移る集約の`(SELECT sum(t.v))`も同じ）が`integer overflow`になれば失敗する。SQLikeも同じく全てのgroupで計算する（[本家が読まない行と式](evaluation-order.md)）。EXISTSに移る集約（`EXISTS (SELECT sum(t.v))`）だけは、EXISTSが結果列を読まないので計算しない。本家は、`0 AND`が構文解析で畳む辺と、WHEREへ移るHAVINGの定数の項が行を止める場合を除いて計算する。
- **入力順**: groupの最初の行は、索引・covering index・結合順による本家の入力順（[group-order.md](group-order.md#残る差)）に従う。SQLikeは表の順を使う。GROUP BYの列の値が同じgroupの中で異なりうる（NOCASE・RTRIM、`1`と`1.0`）とき、その差が結果列とsubqueryに見える。
- **AS名の引用**: `AS 'k'`はSQLikeのparserが`SQL syntax: expected identifier`で拒否する。
- **JSON subtype**: AS名がscalar subqueryの結果列を読む形（`SELECT (SELECT json('[1]')) AS k WHERE (SELECT json_array(k)) = '[[1]]'`）は、直接の形`json_array((SELECT json('[1]')))`と同じく本家3.53.4と3.54.1でsubtypeの扱いが異なるので、`unsupported JSON subtype propagation through scalar subquery or extrema`で拒否する。
- **エラー文言**: WHEREのAS名が集約関数を指す形（上記）と、行値を指す形（本家`row value misused`）の文言が異なる。AS名で読む結果列のsubqueryが移る集約を持つ形（`SELECT (SELECT sum(t.w)) AS s FROM t WHERE (SELECT s) > 0`、HAVINGも）は、本家の`misuse of aggregate: sum()`に対して`outer aggregate in subquery`で拒否する。UPDATE・DELETEのWHEREのsubqueryに移る集約は、本家の`misuse of aggregate`に対して`outer aggregate in subquery`で拒否する。

## 検査

[6経路の差分・両版の一致・エラーと拒否後の状態](../../tests/sqlike-group-resolution.test.ts)を検査する。
