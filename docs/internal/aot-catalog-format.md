# catalogの形式と値の境界によるAOTの量

2026-12-27（JST）。B03hの残り。最小構成のportable AOTに残る大きい処理は、compileしたprogramのJSON reader、program IDを求めるための再シリアライズ、JSONの数のparseである（[前段の記録](aot-catalog-parts-size.md#まだ大きい部分)）。catalogをbinary（defined runtimeの形式）で読む場合と、bind・結果をJSのtyped ABIで渡す場合を、同じcatalog・同じ条件で比べた。あわせて、binary readerが使わない型のreaderを残していた箇所を直した。

## 比べた形

| 名前 | catalog | bind・結果 | 構成 |
| --- | --- | --- | --- |
| `json-cell` | JSON | Cell JSON | 製品のportable AOT（`apiCapabilities: []`の5 export） |
| `binary-cell` | binary | Cell JSON | defined runtimeを実行の5 export（`defined_open` / `info` / `execute` / `set_clock` / `seed_random`）に減らした一時コピー |
| `json-typed` | JSON | typed ABI | `nativeResults`のentryを`open` / `info` / `set_clock` / `seed_random` / `execute_typed`に減らした一時コピー |
| `binary-typed` | binary | typed ABI | 同じentryを`defined_open`から開くようにした一時コピー |

製品の構成は`json-cell`だけで、他の3つは比較のためにsourceの一時コピーを書き換えて作る。4つとも画像を復元しない（`json-cell`は`CAP_API_SNAPSHOT`で既に外れており、他は復元の呼び出しを`ignore(image)`に置き換える）。catalogは[最小構成の調査](aot-minimum-size.md)と同じ3つ（最小SELECT、最小CRUD、Vite既定のCRUD）。OXC minify、Brotli quality 11、エンジン単体で、host・catalog・アプリコードを含まない。typed ABIはJSだけの境界なので、Wasmは`*-cell`だけを測る。各エンジンのJSでCRUDの状態遷移とint64のbind（9007199254740993）をnative SQLite（`node:sqlite`）に照合した。[記録](../../measurements/catalog-format-comparison.json)にsource hashを残す。

## 結果

minified JS / Brotli（Wasmは as linked / Brotli）。括弧は`json-cell`との差。

| catalog | `json-cell` | `binary-cell` | `json-typed` | `binary-typed` |
| --- | ---: | ---: | ---: | ---: |
| 最小SELECT JS | 296,400 / 60,041 | 270,179 / 57,207（-8.85% / -4.72%） | 297,821 / 60,600（+0.48% / +0.93%） | 246,006 / 53,428（-17.00% / -11.01%） |
| 最小SELECT Wasm | 273,392 / 89,623 | 247,288 / 84,356（-9.55% / -5.88%） | — | — |
| 最小CRUD JS | 400,047 / 79,439 | 373,931 / 76,747（-6.53% / -3.39%） | 401,439 / 79,844（+0.35% / +0.51%） | 349,697 / 73,022（-12.59% / -8.08%） |
| 最小CRUD Wasm | 366,808 / 119,290 | 342,151 / 114,034（-6.72% / -4.41%） | — | — |
| Vite既定のCRUD JS | 431,065 / 84,415 | 405,083 / 81,924（-6.03% / -2.95%） | 432,438 / 84,746（+0.32% / +0.39%） | 380,897 / 78,059（-11.64% / -7.53%） |
| Vite既定のCRUD Wasm | 392,940 / 126,748 | 367,630 / 120,835（-6.44% / -4.67%） | — | — |

未minifyの関数本体（最小CRUD、KB）。関数名で分けた量で、足し合わせた圧縮後の寄与ではない。前段の記録とは分け方が違うため、値は比べない。

| 処理 | `json-cell` | `binary-cell` | `json-typed` | `binary-typed` |
| --- | ---: | ---: | ---: | ---: |
| programのJSON reader（FromJson） | 100.1 | 0.4 | 99.8 | — |
| programのJSON writer（ToJson、program ID） | 60.1 | 0.9 | 60.1 | 0.9 |
| binary reader | 4.5 | 82.5 | 4.5 | 82.5 |
| coreのJSON（parse / stringify） | 157.6 | 88.3 | 149.8 | 14.3 |
| `strconv`（数のparse） | 133.9 | 133.9 | 133.9 | 133.9 |
| SHA-256（schemaId・programId） | — | 10.1 | — | 10.1 |

- **binary catalogだけ**: programのJSON readerとwriter（約160 KB）が、binary reader（約78 KB増）とSHA-256（10 KB）に替わる。bindの値はCell JSONで渡るので、JSONのparserと数のparseは残る。JSで6〜9%、Wasmで6〜10%、Brotliで3〜6%小さい。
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

- binary catalogは、definedが既に持つ読込・検査・schemaId / programIdをそのまま使える。program IDはJSON AOTのものとは別の値になるので、AOTの画像・flush・outboxをbinary catalogで開くには、program IDの扱いを決める必要がある。
- typed ABIはJSだけで、Wasm GCでは`binary-cell`（6〜10%）が上限になる。
- int64の端、REALの負のゼロ、NULを含むTEXT、BLOB、NULL、重複する列名はtyped ABIの既存のテストが扱う。binary catalogと組み合わせた場合の差分テストは、製品のentryを作る段階で加える。

次の段階は[TODO](../../TODO.md)のB03iに置く。

## 再現と検証

```sh
just compare-catalog-formats
node --import tsx --test tests/sqlike-catalog-profile.test.ts tests/defined-wire.test.ts tests/sqlike-runtime-parts.test.ts
just size-check
```

`tests/sqlike-catalog-profile.test.ts`は、SELECTだけのcatalogのdefined runtimeにINSERTとwindowの境界のreaderが残らないこと、無効な文をJSONとbinaryの両方が同じ文言で拒否することを確かめる。
