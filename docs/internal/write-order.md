# UPDATE / DELETEの対象の順

2026-12-21、未リリース。SQLikeはUPDATE / DELETEの対象を、行を保存した順（挿入の順。`INSERT OR REPLACE`で置き換えた行は末尾）に書いていた。本家は走査の順（rowid、WITHOUT ROWIDは主キーの索引のcollation・DESCの順）に書き、RETURNINGの行・triggerの実行・外部キーのaction・行ごとのUNIQUEとNOT NULLの検査がその順になる。外部キーのactionも、子の表と外部キーを本家と違う順に回り、子の行を保存した順に書いていた。実装は[execute.mbt](../../packages/sqlike/src/full/execute.mbt)の`scan_order` / `write_targets`、[update.mbt](../../packages/sqlike/src/full/update.mbt)の`update_order_seen`、[data.mbt](../../packages/sqlike/src/full/data.mbt)のDELETE、[foreign_key.mbt](../../packages/sqlike/src/full/foreign_key.mbt)の`foreign_children` / `foreign_actions`、[value.mbt](../../packages/sqlike/src/full/value.mbt)の`text_compare`。

```sql
CREATE TABLE t(id INTEGER PRIMARY KEY, k UNIQUE);
INSERT INTO t VALUES(2, 1), (1, 2);
UPDATE t SET k = k + 1;
-- 本家・現在: 成功（rowid 1の行が3になってから、rowid 2の行が2になる）
-- 以前:       UNIQUE constraint failed: t.k（rowid 2の行を先に2にした）
UPDATE t SET k = k + 10 RETURNING id;
-- 本家・現在: 1 / 2
-- 以前:       2 / 1
```

## SQLiteの規則

本家Node（3.53.4）と公式SQLite WASM（3.54.1）で同じ結果になることを確かめた。

- **2段階の書き込み**（`update.c` / `delete.c`）: triggerかRETURNING（triggerとして実装される）か外部キーがあるとき、またはrowidか主キーを変えるときなど、本家はWHEREを全ての行で評価してから書く。対象はrowidのRowSet（WITHOUT ROWIDは主キーの一時索引）に集めるので、WHEREをどの索引で満たしても、書く順はrowidの順か主キーの索引の順（collation・DESC）になる。
- **1段階の書き込み**: それ以外では走査しながら書く。全体の走査なら同じくrowid / 主キーの順で、WHEREを満たす索引の列を変えない文はその索引の順になる。違いが見えるのは、一時的なUNIQUEの衝突と、どの行の失敗を報告するかだけになる。
- **外部キーのaction**（`fkey.c`）: 親の行ごとに、`sqlite3FkReferences`の順（最後にparseした外部キーが先）にactionを実行する。表はschemaのrecordの逆順、同じ表の外部キーは`fkid`の順（最後に宣言したものが先）になる。各actionは子の表への文で、子は外部キーを持つので必ず2段階で書く。合う行を走査の順に集めてから1行ずつ読み直し、前のactionが消した行は飛ばす。親のAFTER triggerはその後に実行する。
- **失敗**: 文は最初に失敗した行の文言で失敗し、文の変更は戻る。

## SQLikeの対応

- **走査の順**: `scan_order`が対象をrowidか`primary_fields`の順（collation・DESC）に並べる。行を走査の順に挿入した表ならすでに並んでいるので、隣り合う行を一度ずつ比べるだけで並べない。keyは一意なので安定な並べ替えは要らず、`sort_by`を使う（`stable_sort_by`は未圧縮のJS・Wasmが約3 KB大きく、行の乱れた表での速さは変わらなかった）。
- **UPDATE**: WHEREを全ての行で評価してから書くのは以前と同じ。順が見える文（`update_order_seen`）は走査の順に書く。RETURNING、trigger、外部キーのaction、文の衝突の指定、SETのsubquery（前の行が書いた値を読む）、SETのRAISE（triggerの本体で`RAISE(IGNORE)`は走査の順で最初に届いた行でtriggerの残りを止め、それまでに書いた行を残す）、変わりうるUNIQUEのkey（代入する列を含むUNIQUE・主キーの索引、生成列、式の索引、部分索引、rowid）のいずれかがある文がそれにあたる。
- **順が見えない文**: 上のどれもないUPDATEと、RETURNING・trigger・外部キーのactionのないDELETEは、保存した順に書く（`write_targets`）。行を保存した順と違う順に読み書きすると、並べる費用より大きく遅くなるため（下の測定）。各行の結果は他の行によらないので、違いは失敗の文言だけになる。ある行が失敗したら、まだ書いていない行のうち走査の順でその行より前のものを走査の順に書き、そこで失敗すればその文言を、しなければ元の行の文言を返す。どちらでも文は失敗し、変更は戻る。DELETEが失敗するのは外部キー（RESTRICT・NO ACTION）だけで、文言はどの行でも同じ。
- **外部キーのaction**: `foreign_children`が子の表をschemaのrecordの逆順（`store_schema_hash`の`records`。ALTER TABLE・DROP・RENAMEの後の読み直しも反映する）に並べ、各表の外部キーを宣言の逆順に回る。合う行を先に集め、`scan_order`で並べ、1行ずつ`reread_target_row`で読み直し、消えた行は飛ばす。以前は子の表を作った順、外部キーを宣言の順に回り、子の行を保存した順に、読み直さずに書いていた。
- **TEXTの比較**: 並べる比較の大半はTEXTの比較で、`compare_value`は比べるたびに両方の文字列をUTF-8に符号化していた。`text_compare`は符号化せずに同じ順を返す。最初に違うcode unitまでは両方が同じ列に符号化され、そこでsurrogate pairの外のcode unitはcode pointそのもので、UTF-8はcode pointの順を保つ。最初に違う位置のcode unitかその直前のcode unit、または一方が他方の先頭と一致するときにその最後のcode unitがsurrogateであるときだけ、以前と同じく符号化して比べる（対にならないsurrogateの扱いを変えないため。wasm-gcで中断するのも以前と同じ）。BINARYとRTRIMに使い、NOCASEは以前のまま。WHERE・索引の探索・UNIQUEの検査・WITHOUT ROWIDの表を読むSELECTの並べ替えも同じ比較を使う（半分の行のDELETEは、JSではWHEREの比較の分だけmainより速くなった）。
- **サイズ**: mainからfull JS +3.4 KB（0.34%）、Wasm +6.0 KB（0.66%）、aot-crud JS +3.5 KB（0.75%）、Wasm +3.0 KB（0.71%）。どのprofileでもJSは約3.4 KB、Wasmは2.3〜7.2 KB増え、Brotliでは最大2.2 KB（[記録](size-budget.md)）。fullの内訳は、保存した順に書く処理がJS 1.8 KB・Wasm 1.2 KB、`text_compare`がJS 0.6 KB・Wasm 3.0 KB、残り（走査の順と外部キーのactionの順）がJS 1.0 KB・Wasm 1.8 KB。`stable_sort_by`をやめて約3 KB、走査の順と保存した順の2つの書き込みのループを1つにしてWasmを3.2 KB減らした。`text_compare`は範囲を検査しない読み出しにしてもWasmが変わらず、closureを使わない書き方では0.5 KB増えた。UPDATE / DELETEはどのprofileにもあり、順が見えるかは文と表で決まるため、`CAP_*` / `FEATURE_*`の定数では除去できない。

## 測定

50,000行の表で、各文を7回実行した中央値（`UPDATE … SET v = v + 1`、DELETEは半分の行）。順が見える文は、保存した順が走査の順と違う表で並べる分だけ遅くなる。

| 表と文 | JS main | JS 現在 | Wasm main | Wasm 現在 |
| --- | ---: | ---: | ---: | ---: |
| rowid表（rowidの順に挿入）のUPDATE | 306 | 329 | 188 | 177 |
| rowid表（1%を`INSERT OR REPLACE`で置き換え）のUPDATE | 320 | 301 | 173 | 193 |
| rowid表（rowidの順でなく挿入）のUPDATE | 280 | 303 | 185 | 174 |
| 同・AFTER UPDATE triggerあり | 910 | 1,045 | 565 | 617 |
| rowid表の全行のDELETE | 194 | 213 | 94 | 94 |
| WITHOUT ROWID（keyの順に挿入）のUPDATE | 656 | 693 | 401 | 394 |
| WITHOUT ROWID（1%を置き換え）のUPDATE | 663 | 704 | 386 | 388 |
| WITHOUT ROWID（keyの順でなく挿入）のUPDATE | 659 | 684 | 394 | 390 |
| 同・RETURNINGあり | 941 | 1,211 | 631 | 783 |
| 同・半分の行のDELETE | 406 | 338 | 210 | 213 |

単位はms。同じ版を測り直した差は±10%ほどある。triggerとRETURNINGの行は`sort_by`にした後にmainと続けて測り直した値。順が見えない文はmainと同じで、順が見える文だけが、行が走査の順に並んでいない表で遅くなる（triggerありでJS 15%・Wasm 9%、WITHOUT ROWIDのRETURNINGありでJS 29%・Wasm 24%）。全ての文を走査の順に書いた版では、順が見えない文も同じ表でJS 34〜38%・Wasm 29〜46%遅くなった。rowid表では並べる費用はほぼなく（JSで、並べた結果を捨てて保存した順に書くとmainと同じだった）、行を保存した順と違う順に読み書きする費用だった。TEXTを比べるたびに符号化していた間は、全ての文を走査の順に書くとkeyの順でないWITHOUT ROWIDの表のUPDATEが680 msから2,414 msになった。

## 検証

[テスト](../../tests/sqlike-write-order.test.ts)で本家と比べる。

- 6経路（SQLike JS / Wasm、AOT JS / Wasm、defined JS / Wasm）の26文: rowidの順に挿入しなかったrowid表、`INSERT OR REPLACE`で置き換えた行、NOCASEとDESCの主キーを持つWITHOUT ROWIDの表、TEXTの主キーで、索引で満たすWHERE・IN・範囲・OR・IN SELECTのRETURNING、rowidを変えるUPDATE、UPDATE FROM、trigger本体のUPDATE / DELETE、後の対象を消すtrigger、DELETE RETURNINGとtriggerの記録を比べる。
- 6経路の7文: 2つの外部キー（CASCADE・SET NULL）を持つ子、索引を持つ子、DESCの主キーを持つWITHOUT ROWIDの子、自分を参照する木で、親のDELETE / UPDATEのRETURNINGと子のtriggerの記録を比べる。
- JS / Wasmの7つの場合: 行ごとのUNIQUEの検査（成功する文・REPLACEの後・rowidを変えて失敗する文と`changes()`）、最初に失敗する行の文言（NOT NULL、UNIQUEとNOT NULL、順が見えない文でのNOT NULL・`integer overflow`・`malformed JSON`、NOCASEとDESCの主キー）、生成列・式の索引・部分索引・SETのsubqueryを通して順が見える文、ADD COLUMN・DROP・RENAMEの後の外部キーの順、後の対象を変える・消すtrigger、triggerの本体のSETの`RAISE(IGNORE)`と`RAISE(ABORT, …)`を、文ごとの成否と結果で比べる。
- 両版の一致: 上の全ての文で本家Node（3.53.4）と公式SQLite WASM（3.54.1）が同じ結果になること。
- [text_compareのテスト](../../packages/sqlike/src/full/text_compare_wbtest.mbt): 空文字列・NUL・結合文字・CJK・U+07FF / 0800 / D7FF / E000 / FFFF / 10000 / 10FFFF・絵文字を含む29の文字列の全ての組で、`text_compare`の符号がUTF-8のbyte列の比較と同じになること（JS / wasm-gc）。
- この変更の前のmainでは、両版の一致を除く8つの比較の全てが失敗する。

## 残る差

- **1段階の書き込みの索引の順**: triggerもRETURNINGも外部キーもない文で、WHEREを満たす索引の列を変えないとき、本家はその索引の順に書く。SQLikeは走査の順か保存した順に書くので、一時的なUNIQUEの衝突とどの行の失敗を報告するかが違うことがある。本家の索引の選択はSELECTについて再現した（[索引で読む1つの表の行の順](index-order.md)）が、UPDATE / DELETEの対象にはまだ使っていない。

  ```sql
  CREATE TABLE u(id INTEGER PRIMARY KEY, g, k UNIQUE);
  CREATE INDEX ug ON u(g);
  INSERT INTO u VALUES(1, 2, 1), (2, 1, 2);
  UPDATE u SET k = k + 1 WHERE g > 0;
  -- 本家: 成功（ugの順にrowid 2、1と書く）
  -- SQLike: UNIQUE constraint failed: u.k
  ```

- **CHECKの文言**（[S09](../../TODO.md)）: 名前のないCHECKの失敗を本家は式で（`CHECK constraint failed: b >= 0`）、SQLikeは表の名前で報告する。どの行で失敗するかは本家と同じ。
- **`UPDATE OR …`**: SQLikeはUPDATEの衝突の指定を構文として受け付けない（以前から）。
- **NOCASEの比較**: 以前と同じく比べるたびに`identifier`で変換する。
