# windowを使うSELECTの出力順（未リリース）

windowを使うSELECTの行を、SQLite 3.53.4 / 3.54.1と同じ順に返す。順序はwindowの値にも影響する（row_numberの同点、ROWS frame、lag / lead、LIMITで残る行）。以前のSQLikeは、ORDER BYがなければ入力順で返し、各windowを入力順から別々に計算していた。動的SQL、JSON AOT、binary定義のJS / Wasmで同じ結果になる。IRとcodecは変えていない（`EXCLUDE NO OTHERS`のframe種類の記録を除く。下記）。

```sql
-- 本家: 行はrow_number()の順。同順位はcount(*)のPARTITION BY gの順、その中は入力順
SELECT id, row_number() OVER (ORDER BY v), count(*) OVER (PARTITION BY g) FROM t;
```

## 本家の計算順

本家は`sqlite3WindowRewrite`でwindowを入れ子のsubqueryに分ける。

- 結果列、次にORDER BYの順に式を辿り、最初に現れたwindowと等しいwindowを最後の段でまとめて計算する。等しいとは、PARTITION BY・ORDER BY・frame（種類・両端・offset式・EXCLUDE）が同じこと（`sqlite3WindowCompare`）。FILTERと関数は比べない。列参照は解決後に比べるので、`t.v`と`v`は同じ。RIGHT / FULL JOINのUSING列の名前だけの参照は、どちらの表の列とも別の値。
- 残りのwindowは、最初のwindowのPARTITION BYとORDER BYで並べたsubqueryへ移し、subqueryでも同じ分け方を繰り返す。subqueryへ移すとき、同じ式のwindowは一つにまとめる。
- 本家の並べ替えは安定。行は最初のwindowの順に出て、その同順位は次の段のwindowの順、…、最後は入力順になる。各段のwindowは、そこまでの段が残した順で計算する。
- 比べる前に、順位関数のframeを固定値に置き換える（`sqlite3WindowUpdate`）。row_numberは`ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`、rank / dense_rankは`RANGE`の同じ範囲、percent_rankは`GROUPS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING`、cume_distは`GROUPS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING`、ntileは`ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING`、leadは`ROWS`の全範囲、lagは`ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`で、EXCLUDEは外す。集約とfirst_value / last_value / nth_valueは書いたframeのまま比べる。
- frameを書かないwindowは`RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`と等しい。`EXCLUDE NO OTHERS`はEXCLUDEなしとは別のwindowになる。

SQLikeの`compute_windows`は同じ段を作り、深い段から順に、その段のPARTITION BY・ORDER BYで行を安定に並べ替えてから、その段のwindowを計算する。partitionは並べ替え後の連続した行になる。最初の段の並びがSELECTの行の順になり、ORDER BYはその順の上で安定に並べ替える。以前のcatalogが持つ`RowNumber`は、`row_number() OVER (ORDER BY …)`として同じ段に入れる。

`EXCLUDE NO OTHERS`は、これまでEXCLUDEなしと同じframe種類で記録していた。本家と同じくwindowを区別するため、`rows exclude no others`のように記録する。EXCLUDEは未リリースなので、公開済みのreaderに影響しない。EXCLUDEを知らないreaderは、他のEXCLUDEと同じくload時に拒否する。

## ORDER BYが結果列を指す項

本家は、ORDER BYの項が次のどれかなら、その項を結果列の式のコピーに置き換える（`resolveOrderGroupBy`）。

1. 結果列のAS名か、`*`が展開する列の名前（COLLATEを外して比べ、結果列の順で最初の一致）
2. 列番号（単項の`+` / `-`を含む、32bitに収まる整数。`*`は展開後の列で数える）
3. 結果列と同じ式（最後の一致）

コピーのwindowは最初の段に入れず、subqueryで計算する。最初の段のwindowのコピーは、同点の並びが違うため値が変わりうる。

- DISTINCTがなければ、行はコピーの値で並び、その結果列もコピーの値を表示する（本家はsort keyから読み戻す）。
- DISTINCTがあれば、並びも表示も結果列の値。コピーのwindowは段の構成には残る。
- ORDER BYの式の中のAS名（`ORDER BY -r`）もコピーになる。表示は変わらない。式の中では、FROMの列が同じ名前のAS名より優先する（`lookupName`）。

SQLikeは、コピーのwindowを`"$order:"`付きの名前で別に保持し、行ごとにコピーの値を計算する。

PARTITION BY・ORDER BY・frameにsubqueryを含むwindowは、同じ式で書いても他のどのwindowとも等しくない（`sqlite3ExprCompare`）。本家はそれぞれを別の段で計算し、結果列・ORDER BYの項・コピーはそれぞれ自分のwindowを読む。間に別の並びの段があると、同じ式でも値が変わる。SQLikeは、このwindowに出現ごとの番号をframe種類の`"\u{1}"`の後に付けて区別し、コピーは常に`"$order:"`付きで別に計算する。以前は同じ式のwindowが一つの値を共有し、`row_number() OVER (ORDER BY (SELECT 1))`を間に別のwindowを挟んで2回書くと、後のwindowが前の値を返していた（本家mainも同じ）。

### 同時に直したORDER BYの不一致

windowを使わないSELECTにも関係する。

- ORDER BYの式の中で、AS名がFROMの列より優先していた（`SELECT b AS a … ORDER BY a + 0`は本家ではt.aで並ぶ）。AS名ではない結果列名（`ORDER BY "a+1"`）は、項全体でも式の中でもその列を指さず、本家と同じく`no such column`になる。
- `ORDER BY +2`を定数として扱い、並べ替えていなかった。`ORDER BY -1`も本家は範囲外として拒否する。
- 範囲外の列番号は、本家と同じ`1st ORDER BY term out of range - should be between 1 and 2`で、行がなくてもprepare時に拒否する。以前は`ORDER BY position out of range`で、行がなければ成功していた。32bitを超える整数は本家と同じく定数。
- AS名が重複すると、ORDER BYのcollationを求めるところで`no such column`になっていた。最初の一致を使う。

## 残る差

本家のplannerの判断に依存する次の順序は、まだ揃えていない。

- **GROUP BYの出力順**: 本家はgroupをkeyの順に返す（GROUP BYの並べ替え、または索引の順）。SQLikeは最初に現れた順。GROUP BYの結果に対するwindowでは、同点の並びもこれに従う。
- **FROMのsubquery・CTE・viewのORDER BY**: LIMITがなく、外側にORDER BYかJOINがあり、外側が順序に依存する集約を使わない場合、本家はsubqueryのORDER BYを捨てる。SQLikeは守るため、外側のORDER BYの同点の順と、そのORDER BYが指すwindow列の値（本家はコピーを作らない）が異なる。windowを使わなくても起こる。
- **実体化したsubquery**: 本家が一時表へ書き出す形（2回以上参照するCTEなど）では、ORDER BYが指すwindow列は並びも表示も結果列の値になる。SQLikeはコピーを使う。`AS MATERIALIZED`の構文はSQLikeが受理しない。
- **索引と結合順**: 本家は索引でwindowやGROUP BYの並べ替えを省くことがあり、逆順の走査では同点がrowidの降順になる。WHEREの索引走査・covering index・JOINの順序でも入力順が変わる。SQLikeは表の順（rowid / 主キー）を入力順にする。

## 検証

[差分テスト](../../tests/sqlike-window-order.test.ts)は、71文を本家Nodeと動的SQL / AOT / binary定義の各JS / Wasmで比較する。ORDER BYのない複数window（PARTITION BY・ORDER BY・frameの組合せ、等しいwindowの別表記・FILTER・named window・EXCLUDE・`EXCLUDE NO OTHERS`・NOCASE / BINARYのpartition・FULL JOIN USING）、LIMIT / OFFSET、WHERE、DISTINCT、FROM subquery・scalar subquery・view、ORDER BYの同点、ORDER BYだけのwindow、AS名・列番号・同じ式・`+2`・`*`・`*`の列名・重複項によるコピー、DISTINCTとの組合せ、式の中のAS名と列の優先、同じ式で書いたsubquery付きwindowの区別、外側の行で同じ列になる修飾・非修飾のsubqueryによるORDER BY、INSERT SELECTのrowid順とRETURNINGを含む。同じ71文で本家3.53.4と3.54.1（SQLite WASM）の一致も確認する。結果列の`(SELECT x FROM s)`とORDER BYの`(SELECT t.x FROM s)`を区別する5文も別の表で6経路と比べる。範囲外の列番号は8例の文言を両版と比べ、32bitを超える整数が定数になることも確かめる。[MoonBitのテスト](../../packages/sqlike/src/full/window_order_wbtest.mbt)では、以前のcatalogの`RowNumber`がwindowと同じ行・順を返すことを確認する。

開発時には、ランダムなwindow SELECT（1〜4個のwindow、15関数、PARTITION BY / ORDER BY / frame、DISTINCT・WHERE・LIMIT・subquery）を本家3.53.4と比べた。列・列番号・windowによるORDER BYを含む基本の形を5 seed×1,500件、AS名・列番号・同じ式・式の中のAS名・`*`・INSERT SELECTのORDER BYを加えた形を5 seed×1,500件で、すべて一致した。
