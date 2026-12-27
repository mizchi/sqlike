# catalogの形式と値の境界によるAOTの量

2026-12-27（JST）。B03hの残り。最小構成のportable AOTに残る大きい処理は、compileしたprogramのJSON reader、program IDを求めるための再シリアライズ、JSONの数のparseである（[前段の記録](aot-catalog-parts-size.md#まだ大きい部分)）。catalogをbinary（defined runtimeの形式）で読む場合と、bind・結果をJSのtyped ABIで渡す場合を、同じcatalog・同じ条件で比べた。あわせて、binary readerが使わない型のreaderを残していた箇所を直した。B03iで`binary-cell`と`binary-typed`を製品のentryにし、Viteの`catalogFormat: "binary"`から選べるようにした（[製品のentry](#製品のentry)）。下の値はその後に採り直したものである。

## 比べた形

| 名前 | catalog | bind・結果 | 構成 |
| --- | --- | --- | --- |
| `json-cell` | JSON | Cell JSON | 製品のportable AOT（`apiCapabilities: []`の5 export） |
| `binary-cell` | binary | Cell JSON | 製品の実行専用defined（`mode: "defined"`・`apiCapabilities: []`の5 export、`defined_open_program_base64` / `info` / `execute` / `set_clock` / `seed_random`） |
| `json-typed` | JSON | typed ABI | `nativeResults`のAOT entryを`open` / `info` / `set_clock` / `seed_random` / `execute_typed`に減らした一時コピー |
| `binary-typed` | binary | typed ABI | 製品の実行専用defined（`mode: "defined"`・`nativeResults: true`、`open` / `info` / `set_clock` / `seed_random` / `execute_typed`）。Viteの`catalogFormat: "binary"`が作る形 |

`json-typed`だけは比較のためにsourceの一時コピーを書き換えて作る。4つとも画像を復元しない（`json-cell`は`CAP_API_SNAPSHOT`で既に外れており、binaryの2つは画像を読む関数を持たない。`json-typed`は復元の呼び出しを`ignore(image)`に置き換える）。catalogは[最小構成の調査](aot-minimum-size.md)と同じ3つ（最小SELECT、最小CRUD、Vite既定のCRUD）。OXC minify、Brotli quality 11、エンジン単体で、host・catalog・アプリコードを含まない。typed ABIはJSだけの境界なので、Wasmは`*-cell`だけを測る。各エンジンのJSでCRUDの状態遷移とint64のbind（9007199254740993）をnative SQLite（`node:sqlite`）に照合した。[記録](../../measurements/catalog-format-comparison.json)にsource hashを残す。

## 結果

minified JS / Brotli（Wasmは as linked / Brotli）。括弧は`json-cell`との差。

| catalog | `json-cell` | `binary-cell` | `json-typed` | `binary-typed` |
| --- | ---: | ---: | ---: | ---: |
| 最小SELECT JS | 296,400 / 60,092 | 272,827 / 57,685（-7.95% / -4.01%） | 297,845 / 60,421（+0.49% / +0.55%） | 245,810 / 53,413（-17.07% / -11.11%） |
| 最小SELECT Wasm | 273,392 / 89,737 | 249,014 / 84,893（-8.92% / -5.40%） | — | — |
| 最小CRUD JS | 400,047 / 79,471 | 376,579 / 77,233（-5.87% / -2.82%） | 401,467 / 79,776（+0.35% / +0.38%） | 349,501 / 72,915（-12.64% / -8.25%） |
| 最小CRUD Wasm | 366,806 / 119,223 | 344,016 / 114,371（-6.21% / -4.07%） | — | — |
| Vite既定のCRUD JS | 431,065 / 84,483 | 407,723 / 82,318（-5.41% / -2.56%） | 432,466 / 84,784（+0.33% / +0.36%） | 380,704 / 78,045（-11.68% / -7.62%） |
| Vite既定のCRUD Wasm | 392,938 / 126,830 | 369,955 / 121,725（-5.85% / -4.03%） | — | — |

製品の`binary-cell`は、一時コピーで測った前の値よりJSで約2.6 KB、Wasmで1.7〜2.3 KB大きい。bytesをbase64の文字列で渡すため（`defined_open_program_base64`）で、Cell JSONの境界はbytesを直接渡せない。`binary-typed`は`Uint8Array`をそのまま受け、前の値と0.2 KB以内で同じである。

未minifyの関数本体（最小CRUD、KB）。関数名で分けた量で、足し合わせた圧縮後の寄与ではない。前段の記録とは分け方が違うため、値は比べない。

| 処理 | `json-cell` | `binary-cell` | `json-typed` | `binary-typed` |
| --- | ---: | ---: | ---: | ---: |
| programのJSON reader（FromJson） | 100.1 | 0.4 | 99.8 | — |
| programのJSON writer（ToJson、program ID） | 60.1 | 0.9 | 60.1 | 0.9 |
| binary reader | 4.5 | 82.5 | 4.5 | 82.5 |
| coreのJSON（parse / stringify） | 157.6 | 88.3 | 149.8 | 14.3 |
| `strconv`（数のparse） | 133.9 | 133.9 | 133.9 | 133.9 |
| SHA-256（schemaId・programId） | — | 10.1 | — | 10.1 |

- **binary catalogだけ**: programのJSON readerとwriter（約160 KB）が、binary reader（約78 KB増）とSHA-256（10 KB）に替わる。bindの値はCell JSONで渡るので、JSONのparserと数のparseは残る。JSで5〜8%、Wasmで6〜9%、Brotliで2.5〜5.5%小さい。
- **typed ABIだけ**: programがJSONなのでparserは全て残り、typed ABIの変換の分だけ大きい。
- **両方**: JSONのparseを使う経路がなくなり、coreのJSONは`info`等のstringifyの14 KBだけになる。JSで12〜17%、Brotliで7.5〜11%小さい。

`binary-typed`にも`strconv`（約134 KB）が残る。JSONの数ではなく、`sqlite_real_text`（REALを文字列にする際、15桁などの短い形が同じ値に戻るかの確認）と`rounded_decimal`（10進の文字列をREALに読む最後の丸め）が`@string.parse_double`を呼ぶためである。SQLite 3.53.4の`sqlite3FpDecode`はこの確認に`sqlite3Fp10Convert2`を使い、SQLikeは同じ関数を`fp_to_binary`（`float_decode.mbt`）として移植済みである。2つの呼び出しをこれに置き換えれば、typed ABIのbinary catalogから`strconv`も外れ得る。JSONでbindを読む構成では、coreのJSON parserが`strconv`を使うので外れない。

## binary readerの変更

比較の途中で、binary readerがcatalogの使わない型のreaderを残していることが分かった。JSON decoderは無効な文やwindowをfieldを読む前に拒否するが、binary readerは全て読んでから能力を検査していた。

| 変更 | 内容 |
| --- | --- |
| 文の種類とExprの分岐 | 生成するreaderが`DataStatement`の各種類（`CAP_STATEMENT_*`）、`CurrentTime`（`CURRENT_TIMESTAMP`等、`dateTime`）、`RowNumber`・`Window`（`windowFunctions`）、`InSelect`（`query inSelect`）を、fieldを読む前に拒否する。拒否の文言はJSON decoderと同じ |
| kind 7の行 | `catalogRows`を欠くruntimeは、schemaの行を読む前に拒否する。行のreaderを持たない |
| `defer`の除去 | 生成するstructとenumのreaderが`r.leave()`を`defer`でなく成功時に呼ぶ。失敗したreaderは捨てられ、捕捉は全て最上位で行う |
| 配列とOption | 型ごとに複製される`Array[T]`と`Option[T]`のreaderから、入れ子の検査・長さの上限・tagの検査を共通の関数に移す |

有効な入力の読み方と結果は変わらない。拒否するのは従来も拒否していた入力で、文の種類と`InSelect`は読んだ後の検査と同じ文言で、読む前に拒否する。日時とwindowはheaderの必須機能bitで読む前に拒否しており、変わるのはbitと中身が食い違う不正な入力（SHA-256のtrailerも合わせたもの）だけである。runtimeが無効にした機能を含むものは、従来の`binary trailing bytes or feature mismatch`でなく`feature disabled: …`で拒否する。size budgetのdefined runtime（全API）はJS 7,719 B（0.73%）、Wasm 8,685 B（0.93%）小さくなった。最小catalogのdefined（画像の復元と5 export）では、一時計測でSELECTが298,165 → 288,597 B、CRUDが385,589 → 377,866 B（JS）。上の`binary-cell`・`binary-typed`はこの変更の後の値である。

## 判断

binary catalogとJSのtyped ABIを組み合わせる形が、APIと値を保ったままJSONのparserを外せる唯一の形である。どちらか一方では、JSONのparserは残る。

- binary catalogは、definedが既に持つ読込・検査・schemaId / programIdをそのまま使える。program IDはJSON AOTのものとは別の値になるので、AOTの画像・flush・outboxをbinary catalogで開くには、program IDの扱いを決める必要がある。製品のentryでは画像を扱わないことにした。
- typed ABIはJSだけで、Wasm GCでは`binary-cell`（6〜9%）が上限になる。

## 製品のentry

B03iで、`binary-typed`と`binary-cell`を製品の構成にした。

| 構成 | 指定 | export | target |
| --- | --- | --- | --- |
| typed | `mode: "defined"`・`nativeResults: true` | `open(schema, statements)` / `info` / `set_clock` / `seed_random` / `execute_typed` | JS |
| Cell JSON | `mode: "defined"`・`apiCapabilities: []` | `defined_open_program_base64` / `defined_info` / `defined_execute` / `defined_set_clock` / `defined_seed_random` | JS / Wasm GC |

- MoonBitでは`defined_open_program`（`full/binary_catalog.mbt`）が画像なしでbinary定義を開き、`defined_open`はこれを使ってから画像を復元する。typed entryは`packages/sqlike/src/defined-typed`で、bindと結果の変換をtyped AOTと共有する（`experimental-typed`に移した`typed_bindings` / `typed_execution`）。どちらの構成も画像の復元・snapshot・deltaの関数をlinkしない。
- hostは`/aot/core`の`openDefinedExecutor(runtime, { schema, statements }, options)`で、`openAotExecutor`と同じ`execute` / `close`を返す。Cell JSONの構成は`definedExecutorCell(exports)`で同じ形にし、bytesをbase64で、値をCell JSONで渡す。
- **画像を扱わない**。openごとに空のdatabaseから始め、画像・flush・outboxを開かない。program IDの扱い（JSON AOTの画像を開く、またはdefined snapshotを開く条件）は、この形を使う利用が出た時に決める。
- definedの`apiCapabilities`は省略（全API）か`[]`だけを受け、SQLite pages・LTX・binary syncとの組合せはbuild前に拒否する。ビルドしたcatalogが使わない処理を要するcatalogはopenで`catalog capability disabled: …`または`binary length or required feature mismatch`で拒否する。
- Viteの`catalogFormat: "binary"`（`api: "execute"`が必要）はtypedの構成を作り、clientにはschemaとstatementのframeをbase64で埋める。engineのcache keyには`catalogFormat`を加え、JSONの構成のkeyは変えない。

**差分検査**（`tests/sqlike-defined-executor.test.ts`）: typed JS、Cell JS、Cell Wasmの3つで、int64の両端と2^53+1、REALの-0と1.5e300、NULと日本語を含むTEXT、空と非空のBLOB、NULL、重複する列名（`x`が3つ）、`typeof`と算術、UPDATE ... RETURNING、DELETEの`changes`、`CURRENT_TIMESTAMP`をnative SQLite（`node:sqlite`）と照合した。UNIQUE・CHECKで2行目が失敗する複数行INSERTとinteger overflowの後に、表がnativeと同じ（1行目も残らない）ことを確かめる。拒否するbind（NaN、Infinity、object、undefined、boolean、64 bitを超える整数、孤立したsurrogate）の後も状態は変わらない。Cell JSONは範囲外の整数と孤立したsurrogateをJSONの読込で拒否するので、typedとは文言が違う。小さいcatalog用のruntimeが、GROUP BY・JSON関数・日時関数・索引を要するcatalogをopenで拒否することも確かめる。

**サイズ**（[size budget](size-budget.md)の`defined-crud-typed`・`defined-crud`）: Vite既定のCRUDで、typed JS 380,704 B / Brotli 78,045 B、Cell JS 407,723 B / 82,318 B、Cell Wasm 369,955 B / 121,725 B。Viteのbuildでは、JSONの構成のapp bundle 603,990 Bに対しbinaryの構成は523,392 B（どちらもINSERTとSELECTの2文のcatalogとhostを含み、Viteのminify後）。全APIのdefined runtimeはJS +176 B、Wasm +1.9 KB（`defined_open`の分割）。

## 再現と検証

```sh
just compare-catalog-formats
node --import tsx --test tests/sqlike-defined-executor.test.ts tests/sqlike-catalog-profile.test.ts tests/defined-wire.test.ts tests/sqlike-runtime-parts.test.ts
just size-check
```

`tests/sqlike-catalog-profile.test.ts`は、SELECTだけのcatalogのdefined runtimeにINSERTとwindowの境界のreaderが残らないこと、無効な文をJSONとbinaryの両方が同じ文言で拒否することを確かめる。
