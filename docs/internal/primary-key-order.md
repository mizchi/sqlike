# WITHOUT ROWIDの主キーの向きと走査順

2026-12-20、未リリース。WITHOUT ROWIDの表を走査するSELECTは、主キーの列のcollationで昇順に並べ、DESCを無視していた。表の制約`PRIMARY KEY(a DESC, b)`のDESCはparserが捨てていた。列の制約`a INTEGER PRIMARY KEY DESC`のDESCは保持していたが、使うのは`foreign_key_check`とUPDATE FROMの走査だけだった。本家は表を主キーの索引の順に走査する。実装は[execute.mbt](../../packages/sqlike/src/full/execute.mbt)の`primary_directions` / `scan_rows`、[query.mbt](../../packages/sqlike/src/full/query.mbt)の表の行、[index_metadata.mbt](../../packages/sqlike/src/full/index_metadata.mbt)、[sqlite_import.mbt](../../packages/sqlike/src/full/sqlite_import.mbt)。

```sql
CREATE TABLE w(a, b, c, PRIMARY KEY(a DESC, b)) WITHOUT ROWID;
INSERT INTO w VALUES(2, 'x', 1), (1, 'y', 2), (3, 'x', 3), (2, 'a', 4);
SELECT c FROM w;
-- 本家・現在: 3 / 4 / 1 / 2
-- 以前:       2 / 4 / 1 / 3
```

## SQLiteの規則

本家Node（3.53.4）とNode 22・公式SQLite WASM（3.54.1）で同じ結果になることを確かめた。

- **索引の向き**（`parse.y` / `build.c`）: 列の制約`PRIMARY KEY DESC`と、表の制約`PRIMARY KEY(a DESC, b)`の各項のDESCが主キーの索引に入る。WITHOUT ROWIDの表はこの索引そのもので、走査・LIMIT / OFFSET・集約の入力・窓関数・結合・UNION ALL・scalar subquery・INSERT SELECTのrowidがこの順に従う。
- **INTEGER PRIMARY KEYとの違い**: 表の制約は`sortOrder`を渡さないため、rowid表の`a INTEGER, PRIMARY KEY(a DESC)`はrowidの別名のまま（索引を持たない）。WITHOUT ROWIDの表の単一INTEGERの表の制約は、DESCでも索引をUNIQUE制約の後に作る（`convertToWithoutRowidTable`）。列の制約`INTEGER PRIMARY KEY DESC`はrowidの別名にならず、索引を宣言の位置に作る。`PRIMARY KEY(a DESC, a)`は2項なので、INTEGERの1列でも索引を宣言の位置に作る。SQLikeの`integer_primary` / `primary_index_last`の規則は変えず、主キーの向きを決めるときだけ、宣言した項が1つでなければ索引を宣言の位置に作るとして扱う。
- **重複した索引**（`sqlite3CreateIndex`）: 同じ列・collationの索引を後から作ると、先の索引を残して種類だけを主キーにする。向きは比べない。列は重複した列を除く前の宣言のまま比べるので、`UNIQUE(a, a), PRIMARY KEY(a DESC, a)`は昇順、`UNIQUE(a), PRIMARY KEY(a DESC, a)`と`UNIQUE(a, a), PRIMARY KEY(a DESC)`はDESCになる。そのため`UNIQUE(a), PRIMARY KEY(a DESC)`や`a UNIQUE PRIMARY KEY DESC`の主キーの索引は昇順で、走査も昇順になる。主キーが先なら（`PRIMARY KEY(a DESC), UNIQUE(a)`）DESCのまま。WITHOUT ROWIDの単一INTEGERの表の制約は最後に作るので、同じ列のUNIQUEがあればどこに書いても昇順になる。
- **重複した列**: `PRIMARY KEY(a DESC, a)`は最初の項の向き（DESC）、`PRIMARY KEY(a, a DESC)`は昇順になる。
- **他の索引**: WITHOUT ROWIDの表の索引は、持たない主キーの列を後ろに足す。`CREATE INDEX`（`CREATE UNIQUE INDEX`も）は主キーの向きを写すので、`a TEXT PRIMARY KEY DESC`の表の`CREATE INDEX i ON t(b)`は`b`の昇順・`a`の降順で、`index_xinfo`の`a`の`desc`は1。CREATE TABLEのUNIQUE制約は主キーの索引より先に作るため向きを写さず昇順になり（`convertToWithoutRowidTable`の`bAscKeyBug`）、`desc`も0。
- **スキーマ形式**: ファイルのスキーマ形式（headerの44バイト目）が4より前（SQLite 3.3.0より前か、legacy file formatの指定で作ったファイル）では、主キーを含む全ての索引のDESCを無視して昇順に作る。
- **PRAGMA**: `index_list`の番号（`sqlite_autoindex_t_N`）は索引を作った順、`index_xinfo` / `index_info`は各列の`desc`を返す。

## SQLikeの対応

- **向きの読み戻し**: `primary_directions`が主キーの各列のDESCを返す。列の制約は`primary_desc`から読む。表の制約は、parserが捨てた向きを表のSQLから読み戻す。`table_primary_slot`と同じく文字を自分で走査し、AOTのbuildにlexer / parserを入れない。引用・文字列・コメントを飛ばし、最上位の`PRIMARY KEY (`の各項の名前（引用を外し、二重の引用符を1文字にする）とASC / DESCを読む。重複した列は最初の項の向きを使う。主キーの索引より先に、宣言した主キーと同じ列（重複した列を含む）のUNIQUE制約があれば（`primary_index_last`ならUNIQUE制約の全て、それ以外は`table_primary_slot`より前のもの）全て昇順にする。parserは宣言した主キーの列を`unique_keys`の最後に残している。rowidの別名は索引を持たないので、向きを読まない。
- **保存形式を変えない**: 向きをmodel・JSON画像・binaryのwireに足すと、DESCの主キーを持つ表の定義が変わり、binary定義のschemaIdも変わって既存の保存を開けなくなる。表のSQLはどの形式にも残るので、読み戻せば保存形式を変えずに済み、以前の画像・catalogもそのまま本家の順で読める。`primary_desc`の意味（列の制約のDESC）も変えていない。
- **走査**: SELECTの表の行（`query.mbt`）を`scan_rows`で並べるようにし、`foreign_key_check`・UPDATE FROMと同じ`primary_fields`の順（collationとDESC）にした。
- **PRAGMA**: 主キーの索引の`desc`を返す。WITHOUT ROWIDの表の索引の後ろの主キーの列は、`CREATE INDEX`の索引では主キーの向き、UNIQUE制約の索引では昇順で返す。以前は表のSQLに`desc`という文字列があるだけで（列名・既定値・CHECKの中でも）`unsupported implicit index metadata` / `unsupported primary index metadata direction`で拒否していた。主キーとUNIQUE制約の両方を持つ表は、`unique_indexes`と同じく`table_primary_slot`で主キーの位置を読み戻して番号を付ける。以前は主キーがINTEGER PRIMARY KEYでない限り拒否していた。
- **SQLite画像のimport**: WITHOUT ROWIDの表のB-treeの順と、rowid表の主キーの索引のrecordを、主キーの向きで照合する。`CREATE INDEX`の索引の後ろの主キーの列は主キーの向きで、UNIQUE制約の索引のものは昇順で照合する。以前はDESCの主キーを持つ表を含む本家のファイルを`unordered WITHOUT ROWID keys` / `index/table records disagree`で拒否していた。
- **スキーマ形式が4より前のファイル**: スキーマ形式4ならDESCになる索引（表の主キーの索引か`CREATE INDEX`の索引）があれば、`unsupported SQLite schema format: DESC keys before format 4`で拒否する。判定は宣言ではなく実際の向きで行うので、先に作るUNIQUE制約が主キーの索引になる表（`a TEXT UNIQUE, b, PRIMARY KEY(a DESC)`）は、どの形式でも本家が昇順に作るため受け付ける。SQLikeの表はDESCを表のSQLから読んで常に守り、スキーマ形式を画像に持たないため、importすると走査と`index_xinfo`が本家と違ってしまう。この変更の前は向きを読まなかったので、こうしたファイルのうち表の主キーがDESCのものを受け付けていた（`CREATE INDEX`のDESCは以前も拒否していた）。DESCの索引を持たないファイルと、rowidの別名の表の制約`PRIMARY KEY(a DESC)`は以前と同じく受け付ける。
- **サイズ**: mainからfull JS +3.9 KB（0.39%）、Wasm +5.9 KB（0.65%）、aot-crud JS +3.0 KB（0.65%）、Wasm +2.4 KB（0.56%）、Brotliでは最大0.9 KB（[記録](size-budget.md)）。約2.3 KB（JS）が表のSQLを読む走査で、WITHOUT ROWIDの表を読むSELECTが常に使うため`CAP_*` / `FEATURE_*`の定数では除去できない。この走査と`table_primary_slot`を1つの字句分割にまとめるとJSは0.5 KB減るがWasmが1.1 KB増え、`scan_rows`の比較を`compare_index_rows`を使わずに書くとJSが0.3 KB、Wasmが3.4 KB増えたため、別々の走査と既存の`compare_index_rows`を使う形にした。`CREATE INDEX`の後ろの列の向きとimportの照合を加えると、未圧縮のWasmがfull・definedで約3 KB、aotで4.3 KB増えた（Brotliでは0.2 KB以内）。索引のmetadataから`primary_directions`を呼ぶだけで約3 KB増え、書き方を変えても（`primary_fields`を使う形・番号で回す形）0.1 KBも変わらなかったため、関数の展開の判断による増加として受け入れた。

## 検証

[テスト](../../tests/sqlike-primary-key-order.test.ts)で本家と比べる。

- 6経路（SQLike JS / Wasm、AOT JS / Wasm、defined JS / Wasm）: 表の制約のDESC（先頭・2番目・両方、NOCASE、型の混ざった値）、INTEGERの表の制約とUNIQUE、列の制約の`INTEGER PRIMARY KEY DESC`、同じ列のUNIQUEが先・後、重複した列、引用・コメント・`desc` / `key`という列名・文字列の中の`primary key(a desc)`を持つ12の表とrowid表で、走査・WHERE・LIMIT / OFFSET・`group_concat` / `json_group_array`・非keyの列のORDER BYの同点・DISTINCT・NOCASEのmin / max・窓関数・結合・UNION ALL・scalar / FROM subquery・INSERT SELECTのrowidの62文を比べる。同じschemaで`index_list` / `index_xinfo` / `index_info`の49文も比べる。
- 主キーとUNIQUE制約の13の組み合わせ（列の制約・表の制約、どちらが先か、INTEGER、rowid表）で、走査と全ての索引のmetadataをJS / Wasmで比べる。
- 6経路で、`CREATE INDEX` / `CREATE UNIQUE INDEX`（collationの違う主キーの列、DESCの項を含む）とUNIQUE制約の索引の`index_list` / `index_xinfo` / `index_info`の24文を比べる。走査の62文には、重複した列を持つ主キーとUNIQUE制約の3つの表と、rowidの別名とUNIQUE制約の表を加えた（走査は計74文、metadataは計53文）。
- 本家が書いたSQLiteファイル（表の制約・列の制約のDESC、NOCASE、同じ列のUNIQUE、rowid表の主キーの索引、`b`の値が同じ行のある`CREATE INDEX` / `CREATE UNIQUE INDEX`とUNIQUE制約、重複した列の主キー、rowidの別名とUNIQUE制約）をJS / Wasmでimportし、走査と`index_xinfo`を比べ、論理画像を復元しても同じで、後の挿入も索引の順に入ること。
- スキーマ形式1のファイルで本家が全ての索引を昇順に作ることを確かめ、形式4ならDESCになる索引を持つ4つのファイルの拒否と、持たない2つのファイルのimportと走査をJS / Wasmで確かめる。
- 両版の一致: 上の全ての文で本家Node（3.53.4）と公式SQLite WASM（3.54.1）が同じ結果になること。
- [索引のmetadata](../../tests/sqlike-index-metadata.test.ts): 主キーとUNIQUE制約を持つ7つの表の番号を、通常SQLとAOTの4経路で本家と比べる（以前は拒否を確かめていた）。

## 残る差

- **索引で満たすORDER BY / GROUP BY**（[S05](../../TODO.md)）: 本家は主キーの索引の順を使える並べ替えを省く。`PRIMARY KEY(a DESC, b)`の`ORDER BY a`は索引を逆に読むので`a`の同点が`b`の降順に、`GROUP BY a`はgroupが索引の順（`a`の降順）に出る。SQLikeはORDER BYの同点を走査の順に、GROUP BYのgroupをkeyの昇順に並べる。昇順の主キーではどちらも本家と同じになる。UNIQUE制約の索引が結果の列を全て持つとき（covering index）にその索引を読む場合も、rowid表の主キーの索引を使うWHERE・covering indexも同じく残る。
- **UPDATE / DELETEの対象の順**（[TODO](../../TODO.md)）: 本家は対象の行を走査の順（rowid、WITHOUT ROWIDは主キーの索引の順）に書き、RETURNINGとtriggerもその順になる。SQLikeは行を保存した順（挿入の順）に書く。DESCに限らず、rowidの順に挿入しなかったrowid表でも違う。
- **主キーの重複した列**: `PRIMARY KEY(a, a)`はSQLikeでは2列目の位置を`table_info`の`pk`（本家は1）に残し、`index_list`の`origin`が`u`、`index_xinfo`が同じ列を2回返す。走査の順は本家と同じ。rowid表の`a INTEGER, PRIMARY KEY(a, a)`は本家では2項なのでrowidの別名にならないが、SQLikeは別名にする。本家のファイルのうち、WITHOUT ROWIDの表の`UNIQUE(a), PRIMARY KEY(a, a)`は`fragmented space count`で、rowid表の`PRIMARY KEY(a DESC, a)`は`index/table records disagree`でimportに失敗する（この変更の前から）。直すと表の定義と保存形式が変わるため、ここでは変えていない。
