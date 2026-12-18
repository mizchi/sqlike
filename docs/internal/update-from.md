# UPDATE FROM（未リリース）

`updateFrom`を任意機能として追加した。別表・集計結果を使う一括更新を、動的SQL、JSON AOT、バイナリ事前定義のJS / Wasmで実行できる。

```sql
UPDATE inventory
SET quantity = inventory.quantity - daily.amount
FROM (SELECT item_id, sum(quantity) AS amount FROM sales GROUP BY item_id) AS daily
WHERE inventory.item_id = daily.item_id
RETURNING item_id, quantity;
```

catalogを渡す`buildSqlikeRuntime()`は必要機能を自動選択する。手動で選ぶ場合は以下の構成を使う。JSON・trigger・外部キー等を使うschemaには、それぞれの機能も必要となる。

```ts
import { defineSqlike, updateFrom } from '../../src/sqlike-features.ts';
import { buildSqlikeRuntime } from '../../scripts/build-sqlike-runtime.ts';

await buildSqlikeRuntime(
  defineSqlike({ mode: 'defined', features: [updateFrom] }),
  { outDir: 'generated/update-from' },
);
```

## 対応範囲と適用規則

- RHSの通常表・view・FROM subquery・集約結果、対応済みJOINとUSING / NATURALを利用できる。RIGHT / FULL等は既存の機能選択に従う。
- 更新対象の`AS` aliasと、別のaliasを使う自己結合に対応する。FROMのない`UPDATE t AS dst …`も同じ任意機能で扱い、通常のUPDATEと同じく行ごとに評価する（下のSET値の先行確定はFROMがある場合だけ）。
- WHEREとSETは対象表・RHSを参照できる。RHS内部のJOIN ONやFROM subqueryには対象表を公開しない。RETURNINGは更新対象の列を使い、RHS・対象alias・`TABLE.*`は拒否する。
- 一致した全対象行のSET値を、実際の書き込みより前に確定する。自己結合や、AFTER triggerでRHSを書き換える場合も途中の値を後続行へ混入させない。
- trigger、UNIQUE / CHECK / STRICT、FK検査・CASCADE、RETURNINGは通常UPDATEと同じ行書き込み処理を使う。文途中の失敗は対象表とtriggerの副作用を巻き戻す。
- 書き込み時は元の物理キーで対象を探し直す。WITHOUT ROWIDでは元の主キーを使い、先行triggerによる主キー変更・削除・同じキーの再挿入を本家と照合する。
- 同じ列への複数SETは全式を評価して最後の値を採用する。採用されない式のoverflowも握りつぶさない。

[SQLiteの仕様](https://www.sqlite.org/lang_update.html#update_from)では、一つの対象行に複数の元行が一致すると任意の一行を選ぶ。SQLikeは代表行を一意に確定できない入力として、**値が同じでも、最初の書き込み前に文全体を拒否する**。これは対応範囲の制限であり、複数一致の代表値をSQLiteと一致したものとして扱わない。元表のUNIQUEキーで結ぶか、GROUP BY等で一つに集約してから渡す。

## AOTと実行費用

既存Update ASTのpredicateに予約Call `$update-from`とSelectionを記録し、AST / wireのfield・variantは増やさない。requiredFeatures bit **2048**を使う。無効runtimeはIRも検査して初期化時に拒否し、旧binary readerも未知のbitを拒否する。AOT / binaryへSQL parserを追加しない。

prepared planは列位置・affinity・対象layout・元Selection・探索条件を保持する。結合行・SET値・bind・Storeは保持しない。SQL prepared / AOTはmetadataを再利用し、実行ごとに現在の元行とbindで計算する。restore・clone・schema変更後の再準備も検査する。

単一の物理元表について、rowid / INTEGER PRIMARY KEYと対象列の等値条件を確認できれば、元表のrowid順cacheを二分探索する。他の条件も元のWHEREで再評価する。その他はRHSを実体化し、[列の等値条件があればhashで候補を絞り](#一般結合のhash探索)、なければ対象行との全組み合わせを走査する。WHEREを評価する組み合わせは文あたり100万回まで。hashで除いた組み合わせは数えない。既存の中間結果10万行等の上限も適用する。

追加保持量は対象行の参照、実体化したRHS、hashの候補表、更新待ち行のSET値に比例する。単純なrowid探索ではRHS全行のenvironment生成を避ける。一般の二次索引結合・未対応SET式の列位置化は今後の最適化候補。上限内の全入力について、一定時間・低メモリでの実行を保証するものではない。

### 列slotによる評価

単一の物理元表をrowid / INTEGER PRIMARY KEYで一意に探す経路へ、対象・sourceの列とrowidを直接読むdescriptorを追加した。探索key、完全なWHERE、SETの基本式をprepareし、既存の`updateFromLookup`で実行する。CASE等の汎用式が必要になった時点だけ、同じ列layoutからEnvironmentを作る。実列の`rowid`が隠しrowidをshadowする場合も区別する。

一部の一致条件を満たすだけでWHEREを省略せず、SET値は引き続き全対象行について書き込み前に確定する。sourceのsnapshot、trigger / FK、自己結合の可視性を保持し、未対応の結合形は既存経路を使う。Programには列metadataだけを保存し、実行中の行を保持させない。

[slotと汎用経路のJS / Wasm、AOT / binary比較](../../tests/sqlike-update-from-slots.test.ts)では、遅延CASE・NOCASE・BLOB・int64・shadowされたrowidを検査する。改善はEnvironmentの生成費用が中心で、全対象行のSET値保持をなくしたものではない。

元表のIPKを一意に参照して全対象を更新するprepared SQL。単位ms、warmup後の3サンプル中央値。準備・import・検証を除外し、bindは毎回変える。

| 行数 | JS変更前 | JS現在 | Wasm変更前 | Wasm現在 | SQLite prepared |
| --- | ---: | ---: | ---: | ---: | ---: |
| 5,000 | 13.33 | 5.85 | 11.05 | 3.89 | 0.64 |
| 100,000 | 263.96 | 131.12 | 215.84 | 73.65 | 14.73 |

[全サンプル・SQL・SQLite plan・source / artifact hash](../../measurements/update-from-slots-paired.json)。変更前はslot追加直前に凍結した未リリースfull artifact、現在は今回のソース。公開0.1.2との比較でも、同一ソースのoptimizer有効・無効比較でもない。計時するSQLと既存探索は同じで、RHS全走査を再導入した対照ではない。全行SET値の保持量・peakを測った比較ではない。

```sh
just bench-update-from --before-dir=generated/update-from-before-slots --output=measurements/update-from-slots-paired.json
```

### 一般結合のhash探索

rowid探索を使えない結合でも、WHEREの`AND`の一項が対象表の列とRHSの列の`=` / `==`なら、RHSの各行をその値で分類する。対象行ごとに同じkeyを持つ行だけを候補とし、完全なWHEREで再評価する。比較のaffinityとcollationはprepare時に`=`と同じ規則で決める。数値affinityの側は他方を数値へ変換し、TEXT側は無affinityの他方をTEXTへ変換する。keyが等しいことは`=`が真であることと一致する。

- INTEGERと整数値のREALは同じkey。-0.0は0と同じで、int64の範囲外のREALはINTEGERと一致しない。
- NOCASEはUTF-8長と最初のNULまでのASCII小文字化、RTRIMは末尾空白を除いた値。BINARYはそのまま。TEXT・BLOB・数値は型ごとに分ける。
- NULLはどの候補にも入らない。`=`がNULLになる組み合わせは一致しない。

候補外の組み合わせは評価しないため、WHERE全体が例外を出さない式に限る。列・bind・literal・算術・比較・論理演算・BETWEEN・CASEを対象とし、関数呼出し・subquery・`||`・LIKE・CASTが一つでもあれば全組み合わせを評価する。USING / NATURALで統合された列、JSON subtypeを持つ値、行ごとにaffinity等のmetadataが変わる実体化結果、UTF-16 DBも全組み合わせへ戻す。複数一致の拒否・SET値の確定・可視性は既存経路と同じ。

FROM subquery・集約・view・JOINの実体化結果も、全行がprepare時の列layoutと一致すれば列slotで評価する。複数のconjunctがある場合は最初の等値一項だけをkeyにし、残りはWHEREで判定する。範囲条件だけの結合や、例外を出しうる式を含む結合は従来どおり上限付きの全組み合わせ走査となる。

SET値は従来どおり全対象行について書き込み前に確定する。SQLiteもUPDATE FROMではrowidとSET値を一時表へ集めてから書き込むため、この保持は互換性のために残す。更新待ちの各行は、対象行の参照とSET値だけを持つ。trigger・FKの動作がない表では、通常UPDATEと同じく書き込み時に対象を探し直さず、最初に読んだ行を使う。triggerやFKの動作がある場合は、元の物理キーで探し直す。

集約subqueryで使う一般のGROUP BYも、group keyの線形探索をhashへ置き換えた。keyは上と同じ正規化で、NULLは一つのgroupにまとめる。groupは本家と同じくkeyの順に並べる（[GROUP BYの出力順](group-order.md)）。

### 一般結合の前後比較

対象`t(id INTEGER PRIMARY KEY,k TEXT,n INTEGER)`の全行を、同じ行数の元表と一対一で結んで更新するprepared SQL。単位ms、warmup後の3サンプル中央値。bindは毎回変え、準備・import・検証を除外した。元表の`k`は索引のないTEXT列で、WITHOUT ROWIDでは`k`を主キーにした。変更前はmain（c141102）を凍結したfull artifact。全計測でSQLiteと結果を照合した。

| 行数 | 結合 | SQLite prepared | JS変更前 | JS現在 | Wasm変更前 | Wasm現在 |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 1,000 | IPK探索（対照） | 0.22 | 5.77 | 3.98 | 3.12 | 2.21 |
| 1,000 | TEXT列 | 0.58 | 4458.00 | 10.00 | 2884.87 | 5.08 |
| 1,000 | TEXT列＋CASE | 0.63 | 4734.54 | 16.78 | 2862.63 | 7.17 |
| 1,000 | 集約subquery | 0.78 | 5406.67 | 20.19 | 2042.70 | 9.11 |
| 1,000 | WITHOUT ROWIDの主キー | 0.32 | 4367.96 | 10.66 | 2356.59 | 2.70 |
| 5,000 | IPK探索（対照） | 1.12 | 21.62 | 18.76 | 7.97 | 4.92 |
| 5,000 | TEXT列 | 3.74 | 上限で拒否 | 46.51 | 上限で拒否 | 16.04 |
| 5,000 | TEXT列＋CASE | 4.19 | 上限で拒否 | 51.59 | 上限で拒否 | 33.79 |
| 5,000 | 集約subquery | 4.32 | 上限で拒否 | 78.17 | 上限で拒否 | 38.61 |
| 5,000 | WITHOUT ROWIDの主キー | 1.94 | 上限で拒否 | 44.40 | 上限で拒否 | 13.51 |
| 100,000 | IPK探索（対照） | 27.06 | 366.41 | 244.26 | 225.38 | 148.93 |
| 100,000 | TEXT列 | 98.37 | 上限で拒否 | 1000.94 | 上限で拒否 | 638.26 |
| 100,000 | TEXT列＋CASE | 114.59 | 上限で拒否 | 1308.76 | 上限で拒否 | 898.53 |
| 100,000 | 集約subquery | 101.58 | 未計測 | 2081.73 | 未計測 | 1256.06 |
| 100,000 | WITHOUT ROWIDの主キー | 46.08 | 上限で拒否 | 1063.52 | 上限で拒否 | 546.80 |

変更前は5千行以上の一般結合が100万組の上限で拒否された。変更前のGROUP BYは異なるkeyの数の二乗に比例する時間がかかるため、10万行の集約subqueryの変更前は計測していない。IPK探索の差は、書込時の再探索とrowid探索での値生成の省略による。10万行の一般結合はSQLiteとの差がJSで10〜23倍、Wasmで6〜12倍残る。5万行のTEXT列結合をJSでprofileすると、GCを除く文の実行時間のうち、候補表の構築と対象ごとのkey生成が約4割、書込が約2割、WHERE / SETの評価が約2割、元行の実体化が約1.5割を占めた。keyはIN listの索引と同じJSON文字列で、TEXTごとに生成する。UNIQUEの二次索引を持つ元表は、SQLite画像importの衝突検査が全行走査のため除いた（その後P14で範囲検索にした。[unique-conflict.md](unique-conflict.md)）。

[全サンプル・SQL・SQLite plan・source / artifact hash](../../measurements/update-from-join-paired.json)

```sh
just update-from-join-bench --before-dir=generated/update-from-before-join --output=measurements/update-from-join-paired.json
```

## 残る範囲

triggerの本体内で使うUPDATE FROMとUPDATE OR系の追加は未対応。先頭WITHと行値によるSET代入は[先頭WITHのUPDATEと行値SET](update-with.md)で追加した。FROMのない`UPDATE t AS d`は通常のUPDATEと同じく行ごとに評価し、trigger本体でも使える。複数一致、対象aliasの重複、未対応構文を黙って読み替えない。

## 検証と計測

[差分テスト](../../tests/sqlike-update-from.test.ts)、[hash探索の比較行列・上限・fallback](../../tests/sqlike-update-from-hash.test.ts)、[parserなしのcatalog選択](../../tests/sqlike-update-from-profile.test.ts)、[機能除去](../../tests/sqlike-optional-functions.test.ts)、[prepared metadataと探索](../../packages/sqlike/src/full/update_from_wbtest.mbt)を用意した。共有corpusにも4ケースを追加し、Node / Chromiumの通常SQL・prepared SQL・AOT各JS / Wasmと、JS native結果の実験entryで実行する。

容量は[同一exportsの有効・無効比較](../../measurements/update-from-size-current.json)、5千 / 10万行の一対一IPK結合は[計測JSON](../../measurements/update-from-speed-current.json)へ記録する。時間はNodeのインメモリprepared SQL、全対象を更新、RETURNINGなし。warmup後にbindを変えて3回実行し、初期化・import・prepare・結果検証・永続化・RPCを計時に含めない。

| JSエンジン | 無効・minified | 有効・minified | 増分 | 無効・Brotli | 有効・Brotli | 増分 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| JSON AOT | 526,076 | 548,244 | +22,168 | 98,769 | 102,547 | +3,778 |
| binary defined | 515,197 | 537,357 | +22,160 | 97,946 | 101,636 | +3,690 |

無効版にも必要機能の検査と共通書き込み処理が残る。通常のbundlerだけのtree shakingとは別に、MoonBitビルド時に実装を除去する。表は一般結合のhash探索を追加した後に再計測した。同じ手順でmain（c141102）を測ると無効 / 有効はJSON AOT 523,936 / 538,371 B（Brotli 98,738 / 101,477 B）、binary defined 513,059 / 527,475 B（Brotli 97,829 / 100,584 B）。今回の変更で有効版は約9.9 KB（Brotli約1.1 KB）増えた。無効版の約2.1 KB（Brotli 31〜117 B）は、機能選択に関係なく含まれる一般GROUP BYのhash化による。

| 更新行数 | SQLite prepared | SQLike JS | SQLike Wasm GC |
| --- | ---: | ---: | ---: |
| 5,000 | 0.63 ms | 12.79 ms | 10.19 ms |
| 100,000 | 14.50 ms | 267.12 ms | 207.50 ms |

10万行でも単純IPK結合の経路は実行できるが、SQLiteとの差は残る。一般結合の前後比較は[一般結合の前後比較](#一般結合の前後比較)に示す。

全体の回帰はMoonBit **81件×JS / Wasm**、Node **472件**、Chromium **59件**、型検査・本家Litestream復元を通過。586ケース×12経路の共有差分は各環境3,508一致・4件の双方AOT prepare拒否・4件の対象外DDL、不一致0、oracle drift 0。全機能監査は466一致・236 atomic拒否で、全SQLite互換未達を維持する。

```sh
just update-from-check
just measure-update-from
just update-from-bench
LITESTREAM_BIN=/path/to/litestream just check
just differential-audit
```
