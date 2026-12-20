# DDLからのクエリ型推論（未リリース）

`describeCatalog(source, { types })`（`@mizchi/sqlike/compiler`）は、catalogのDDLと名前付きクエリから、各クエリのパラメータと結果列のstorage class・NULL可否・出所を返す。DBを開かず、行も読まない。content-mapperやVite d.tsが個別に型を推測していた処理を、DDLに対するtypecheckerとして切り出した。[利用方法](../describe-types.md)

## 構成

- MoonBit: `full/result_types.mbt`の`describe_program(request)`。`compiler`パッケージがJS / Wasm GCへexportする。schemaの読込とtriggerのprepareは`compile_program`と同じ`catalog_database`、文のprepareは`catalog_statement`を使う。generated engineへは公開APIに含めないため、AOT / baselineのコードは増えない。
- TS: `scripts/describe-catalog.ts`が入力を検査し、JSONを`src/describe-contract.ts`の型へ変換して`tsType` / `bindType` / `rowType` / `paramsType`を付ける。
- 名前の解決はengineのものをそのまま使う。型付きの環境は、`Binding`の値に型表への番号（`Integer(id)`）を入れた通常の`Evaluation`で、`find_context` / `resolve_context` / `using_row` / `using_pairs` / `star_columns` / `unqualified_binding` / `resolve_result_names` / `prepare_cte` / `set_cte`が実行時と同じ列を返す。式は各Expr variantごとに型を計算し、型を付けられない式は全型・NULL可にする（`catch`で健全側へ倒す）。

型はstorage classのbit集合（INTEGER 1、REAL 2、TEXT 4、BLOB 8、NULL 16）と出所（表・列・宣言型）で表す。

## 列の型

| 宣言 | `declared`（既定） | `sound` |
| --- | --- | --- |
| integer affinity（BOOLEANを除く） | I | I R T B |
| BOOLEAN | I | I R T B |
| DATE / TIMEを含むNUMERIC | I R T | I R T B |
| その他のNUMERIC | I R | I R T B |
| real affinity | R | R T B |
| text affinity | T | T B |
| BLOB | B | 全型 |
| 型なし | 全型 | 全型 |
| STRICT | その型（ANYは全型） | 同左 |

NOT NULLは`NOT NULL`、INTEGER PRIMARY KEY、STRICTまたはWITHOUT ROWIDの表のPRIMARY KEY列。rowid表の他のPRIMARY KEY列はNULLを許す（本家と同じ）。`a INTEGER PRIMARY KEY DESC`はrowidの別名ではなく、`PRIMARY KEY(a DESC)`は別名になる。

`declared`は整数演算の桁あふれを仮定せず、読むREALの値は有限とする。`sound`では整数の`+ - * /`がREALになりうる。無限大に出会いうる算術（`inf - inf`、`inf * 0`、`inf / inf`、REALの`sum` / `total` / `avg`）はNaNになり、本家はNULLを返すので、`sound`ではNULL可にする。REAL / TEXT / BLOBは無限大を読みうる（`'1e999'`）。`declared`はREALの算術が無限大へ桁あふれしないとも仮定するが、式に書いた無限大のリテラルは式のどこにあっても数える（`(1e999 + 0) * 0`、`total(CASE … THEN 1e999 ELSE -1e999 END)`はNULL可）。

### CHECK制約

本家はaffinityで変換した後の値でCHECKを評価し、偽の行だけを拒否する（NULLは通す）。INSERT / UPDATEごとに検査し、ALTER TABLE ADD COLUMNも既存の行を検査する（SQLikeは制約付きのADD COLUMNを拒否する）。`check_admits`は、列の各記憶クラス（NULLを含む）について、表の全CHECKを{真, 偽, NULL}の集合として3値論理で抽象評価し、どれかが必ず偽になるクラスを除く。読むのは`typeof(列)`とtext literalの比較（`=` / `==` / `IS` / `!=` / `<>` / `IS NOT` / `IN`）、`列 IS [NOT] NULL`、AND / OR / NOTだけで、それ以外の式は3値すべてを取りうるとする。`typeof()`の結果は照合順序を持たないので、literalとはBINARYで比べる（`'TEXT'`は一致しない。`COLLATE`付きのliteralは読まない）。列は表名で修飾してもよい。結果は上の表の型と交わる。`declared`で交わりが空（JSON列に`typeof(j) = 'text'`）なら、CHECKが`sound`の型から許すものを使う。NULLを除けばNOT NULLと同じ扱いで、INSERT / UPDATEのパラメータもNULLを許さない。`PRAGMA ignore_check_constraints`は本家にだけあり、使わずに書いたデータを仮定する。

### PRAGMA

catalogが読めるPRAGMAの結果列は、本家の`pragma.c`が埋める型にする。NULLになるのは`index_info` / `index_xinfo`の式とrowidのkeyの`name`、既定値のない列の`dflt_value`、親の主キーを暗黙に参照する外部キーの`to`、WITHOUT ROWIDの子の`foreign_key_check`の`rowid`だけ。`index_xinfo`の`coll`はrowidのkeyでも`BINARY`。

検査（`tests/sqlike-describe.test.ts`）では、遅延外部キーの違反をtransaction内に置き、15のPRAGMAを本家と6経路で実行して、値が型に入ること、NULL可の列が実際にNULLを返すこと、各経路の行が本家と一致することを確かめる。表を指定しない`foreign_key_check`だけは行の順序が違う（既存の差）。本家は表をschemaのhashの順（10表未満では作成の逆順、それ以上はbucketの数がallocatorに依存する）に、各表で行ごとに外部キーを定義の逆順に調べる。SQLikeは表を作成順に、外部キーごとに全行を調べる。

## 本家で確かめた規則

3.53.4 / 3.54.1の`sqlite3_column_table_name` / `origin_name` / `decltype`と値を[プローブ](#検証)で確かめ、推論規則にした。

- 出所は直接の列参照・括弧・scalar subqueryの1列目・view・CTE・FROMのsubqueryを通って伝わり、compoundは左端のarmを使う。単項`+`、COLLATE、CAST、関数では伝わらない。RIGHT JOINのUSING列は右の列、FULL JOINのUSING列は出所なし。rowidは表t・列はIPKの名前か`rowid`・宣言型INTEGER。`json_each` / `json_tree`は表名がその関数名で宣言型なし。`sqlite_schema`は表`sqlite_master`。
- 本家は宣言型を記述どおりに返すが、INT / INTEGER / REAL / TEXT / BLOB / ANYだけは大文字に正規化する。SQLikeはparser（`column_def`）で宣言型を大文字にして保持するため、`declared`は大文字で返す。テストは大文字に揃えて比べる。`PRAGMA table_info`の`type`も同じ理由で本家と大文字小文字が違う（既存の差）。
- FULL JOINのUSING列は両側の型の和集合で、どちらかがNULL可ならNULL可（片側だけの行はその側のkeyを読む）。
- 集約: `sum`はIならI、RならR、TならI|R、BならR。空入力・全NULLでNULL。`total`はR、`avg`はR|NULL、`min` / `max`は引数の型、`count`はI、`group_concat`はT|NULL、`json_group_*`はT。
- window: `row_number` / `rank` / `dense_rank` / `ntile`はI、`percent_rank` / `cume_dist`はR、`lag` / `lead`は値|既定値（既定値なしはNULL可）、`nth_value`は値|NULL。終端がPRECEDING、始端がFOLLOWING、EXCLUDEのframeは空になりうる。
- 関数: `x / 0`はNULL。`x % y`は`y`を整数にして0ならNULL（`7 % 0.5`）。`iif(c1, v1, c2, v2, …, [else])`は値の和集合で、elseがなければNULL可。`TRUE` / `FALSE`は同名の列があればその列の型。`substr(blob)`はB|NULL、`unhex`はB|NULL、日付関数はT|NULL、`julianday`はR|NULL、`unixepoch`はI|NULL（subsecでR）。`abs`はIならI、R / T / BならR。`ceil` / `floor` / `trunc`はTならI|R|NULL、BならNULL。`hex` / `quote` / `typeof` / `char` / `concat`はNULLにならない。
- scalar subqueryは、compoundでなく、LIMIT 0・OFFSET・HAVINGがなく、FROMなしでWHEREもないか、GROUP BYのない集約のときだけ必ず1行を返す。それ以外はNULL可。
- 再帰CTEは各列を空集合から始め、型表を書き換えて不動点まで（最大8回、超えたら全型）繰り返す。

## パラメータ

比較（`=`、`<`、`IS`、LIKE、IN、BETWEEN、CASEの基準式）の相手、INSERTのVALUES / SELECTの列（`*`を展開した位置で、compoundの全armについて）、UPDATEのSETの列の型を和集合で取る。UPDATE … FROMのSET / WHEREは対象表（別名の下）とFROMを結合したscopeで、FROMのONは対象表を含まないFROMのscopeで型付けする（本家もONから対象表を読めない）。INSERT SELECTの列の位置は、ONが結果列のAS名を読んでも変わらない。`IS`の相手とNULL可の列への書込み、INTEGER PRIMARY KEYへのINSERTはNULLを許す。LIMIT / OFFSETはI。文脈のないパラメータは全型・NULL可。同じ名前・番号のパラメータは一つにまとめる。`bindType`はIとRに`bigint | number`を許す（JSのnumberはREAL、bigintはINTEGERでbindされ、列・比較が変換する）。

## Vite pluginの生成型

`scripts/sqlike-vite-build.ts`は、d.tsを書くときに同じcatalogを`describeCatalog`へ渡し、クエリごとの`params`（`paramsType`）・`row`（`rowType`）・`names`・`object`を`SqlikeQueries`に出す。`execute` / `prepare` / `values` / `get`はクエリ名からこれらを引き、引数のないクエリだけ引数を省略できる。`object`は列を順に代入した結果の型で、同名の列は後の列の型になる。`rowObjects`（`src/aot-row-objects.ts`）も同じ順で代入し、`Object.fromEntries`で`__proto__`も自身のプロパティにする。記述できないクエリは`Value`のまま、`types: false`は以前の型なしのd.tsを出す。

`tests/sqlike-vite-types.test.ts`は、このページの検証と同じコーパス（`tests/compatibility/describe-corpus.ts`）をVite pluginでビルドし、生成したengineが空・宣言に従うデータ（`declared`）・敵対データ（`sound`）で返す全ての値と列名が、d.tsに書いた型に入ることを確かめる。d.tsの各行が`describeCatalog`の結果と一致することも見る。execute / connectionの両APIで、型の合う呼出しが通り、型の違う引数・引数の不足と過多・NULL可の列の非NULL扱い・未知のクエリと列が型エラーになることを`tsc`で確かめる。

## Drizzleのschemaとの差

`scripts/drizzle-schema-check.ts`の`compareDrizzleSchema`は、Drizzleの各table（`is(value, SQLiteTable)`の値）を`getTableConfig`で読み、列名を`CasingCache`の`getColumnCasing`で決める。tableごとに`SELECT * FROM t`、列ごとに`INSERT INTO t(c) VALUES (?)`を一つのcatalogにして`describeCatalog`へ渡す。読取りが`error`ならmissingTable。列はASCIIの大文字小文字を畳んだ名前で対応させ、対応しないDrizzle列はmissingColumn、残ったDDL列はextraColumn。型は列のclass（`columnType`）が読む記憶クラス、つまりDrizzleがその列に書き、その列のTSの型へ戻すものに、DDL列の`types`が入らなければ差にする。booleanにREALの1.0を読むと`true`になるが、Drizzleが書かない値なので差に含める。NULLは、Drizzleの`notNull`とDDL列の`nullable`（nullable）、Drizzleが書きうるNULLとINSERTのパラメータの`nullable`（notNull、INTEGER PRIMARY KEYと、INSERTできないview・生成列は除く）で比べる。SQLikeが読めないDDL（列の`ON CONFLICT`、`VARCHAR(10)`のような引数付きの型名など）は`describeCatalog`と同じく`SQL describe: …`で失敗する。

SQLikeの`sqliteBytes` / `sqliteInt64`は`adapters/drizzle-columns.ts`に置き、Drizzleが列に保持する`fromDriver`の関数で見分ける（`sqlikeColumnReads`）。npmの各entryはこのmoduleをchunkで共有するので、`@mizchi/sqlike/drizzle`の列を`@mizchi/sqlike/drizzle/compiler`で見分けられる（`tests/npm-packages.test.ts`）。それ以外の`customType`は`fromDriver`が任意なので型を検査しない。

`tests/drizzle-schema.test.ts`は、差の種類・文言・casing・view・独自列をgoldenで固定し、健全性を検査する。16種類のDrizzle列（標準15種と独自列1種）×9つの宣言型（INTEGER / REAL / TEXT / BLOB / NUMERIC / なし / BOOLEAN / DATETIME / JSON）とSTRICTの5型の表へ、NULLと敵対データの19値を全列に入れる。本家と6経路が同じ値を受理・拒否して同じ行を返すこと、本家・公式SQLite WASM・SQLike JS / Wasmの4 clientでDrizzleが列ごとに同じ結果を返すことを確かめる。そのうえで両モードについて、型の差がない列では、記述した型に入る値（`declared`は宣言に従う値、`sound`は全ての値）が列のTSの型に読めるか、安全でない整数のRangeError・JSON / BigIntとして読めない文字列のSyntaxErrorで拒否されることを見る。差が挙げる記憶クラスは実際にその列に入ることも確かめる。検査した値は`declared`で874、`sound`で464。

## 検証

`tests/sqlike-describe.test.ts`。

- 精度: 両モードの`rowType` / `paramsType` / パラメータ名・番号・`kind`と出所をgoldenで固定。
- 出所: 69文（列・view・CTE・subquery・compound・RIGHT / FULL JOINのUSING・json_each / json_tree・sqlite_schema・RETURNING）で、本家の`columns()`の名前・表・列・宣言型と一致。
- 健全性: 60の読取りと4つのRETURNINGを、空の表、宣言に従うデータ（`declared`）、全列に全storage class・int64の両端・数値らしい文字列・無限大を入れたデータ（`sound`）で実行し、本家とSQLikeの6経路（通常SQL・portable AOT・binary defined × JS / Wasm）が返す全ての値が記述した型に入ることを確かめる。本家がエラーにする文（`abs`の桁あふれ、JSONへのBLOB）は敵対データでだけ除く。宣言モードの記述を敵対データへ当てると184件の違反を検出することも確認した。
- `tests/npm-packages.test.ts`: tarballの`@mizchi/sqlike/compiler`から`describeCatalog`を呼ぶ。

### 見つかったengineの差

健全性の検査で、型推論とは別にSQLikeの値が本家と違う箇所を見つけて直した。

- `abs()`はTEXT / BLOBを`sqlite3_value_double`で読み、常にREALを返す。SQLikeは整数に見える文字列・BLOBでINTEGERを返し、`abs('-9223372036854775808')`は`integer overflow`になっていた。
- TEXT / BLOBをREALとして読むと負のゼロは符号を保つ（`CAST('-0' AS REAL)`、`'-0' * 1.0`、`abs('-0')`、`abs(-0.0)`は`-0.0`）。SQLikeは`+0.0`を返していた。`as_double`をatofと同じく符号付きにし、実数の算術は数値化する前の値を読む（`sqlite3VdbeRealValue`と同じ）。整数の算術・`CAST(... AS NUMERIC)`・`sum`の整数経路は変わらない。35種類の式×20値の700通りで本家と一致し、スカラーコーパスへ加えた。NULを含む文字列（`'-0' || char(0)`）が実数の0になる経路も符号を保つ。
- 単項マイナスは、REALのリテラル（単項`+`の下を含む）なら負のリテラルに畳み（`-0.0`、`-(+0.0)`は`-0.0`）、それ以外は`0 - x`で計算する（`sqlite3ExprCodeTarget`の`TK_UMINUS`）。SQLikeは実数の0の列で`-0.0`を返していた。

## 残り

- CHECK制約の絞り込みは`typeof()`と`IS [NOT] NULL`だけを読む。列どうしを組み合わせた推論（`CHECK(typeof(c) = 'real' OR typeof(a) = 'text')`と`typeof(a) = 'integer'`からcをREALに絞る）、`COLLATE`付きのliteral、範囲の比較は扱わない。
- SQLikeが拒否する文（主キーへの関数従属によるbare columnなど）は`error`になる。
