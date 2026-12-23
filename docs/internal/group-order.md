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
- subqueryにORDER BYがあり、LIMITがない（`LIMIT -1`も、値が-1の`LIMIT 0xffffffffffffffff`もLIMITとして残す）。再帰CTEではない。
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

CTEは参照ごとに判定する。外側のORDER BYで読む参照は捨て、scalar subqueryのgroup_concatで読む参照は残す。SQLikeは、捨てうるORDER BYを持つCTEを、読むSELECTのどれかが捨てうるときに、ORDER BYのない形でも計算して別の名前で持ち、参照ごとに選ぶ。CTEを定義するSELECTのFROMだけが読み、そのSELECTが捨てるなら、ORDER BYのない形だけを計算する。本家は参照が読む形だけを計算するので、先に計算した形の実行時エラーは、その形を読む参照が出す。内側で同じ名前を束縛するCTE（再帰CTEの作業行を含む）は、外側の形を隠す。

SQLikeは、各SELECTのORDER BY・FROMの項数・window・集約・DISTINCT・結合の情報（`OrderJudge`）でFROMのsubqueryとviewの本体を判定し、展開する形なら判定した情報をそのSELECTへ渡す。

## 残る差

- **索引による順序**: 1つの表を読むSELECTは、本家と同じ索引を同じ向きに読み、索引で満たすGROUP BYのgroupは索引の順に出る（[索引で読む1つの表の行の順](index-order.md)）。JOINの順序と、計画しない形（ORの項・FROMのsubqueryなど）は[残る差](index-order.md#残る差)。
- **LIMITのあるsubqueryの展開**: 本家はORDER BYのないLIMIT付きsubqueryも外側へ展開しうる。`SELECT * FROM (SELECT * FROM (… ORDER BY id DESC) LIMIT 3) ORDER BY v`は、本家はvの小さい3行、SQLikeはid降順の3行を返す。どの行を残すかはSQLでは決まっていない。
- **WITH CTEの展開**: FROMの1項を読むCTE（`c AS (SELECT * FROM (… ORDER BY id DESC))`や、CTEを読む`d AS (SELECT id, v FROM c)`）を本家は外側へ展開し、中のORDER BYを外側で判定する。SQLikeはCTEを参照の前に計算するので、中のORDER BYを残す。`SELECT id FROM c ORDER BY id > 0`は、本家はidの昇順、SQLikeは降順を返す。FROMのsubqueryやviewの中からCTEを読む形は揃っている。
- **文で一度だけ計算するCTE**: INSERT / UPDATE / DELETEの式の中で文に一度だけ計算するCTE（[CTEの実体化](cte-materialization.md)）と、再帰CTEの本体のFROMのsubqueryは、ORDER BYを常に守る。
- **版の差**: scalar subqueryとEXISTSの中のcompoundで、3.54.1は最初のarmのFROMのsubqueryのORDER BYを残し（`SELECT EXISTS (SELECT id FROM (SELECT DISTINCT id FROM t ORDER BY abs(-9223372036854775808)) UNION SELECT 0)`は3.53.4が1、3.54.1がエラー）、後ろのarmのLIMIT付きsubqueryを読まないことがある。SQLikeは3.53.4に揃え、差分テストは両版が一致する文だけを使う。
- **GROUP BYの名前の解決**: `GROUP BY 1`・GROUP BYのAS名・`GROUP BY g COLLATE BINARY`の結果列`g`と集約の結果列のsubqueryは[group-resolution.md](group-resolution.md)で扱う。groupの順はここの規則に従う。

## 検証

[差分テスト](../../tests/sqlike-group-order.test.ts)は、GROUP BYの44文とFROMのsubquery・view・CTEの79文を、本家Nodeと動的SQL / AOT / binary定義の各JS / Wasmで比較する。GROUP BYはkeyの型・collation・式・複数項・HAVING・DISTINCT・LIMIT・scalar / IN subquery、ORDER BYの方向の受け継ぎ、groupの中の順、windowの各段、compoundのarmを含む。subqueryは外側のORDER BY・JOIN・WHERE、DISTINCT・compound・集約のsubquery、順序に依存する集約・window・count / min / max、view・CTEの参照ごとの判定、どの参照も読まないCTEの形のエラー、内側で同じ名前を束縛するCTE、展開の伝播と止まる形、compoundのarm・EXISTS、INSERT SELECTのrowid順を含む。本家が残すORDER BYの式のエラーが出る11文（LIMIT -1・`LIMIT 0xffffffffffffffff`・UPDATE FROM・group_concatで読むCTEを含む）も本家と比べ、同じ文で本家3.53.4と3.54.1（SQLite WASM）の一致も確認する。
