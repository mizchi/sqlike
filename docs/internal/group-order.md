# GROUP BYとFROM subqueryのORDER BYによる出力順（未リリース）

GROUP BYのgroupの順と、FROMのsubquery・view・CTEのORDER BYの扱いを、索引のない形でSQLite 3.53.4 / 3.54.1と揃える。以前のSQLikeはgroupを最初に現れた順で返し、FROMのsubqueryのORDER BYを常に守っていた。順序は、外側のORDER BYの同点、LIMITで残る行、group_concat等の集約値、windowの値、INSERT SELECTのrowidにも影響する。動的SQL、JSON AOT、binary定義のJS / Wasmで同じ結果になる。IRとcodecは変えていない。

```sql
-- 本家: groupはgの順（NOCASE）。ORDER BYが1項なのでgは降順に並び、同じcount(*)の中もgの降順
SELECT g, count(*) FROM t GROUP BY g ORDER BY count(*) DESC;
-- 本家: 外側のORDER BYがあるのでsubqueryのORDER BY id DESCを捨て、同じvの中はrowidの順
SELECT id, v FROM (SELECT id, v FROM t ORDER BY id DESC) ORDER BY v;
```

## GROUP BYのgroupの順

本家は行をGROUP BYのkeyで並べ替え（sorter）、続く同じkeyの行を一つのgroupとして読む。

- keyは各項のcollationで昇順に比べる。値の順はNULL < 数値 < 文字列 < BLOBで、整数値のREALはINTEGERと等しい。groupの中の行は入力順のまま（group_concatの順）。
- groupを並べるORDER BYの項数がGROUP BYの項数と同じなら、各keyは同じ位置の項のDESCを受け継ぐ。項の式は比べない（`GROUP BY g ORDER BY count(*) DESC`でもgは降順）。NULLS FIRST / LASTは受け継がない。ORDER BYはそのgroupの順の上で安定に並べ替える。
- windowを使うSELECTでは、GROUP BYはwindowの最も深い段のsubqueryにあり、そのsubqueryのORDER BY（その段のPARTITION BYを昇順で、続いてORDER BYの項）が上の規則のORDER BYになる。`OVER ()`のように空なら昇順。
- compoundのarmは、compoundのORDER BYのコピーを持つ（`multiSelectOrderBy`）。UNION ALL以外の演算子の下のarmでは、コピーの後に項が指さない結果列が昇順で続く。arm k（k ≥ 1、ops[k-1]で繋がる）は、ops[j]（j ≥ max(k-1, 0)）にUNION ALL以外があれば延ばしたコピーを持つ。ORDER BYのないcompoundのarmは、延ばしたもの以外コピーを持たない。
- EXISTSはgroupの数だけを読むので並べ替えない。

SQLikeは従来どおりkeyをhashでまとめ、各groupの最初の行のkey値で、HAVINGの前に安定に並べ替える。windowがあれば、`compute_windows`と同じ段の分け方（`window_levels`）で最も深い段の並びを求める。compoundは各armへコピーのDESCを渡す。

## FROMのsubquery・view・CTEのORDER BY

本家は`sqlite3Select`の始めに、FROMの各項について次をすべて満たすとsubqueryのORDER BYを捨てる。viewとCTEの参照もFROMのsubqueryとして扱う。

- subqueryが集約でない（GROUP BYも集約関数もない。compoundなら最後のarm）。集約のsubqueryは判定の前に飛ばすので、ORDER BYもそのエラーも残る。
- subqueryにORDER BYがあり、LIMITがない（`LIMIT -1`もLIMITとして残す）。再帰CTEではない。
- 外側のSELECTにORDER BYがあるか、FROMの項が2つ以上ある。compoundのarmはORDER BYのコピーで判定する。UNION ALL以外の演算子の下のarm（上と同じ条件）は、compoundにORDER BYがなくてもORDER BYがあるとして判定する。
- 外側にwindowがない（windowの書き換えが`SF_OrderByReqd`を付ける）。
- 外側の集約がcount() / min() / max()だけ（DISTINCT・FILTER付きを含む）。sum / avg / total / group_concat / json_group_array等はORDER BYを残す。
- 外側がUPDATE FROMのFROMではない。

捨てたORDER BYは評価しないので、その式のエラー（`abs(-9223372036854775808)`等）も出ない。名前・列番号の解決のエラーはprepare時に出る。DISTINCTのsubqueryは最初に現れた順、compoundは連結の順（UNION等は全列の順）になる。

次の平坦化（`flattenSubquery`）も、判定する外側のSELECTを変える。ORDER BYを判定した後のsubqueryが、compound・DISTINCT・集約・window・LIMIT / OFFSETのない、FROMが1項のSELECTで、外側にwindowもRIGHT / FULL JOINもなく、DISTINCTの外側でLEFT JOINの右にもなく、ORDER BYを持つなら外側にORDER BYも集約もない場合、本家はsubqueryを外側へ展開する。そのFROMの項は外側のSELECTの項として判定され、subqueryのORDER BYは外側へ移る。何段でも同じ。

```sql
-- 本家: 中のsubqueryを外側へ展開し、ORDER BY vの下でORDER BY id DESCを捨てる
SELECT * FROM (SELECT * FROM (SELECT id, v FROM t ORDER BY id DESC)) ORDER BY v;
CREATE VIEW vb AS SELECT * FROM va;  -- vaはORDER BY id DESCのview
SELECT * FROM vb ORDER BY v;          -- 同じく捨てる
```

EXISTSは自分のORDER BYを無視し（`IgnorableOrderby`）、展開したsubqueryのORDER BYを外側へ移さず捨てる（`SF_NoopOrderBy`）。EXISTSの中のcompoundのarmも同じ。展開できないsubquery（DISTINCT等）のORDER BYは、FROMが1項なら残る。

CTEは参照ごとに判定する。外側のORDER BYで読む参照は捨て、scalar subqueryのgroup_concatで読む参照は残す。SQLikeは、捨てうるORDER BYを持つCTEを、読むSELECTのどれかが捨てうるときに、ORDER BYのない形でも計算して別の名前で持ち、参照ごとに選ぶ。

SQLikeは、各SELECTのORDER BY・FROMの項数・window・集約・DISTINCT・結合の情報（`OrderJudge`）でFROMのsubqueryとviewの本体を判定し、展開する形なら判定した情報をそのSELECTへ渡す。

## 残る差

- **索引による順序**: 本家は索引でGROUP BYの並べ替えを省くことがあり、逆順の走査では同じgroupの行がrowidの降順になる。WHEREの索引走査・covering index・JOINの順序でも入力順が変わる。SQLikeは表の順（rowid / 主キー）を入力順にする。
- **LIMITのあるsubqueryの展開**: 本家はORDER BYのないLIMIT付きsubqueryも外側へ展開しうる。`SELECT * FROM (SELECT * FROM (… ORDER BY id DESC) LIMIT 3) ORDER BY v`は、本家はvの小さい3行、SQLikeはid降順の3行を返す。どの行を残すかはSQLでは決まっていない。
- **WITH CTEの展開**: CTEを読むCTE（`d AS (SELECT id, v FROM c)`）を本家は外側へ展開し、cのORDER BYを外側で判定する。SQLikeはdを先に計算するので、cのORDER BYを残す。FROMのsubqueryやviewから読むCTEは揃っている。
- **CTEのORDER BYのエラー**: SQLikeはCTEをORDER BYのある形でも先に計算するので、どの参照もORDER BYを捨てるときも、その式の実行時エラーが出る（本家は成功する）。
- **文で一度だけ計算するCTE**: INSERT / UPDATE / DELETEの式の中で文に一度だけ計算するCTE（[CTEの実体化](cte-materialization.md)）と、再帰CTEの本体のFROMのsubqueryは、ORDER BYを常に守る。
- **明示拒否**: `GROUP BY 1`・`GROUP BY`のAS名・`GROUP BY g COLLATE BINARY`の結果列`g`、集約の結果列のsubqueryは、以前から`unsupported SQL`で拒否する。

## 検証

[差分テスト](../../tests/sqlike-group-order.test.ts)は、GROUP BYの44文とFROMのsubquery・view・CTEの71文を、本家Nodeと動的SQL / AOT / binary定義の各JS / Wasmで比較する。GROUP BYはkeyの型・collation・式・複数項・HAVING・DISTINCT・LIMIT・scalar / IN subquery、ORDER BYの方向の受け継ぎ、groupの中の順、windowの各段、compoundのarmを含む。subqueryは外側のORDER BY・JOIN・WHERE、DISTINCT・compound・集約のsubquery、順序に依存する集約・window・count / min / max、view・CTEの参照ごとの判定、展開の伝播と止まる形、compoundのarm・EXISTS、INSERT SELECTのrowid順を含む。本家が残すORDER BYの式のエラーが出る9文（LIMIT -1・UPDATE FROMを含む）も本家と比べ、同じ文で本家3.53.4と3.54.1（SQLite WASM）の一致も確認する。
