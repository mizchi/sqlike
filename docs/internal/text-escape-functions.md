# unistr / unhex / likelihood

2026-12-17、未リリース。関数群`unistr`（`unistr`・`unistr_quote`）、`unhex`（`unhex`）、`likelihood`（`likely`・`unlikely`・`likelihood`）を追加した。baseline / fullで使え、固定catalogのAOT / definedは利用時だけ残す。実装は共通MoonBit（[text_escape.mbt](../../packages/sqlike/src/full/text_escape.mbt)）で、JavaScript固有FFIを増やさない。以前はいずれも不明な関数として拒否していた。

```sql
SELECT unistr('caf\u00e9 \+01F600');                              -- café 😀
SELECT unistr_quote('a'||char(10)||'b'), unistr_quote('it''s');  -- unistr('a\u000ab') | 'it''s'
SELECT hex(unhex('41 42-43', ' -'));                              -- 414243
SELECT likely(1), unlikely('x'), likelihood(3, 0.25);              -- 1 | x | 3
```

`unistr`・`unistr_quote`・`unhex`・`sqlite3QuoteValue`の実装は3.53.4と3.54.1で同じ。ただしUTF-8の読込は異なり、3.53.4はU+FFFE / U+FFFFをU+FFFDとして読む（`unhex`の区切りに影響する。下記）。テストでは両版の結果が一致することを先に確かめてから、SQLikeと比べる。

## unistr / unistr_quote

- `unistr(X)`は`\XXXX / \+XXXXXX / \uXXXX / \UXXXXXXXX`を16進の符号位置へ、`\\`を1個の`\`へ変換する。16進は大文字・小文字とも受け付ける。桁の不足やその他のescapeは本家と同じ`invalid Unicode escape`で失敗する。引数は先にTEXTへ変換するため、INTEGER / REAL / BLOBは本家の変換に従う。NULLはNULL。
- 本家は`strchr`で走査するため、埋め込みNUL以降はescapeも含めそのまま写す。SQLikeも同じ。
- 本家はsurrogateとU+10FFFFを超える値を非UTF-8のbyte列として書く。portable TEXTでは保持できないため`unsupported SQL: unistr escape is not a Unicode scalar value`で拒否し、失敗した書込文は取り消す。`\uFFFF`・`\U0010FFFF`・`\uD7FF`・`\uE000`は受け付ける。
- `unistr_quote(X)`は`%#Q`のescapeを使う`quote(X)`。制御文字（U+0000〜U+001F）を含むTEXTは`unistr('…')`になり、制御文字を`\u00XX`、`\`を`\\`と書く。含まないTEXTは通常の`'…'`。`quote`と同じく埋め込みNULで終わる。INTEGER / REAL / BLOB / NULLは`quote`と同じ表記。formatの`%#q / %#Q`も同じ処理を使う。

## unhex

- `unhex(X)`は16進の2桁ずつをBLOBへ変換する。`unhex(X,Y)`は桁の組の間に`Y`の文字を許す。組の途中の区切り、16進でも`Y`の文字でもない文字はNULL（本家と同じ）。空文字列は空BLOB。
- 引数のいずれかがNULLならNULL。両引数ともTEXTとして読み、埋め込みNULで変換を止める。`あ`のような複数byteの区切りも1文字として比べる。
- 両引数のU+FFFE / U+FFFFを両版の読み方で復号し、結果が異なる場合（例：`unhex('AB'||char(65535)||'CD', char(65533))`は3.53.4で`ABCD`、3.54.1でNULL）は`unsupported SQL: unhex separator U+FFFE / U+FFFF differs across SQLite versions`で明示拒否する。区切りかどうかが異なっても結果が同じ入力（どちらもNULLになる`unhex('AB'||char(65535)||'C', char(65533))`、同じ文字を区切りに含む場合など）は本家と同じ結果になる。以前は区切りかどうかが異なる時点で拒否していた。テストは、Nodeの本家とSQLite WASMの版がこの組のときだけ両者の不一致を確かめる。

## likely / unlikely / likelihood

- 3関数とも第1引数の値をそのまま返し、JSON subtypeも保つ（`json_array(likely(json('[1]')))`は配列を入れ子にする）。関数呼び出しなので、本家と同じく列のcollationとaffinityは引き継がない（`s TEXT COLLATE NOCASE`で`likely(s)='A'`は0）。引数内に書いた`COLLATE`は有効（`likely(s COLLATE NOCASE)='A'`は1）。生成列・式索引でも決定的な関数として扱う。
- `likelihood`の第2引数は0.0〜1.0の浮動小数点literalに限る。括弧は可。`1`のような整数、文字列、単項の符号、CAST、bind parameterはprepare時に本家と同じ`second argument to likelihood() must be a constant between 0.0 and 1.0`で失敗する。
- SQLikeは確率をplanに使わないため、結果・行順は変わらない。
- 差異: 第2引数のbind parameterに値を束縛しないと、本家の文言ではなくSQLikeのbinding数の誤りで失敗する。どちらも実行前に失敗する。

## 関数群と生成コード

新しい関数群は[runtime-capabilities.json](../../src/runtime-capabilities.json)と[build graph](../../src/sqlike-build-graph.json)にある。`unistr`と`unhex`は新しい`unit/textEscape`に依存し、formatも`%#q / %#Q`でこれを使う。どれも使わないcatalogのruntimeからは`unistr__value`・`unhex__value`と、prepare時の`likelihood`の検査を除去する。

1問のcatalogで、どれも使わないAOT runtimeはJS 322,815→323,513 bytes、Wasm 292,834→293,358 bytes（Brotli 63,899→63,912 / 94,230→94,190）。definedもJS +698 / Wasm +524 bytes（Brotli +95 / +85）。他の関数群と同じく、関数名をarity表・拒否付きのdispatch・決定的関数の一覧へ持つ分だけ増える。`unistr`を使うAOT runtimeはJS 328,653 bytes（Brotli 64,862）、`unhex`は325,715（64,197）。[計測](../../measurements/text-escape-functions-size-current.json)

[6経路差分・両版の一致・生成列と索引・誤り・拒否時の非変更](../../tests/sqlike-text-escape-functions.test.ts)、[関数群の独立選択とコード除去](../../tests/sqlike-catalog-profile.test.ts)を用意した。libm依存の数学関数・乱数・日時は別の関数群とし、ここには含めない。
