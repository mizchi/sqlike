# CTEの名前解決とLIMIT / OFFSETの範囲

2026-12-17、未リリース。WITH句のCTE解決と、LIMIT / OFFSETで見える名前をSQLite 3.53.4 / 3.54.1に合わせた。parse時に処理するため、catalogのIRと形式は変わらず、AOT / definedのruntimeは追加の処理を持たない。実装は[cte.mbt](../../packages/sqlike/src/full/cte.mbt)の`resolve_with_clause`・`cte_recursion`と、[query.mbt](../../packages/sqlike/src/full/query.mbt)の`limit_scope`。

```sql
WITH c AS (SELECT * FROM e), e AS (SELECT 1 AS v) SELECT * FROM c;          -- 1
WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT * FROM c; -- 1, 2, 3
WITH b AS (SELECT * FROM b) SELECT 1;                                          -- 1
SELECT a, (SELECT x FROM u LIMIT a) FROM t;  -- no such column: a
```

## CTEの解決

- CTEの名前はWITH句のどこからでも見える。後に宣言したCTEを読むCTEは、読む側を後へ並べ替えて評価する。並べ替えが要らない場合は宣言順のまま。入れ子のWITHが同じ名前を定義した範囲では、その内側のCTEを指す。
- SQLiteは文が実際に辿るCTEだけを解決する。辿られないCTEはparse時にIRから外すため、その本体の誤り（循環、存在しない列、実行時のoverflow）は起きない。以前は全CTEを評価し、未使用CTEの誤りで失敗していた。
- 辿られるCTEの循環は、本体からの参照順に辿り、SQLiteと同じく再び入ったCTEの名前で`circular reference: X`を返す。参照順は本家の展開順で、compoundは最後のarmから最初へ（compoundのORDER BY / LIMITは最後のarmと一緒に）、各SELECTではFROMの項目（FROM subqueryとCTE本体はその位置で辿る）、結果列、WHERE、ON（本家はWHEREの後へ移す）、GROUP BY、HAVING、ORDER BY、LIMIT / OFFSETの順。非再帰CTEの自己参照（`WITH t AS (SELECT * FROM t)`）も同じ。以前は外側の同名表を読んでいた。
- 同じWITH句の重複名は未使用でも`duplicate WITH table name: X`。以前は後の定義を使っていた。

## 再帰CTE

本家と同じく、RECURSIVEの有無ではなく形で判断する。最後のcompound演算子がUNION / UNION ALLで、同じ演算子で続く末尾のarmが自身のFROMで自分を1回だけ読む場合に再帰とする。それより前のarmはseedで、INTERSECT等を含んでもよい。

- 再帰armのFROMで2回読むと`multiple references to recursive table: X`、再帰armの式内subqueryで読むと`multiple recursive references: X`。seed・再帰でない末尾arm・FROM subquery・INTERSECT / EXCEPTでの自己参照は`circular reference: X`。
- 以前はseedを最初のarmだけとし、他の全armを行ごとに評価していた。複数armのseedは資源上限で失敗し、UNIONとUNION ALLの混在や同じarmでの2回の参照は誤った値を返していた。
- ORDER BY付きの再帰CTE（優先度queue）は従来どおり明示拒否する。
- 本体のWITHは、seed・再帰arm・LIMIT / OFFSETのいずれからも見え、同名の表より優先する。再帰armのFROMで自身の名前が指すのは作業行で、本体のWITHが同じ名前を定義しても変わらない（seedからはそのWITHが見える。本家と同じ）。以前は再帰armとLIMIT / OFFSETから見えず、同名の表を読んで誤った値を返すか`no such table`になっていた。
- LIMIT、次にOFFSETをseedより先に計算する。LIMIT 0ならOFFSET・seed・本体のWITHを評価しない。本体のWITHのCTEは、LIMIT、次にOFFSETが読むものとそれが読むものだけをその前に評価し（LIMIT 0でseedだけが読むCTEのエラーは出ない）、残りをseedの前に評価する。どれも一度だけ評価する。

## LIMIT / OFFSET

SQLiteはLIMIT / OFFSETを列のない名前の範囲で解決する。そのSELECTの列も外側の行も見えず、`no such column`になる。subqueryは自身のFROMとCTEを読める。SQLiteはCTE本体を名前の現れた場所で解決するため、そのSELECTのWITHで外側の行を読むCTEをLIMIT / OFFSETのsubqueryが読むと、同じく`no such column`になる。SQLikeはそのSELECTのCTEのうちLIMIT / OFFSETから辿るものを、行のない範囲で再びprepareする。以前は外側の列を受理して行ごとに評価し、UPDATE / DELETEはそのまま書き込んでいた。また、そのSELECT自身のCTEはLIMIT / OFFSETのsubqueryから`no such table`だった。

## 残る差

- 再帰CTE本体のWITHが再帰CTE自身を読む形は、本家が`multiple recursive references: X`、SQLikeが`circular reference: X`で拒否する。どちらも実行前に失敗する。
- 外側のSELECTのWITHで定義し、その外側の行を読むCTEを、内側のSELECTのLIMIT / OFFSETのsubqueryが読む形は、SQLiteが`no such column`で拒否するがSQLikeは受理する。CTE本体を参照位置で解決し直すには、その本体を評価文脈に持たせる必要がある。
- SQLiteはCTE本体を参照ごとに解決するため、本体が外側の列を読むCTEは、参照位置から見える行で解決される。SQLikeはWITHの位置で解決する。同じ結果にならないのは、WITHの位置では見えない列を参照位置の外側のFROMが持つ場合に限る。

[6経路差分・両版の一致・誤りの文言・拒否時の非変更・catalog構築時の拒否](../../tests/sqlike-cte-resolution.test.ts)を用意した。
