# 先頭WITHのUPDATEと行値SET（未リリース）

UPDATEの前に置くWITHと、`SET (a, b) = …`の複数列代入に対応した。動的SQL、JSON AOT、binary定義のJS / Wasmで同じ結果になる。

```sql
WITH latest AS (SELECT item_id, max(price) AS price FROM quotes GROUP BY item_id)
UPDATE items AS i
SET (price, checked) = (SELECT price, 1 FROM latest WHERE latest.item_id = i.id)
WHERE i.id IN (SELECT item_id FROM latest)
RETURNING id, price;
```

## 行値SET

- `(a, b) = (x, y)`は同じ幅のリストを列ごとの代入に展開する。値は従来の代入と同じく更新前の行から読む。任意機能は不要。
- `(a, b) = (SELECT …)`と`(a, b) = (VALUES …)`は一つのsubqueryの最初の行を使い、行がなければ各列をNULLにする。`rowValues`（requiredFeatures bit 1024）が必要。行に依存しないsubqueryは文で一度だけ評価する。相関subqueryは代入する列ごとに評価する。同じ行の列の間で書込は起きず、時刻もhostが文の前に固定するため結果は同じだが、費用は列数倍になる。
- UPDATE、UPDATE FROM、UPSERTの`DO UPDATE SET`、trigger本体で利用できる。同じ列への代入は後のものが勝つ。
- 幅の不一致は本家と同じ`N columns assigned M values`で、書込前に拒否する。`(a) = (SELECT 1, 2)`のように右辺が1列でない場合も含む。

予約Call`$row-column`へsubquery・列位置・幅を記録し、AST / binaryのvariantは追加しない。prepare時にsubqueryの幅を検査する。

## 先頭WITH

SQLiteはCTEを、その名前を書いたFROMの位置で、そのFROMの列scopeを使って解決する。CTE本体は更新対象の列や外側の列を参照でき、そのSELECTが評価されるたびに計算し直す。集約・DISTINCT・LIMIT・compoundを含むCTEも同じ。SQLikeはparse時に、文のCTEを名前で参照する各SELECTへ、依存するCTEの閉包と一緒に付け加える。通常のCTE解決、once評価、IN SELECT cacheはそのまま使う。

- 未使用のCTEは解決しない。存在しない表を読むCTEも、参照しなければエラーにならない。
- CTEの前方参照と、RECURSIVEを省略した再帰形のCTEを本家と同様に扱う。
- 重複名（`duplicate WITH table name: c`）と循環参照（`circular reference: c`）は本家と同じ文言で拒否する。循環が複数あるときは、本家がSELECTを辿る順（FROM、結果列、WHERE、ON、GROUP BY、HAVING、ORDER BY、LIMIT / OFFSET）で最初のものを報告する。以前はFROMを最後に調べ、別のCTEを名指すことがあった。
- CTEが更新対象と同じ名前の場合、UPDATEの対象は実表のまま、subqueryの同名参照はCTEを読む。
- 元のWITHは予約Call`$update-with`へ残し、一度だけ計算するCTEの判定に使う。名前で記録するため、AOT / binaryから復元した文でも同じ判定を行う。JSON AOTから復元した文は、SELECTごとに複製されたCTE本体をprepare時に名前で一つへ繋ぎ直す。catalogはquery part`cte`（再帰は`recursiveCte`）を記録し、AOTへSQL parserを含めない。CTEを除いたbaselineは`catalog capability disabled: query cte`で拒否する。

### 文で一度だけ計算するCTE

SQLiteは、平坦化できないCTEが文の中で2回以上展開される場合や、RETURNINGから届く場合に、文で一度だけ計算した結果を使う。その時点は書込の途中にありうる。SQLikeは、CTEを読むSELECTがすべてその開始時に計算する形なら同じ時点で一度だけ計算し、そうでない形で文が変更する表を読むものを`unsupported subquery: c may read a changed table and be computed once`で書込前に拒否する。WHEREと、UPDATE FROMのSET値は書込前に確定するため対象外。同じ列への後の代入で置き換わるSET式（評価されない）も、通常のUPDATEとUPSERTでは判定に含めない。CTE本体の中のWITHが定義する名前は、文のCTEとして扱わない。条件と残る差は[文で一度だけ計算するCTE](cte-materialization.md)にまとめた。以前は、変更される表を読み2回以上参照されるか再帰であるCTEを、SETとRETURNINGから一律に拒否していた。

入れ子のWITHが文のCTE名、またはCTE本体が読む名前を再定義する場合も拒否する。trigger本体のWITH（本家は構文エラー）と、trigger本体のUPDATE FROMは未対応のまま残す。CTEの列数不一致は両方で拒否するが、文言は本家の`table c has 1 values for 2 columns`と異なる。

## FROMのない対象alias

`UPDATE t AS d SET …`は`updateFrom`のまま、通常のUPDATEと同じ経路で行ごとに評価する。以前はUPDATE FROMの経路で全行のSET値を先に確定したため、自己参照するsubqueryの結果が本家と異なっていた。trigger本体でも利用できる。SETとWHEREはaliasだけで対象を参照し、RETURNINGは本家と同様に表名で参照する。

## 検証

[差分テスト](../../tests/sqlike-update-with.test.ts)は52例を本家Nodeと動的SQL / AOT / binary定義の各JS / Wasmで比較する。結果、`changes()`、全表の内容が対象。自己参照、trigger、外部キーcascade、UPSERT、UPDATE FROM、再帰CTE、文で一度だけ計算するCTE、整数overflow後のrollbackを含む。拒否側は、本家と同じ文言の15例と、本家が受理してSQLikeが明示拒否する例（計算時点を揃えられないCTE、入れ子WITHでの名前の再定義）を、triggerの有無で確認する。どちらも表が変わらないこと、catalog構築が失敗することを確かめる。[catalog選択とbaselineの拒否](../../tests/sqlike-update-with-profile.test.ts)では、parserなしのAOT / definedで実行し、bindの変更とCTEが読む表の変更が次の実行に反映されることを確認する。

