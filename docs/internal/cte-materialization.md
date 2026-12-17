# 文で一度だけ計算するCTE・FROM subquery・view

2026-12-17、未リリース。INSERT / UPDATE / DELETEの相関subqueryの中で、SQLite 3.53.4 / 3.54.1がCTE・FROM subquery・viewを文で一度だけ計算する場合に合わせた。以前は評価のたびに計算し直したため、本体が読む表を前の行の書込やtriggerが変えると値が本家と異なった。実装は[subquery_once.mbt](../../packages/sqlike/src/full/subquery_once.mbt)の`statement_once_plan`。catalogのIRと形式は変わらない。

```sql
-- 1行目の書込前に一度だけ計算する。各行は61, 62, 63（行ごとなら61, 113, 207）
UPDATE t SET b = (WITH c AS (SELECT sum(b) AS s FROM t)
                  SELECT x.s + t.a FROM c AS x, c AS y);
```

## SQLiteの規則

二つの版で同じ動作になることを、本家Node（3.53.4）とSQLite WASM（3.54.1）で確かめた。

- **平坦化されないFROM項**: 集約、GROUP BY / HAVING、DISTINCT、window、LIMIT / OFFSET、UNION ALL以外のcompound、FROMのないarm、再帰のいずれかを持つCTE・FROM subquery・view。その他は外側のSELECTへ展開され、参照ごとに行単位で読まれる。
- **一度だけ計算する条件**: 平坦化されず、外側の行を読まない項が、co-routineになれない場合。次のどれかに当たるとco-routineになれない。
  - CTEが2回以上展開される。RETURNINGは式を2回解決するため、RETURNINGから届くCTEも当たる。
  - そのFROMにRIGHT / FULL JOINがある。その項までに外部結合かCROSS JOINがある。それより前に平坦化されないsubqueryがある。
  - 同じviewを同じFROMで2回読む。
- **計算する時点**: 2回目以降の参照は、そのSELECTが始まるときに計算する。LIMIT 0やWHEREが偽の場合も同じ。最初の参照は、その項のloopを初めて開くときに計算する。FROM項を読まないWHEREの項が偽の場合、LIMIT 0の場合、外側のloopが空の場合は計算しない。
- co-routineは行ごとに計算する。平坦化されない項でも、単独で参照され上の位置条件に当たらなければ行ごと。

## SQLikeの対応

書込前に終わる式（UPDATE / DELETEのWHERE、UPDATE FROMのSET）は、どの時点で計算しても同じ値になるため対象外。残りの式について、計算する時点を本家と揃えられるものは一度だけ計算し、揃えられないものは書込前に拒否する。

- SELECTが同じCTEを2回以上FROMに書く場合は、そのSELECTが始まるときに計算して文の終わりまで保持する。
- RETURNINGから届く単独の参照は、FROM項がそのCTEだけで、LIMITが0以外の整数literalで、WHEREにFROMを読まない項がないとき、loopを開く時点とSELECTの開始が一致する。この場合もSELECTの開始時に計算する。
- 先頭WITHのCTEは、それを読むSELECTがすべて開始時に計算する形なら、文で一度だけ計算する。SELECTごとのCTE本体は一つを共有する。JSON AOTのcatalogは本体をSELECTごとに複製して復元するため、prepare時に名前で一つの本体へ繋ぎ直す。入れ子のWITHは文のCTE名を再定義できないため、名前で一意に決まる。
- 上の形以外で一度だけ計算される項のうち、文が変更する表を読むものを`unsupported subquery: X may read a changed table and be computed once`で拒否する。Xは名前で、FROM subqueryは`FROM subquery d`。変更される表は更新対象で、対象表にtriggerがあるか外部キー動作が起こりうる場合はすべての表。拒否は書込前で、表は変わらない。
- 判定はprepare時にも行い、AOT / binary定義のcatalog構築を失敗させる。実行時はその時点のschemaで再び判定する。

拒否する主な形は次のとおり。

- 単独の参照で、WHEREにFROMを読まない項（`WHERE t.a > 1`のように外側の列だけを読む項）がある。本家は条件が初めて真になった行で計算する。
- 2回目の参照が別のCTEを通じてだけ現れる。EXISTSの中にだけ現れる。
- 外部結合またはCROSS JOINの後、FROMのないsubqueryなど平坦化されない項の後に、平坦化されない項がある。
- 同じviewを同じFROMで2回読む。

CROSS JOINは結合としてJOINと同じだが、IRでは`right: Some(false)`として残す。どのreaderもRIGHT JOINとは扱わないため、以前のcatalogとの互換性は保たれる。

## 残る差

- 平坦化の可否は上の項目だけで判断する。SQLiteには外側の文に依存する制限がほかにもあり、それに当たる形では一度だけ計算するか行ごとかが本家と異なりうる。
- WHEREが外部結合を内部結合へ単純化する場合（`u LEFT JOIN d ON 1 WHERE d.s > 0`）、本家は行ごとに計算するが、SQLikeは外部結合として拒否する。
- `MATERIALIZED` / `NOT MATERIALIZED`の指定は構文エラーのまま。S04の残りで扱う。
- SELECT文は書込がないため対象外。

## 検証

[差分テスト](../../tests/sqlike-cte-materialization.test.ts)は、受理する45例を本家Nodeと通常SQL / AOT / binary定義の各JS / Wasmで比較する。結果、`changes()`、全表の内容が対象。UPDATE、DELETE、INSERT VALUES / SELECT、UPSERT、RETURNING、先頭WITH、再帰・compound・view・FROM subquery、CROSS JOINの位置、対象外の表を変えるtriggerを含む。拒否する21例は、本家が受理すること、表が変わらないこと、catalog構築が失敗することを確かめる。全66例で3.53.4と3.54.1の結果と最終状態が一致することも確かめる。
