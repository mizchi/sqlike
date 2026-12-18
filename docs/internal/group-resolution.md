# GROUP BYの列番号・AS名・collation付きkeyと集約の結果列のsubquery（未リリース）

GROUP BYの列番号・AS名、WHERE / ON / HAVINGのAS名、collation付きのGROUP BY key、集約の結果列のsubqueryを、SQLite 3.53.4 / 3.54.1と同じ規則で解決する。以前のSQLikeはこれらを`unsupported SQL`や`no such column`で拒否していた。動的SQL、JSON AOT、binary定義のJS / Wasmで同じ結果になる。IRとcodecは変えていない。

```sql
SELECT g, count(*) FROM t GROUP BY 1;                       -- 1列目のgでまとめる
SELECT lower(g) AS k, count(*) FROM t GROUP BY k;           -- AS名
SELECT g, count(*) FROM t GROUP BY g COLLATE BINARY;        -- 結果列gはgroup key
SELECT v AS k FROM t WHERE k > 1;                           -- WHEREのAS名
SELECT v, (SELECT x FROM m WHERE m.id = t.v) FROM t GROUP BY v;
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
- ORDER BYは、FROMの列にない名前をそのORDER BYが名指すAS名の結果列として読む（`ORDER BY k + 1`、`ORDER BY (SELECT k)`）。結果列がGROUP BYの項からなる式（集約・windowなし）なら受理する。集約の結果列を読むsubquery（`ORDER BY (SELECT c)`、`c`は`count(*)`）とMIN / MAXのあるSELECTのものは拒否する。

### 外側の集約

本家は、引数がそのsubqueryの列を読まず外側のSELECTの列だけを読む集約関数を、その外側のSELECTの集約にする（`sqlite3ReferencesSrcList`）。`SELECT (SELECT sum(t.w)) FROM t`は全行の合計の1行を返す。SQLikeは以前、これをsubqueryの1行の集約として行ごとに計算していた（値も行数も異なる）。現在はsubqueryの結果列・HAVING・ORDER BYにこの形の集約があれば`unsupported SQL: outer aggregate in subquery`で拒否する。引数の中のsubqueryも、それが読む列を数える（`sum(t.w + (SELECT 0))`は外側の集約）。`TRUE`・`FALSE`も列を名指せば数える（`sum(true)`）。判定ではsubqueryを、このSELECTの行を読めなくして一度検証し、失敗したときだけ外側の行も変えて検証する。中の集約の結果列の検査は通常の準備で済んでいるので、判定の検証では繰り返さない。入れ子の集約のsubqueryは段ごとに定数回の検証で済み、本家の入れ子の上限（5段ほど）までの準備はmainの3倍以内である。

## 残る差

- **subqueryから読むAS名**: 本家はWHERE・ON・GROUP BY・HAVINGのsubqueryの名前も、間のFROMにない場合は囲むSELECTのAS名へ解決する（`WHERE EXISTS (SELECT 1 FROM m WHERE m.id = k)`）。SQLikeはこの名前を`unsupported SQL: result alias in subquery: k`で拒否する。以前はさらに外のFROMの同名の列を読んでいた。
- **外側の集約**: 上のとおり明示拒否する。
- **AS名のコピーが持ち込むsubquery**: AS名の結果列がsubqueryで、WHEREなどがそのAS名を読む形（`SELECT (SELECT (SELECT v) AS v WHERE v = 2) FROM t`）は、コピーしたsubqueryの名前を置いた場所で解決し直すため、`result alias in subquery`で拒否する。本家は結果列で解決した名前のままコピーする。
- **ORDER BYのsubqueryと集約**: 上のとおり、集約の結果列やRIGHT / FULL JOIN USINGの片方の名前だけをkeyにした列を読むsubqueryは拒否する。
- **bare column**: GROUP BYの項と等しくない列（`SELECT g, count(*) FROM t GROUP BY lower(g)`、定数の`GROUP BY 'k'`、`*`）と、GROUP BYの列以外を読むsubqueryは、MIN / MAXの代表行がない限り従来どおり拒否する。本家はgroupの最初の行の値を返す。MIN / MAXがあるSELECTの、このSELECTの列を読むsubqueryも拒否する。
- **入力順**: groupの最初の行は、索引・covering index・結合順による本家の入力順（[group-order.md](group-order.md#残る差)）に従う。SQLikeは表の順を使う。GROUP BYの列の値が同じgroupの中で異なりうる（NOCASE・RTRIM、`1`と`1.0`）とき、その差が結果列とsubqueryに見える。
- **AS名の引用**: `AS 'k'`はSQLikeのparserが`SQL syntax: expected identifier`で拒否する。
- **エラー文言**: WHEREのAS名が集約関数を指す形（上記）と、行値を指す形（本家`row value misused`）の文言が異なる。

## 検査

[6経路の差分・両版の一致・エラーと拒否後の状態](../../tests/sqlike-group-resolution.test.ts)を検査する。
