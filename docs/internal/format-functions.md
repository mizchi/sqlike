# format / printf

2026-11-18、未リリース。`format`関数群として二つの関数名を追加した。baseline / fullで使え、固定catalogのAOT / definedは利用時だけ残す。実装は共通MoonBitで、JS / Wasm / MoonBit出力にJavaScript固有FFIを増やさない。

```sql
SELECT format('%04d:%Q', 42, 'a''b'); -- 0042:'a''b'
SELECT printf('%!.2s', 'あいう');     -- あい
```

対応するのは`%d / %i / %u / %o / %x / %X / %p / %r`、`%f / %e / %E / %g / %G`、`%s / %z / %q / %Q / %w / %c / %% / %n`。符号・左寄せ・ゼロ埋め・代替表記・桁区切り、幅と精度、`*`引数、SQLでの`l / ll`、`!`を扱う。`+`と空白の符号flagは本家と同じく後に書いた方が有効（以前は常に`+`を優先していた）。`%n`は出力せず引数も消費しない。整数はint64 / uint64で扱い、Doubleを経由しない。

```sql
SELECT format('%.2f|%10.3e|%g|%!.17g', 1.005, -2.5, 1e-5, 0.1); -- 1.00|-2.500e+00|1e-05|0.1
SELECT format('%r|%,.1f|%#Q', 22, 1234567.25, 'a'||char(10));    -- 22nd|1,234,567.3|unistr('a\u000a')
```

## 浮動小数点

2026-12-17、未リリース。`%f / %e / %E / %g / %G`は本家の`sqlite3FpDecode`と浮動小数点用のprintf処理を整数演算のまま移植した（[float_decode.mbt](../../packages/sqlike/src/full/float_decode.mbt)、[format.mbt](../../packages/sqlike/src/full/format.mbt)）。正規化した64bit仮数と10の冪の表を128 / 160bit積で掛け、本家と同じ桁数で切り捨てた後に十進の桁列で四捨五入する。そのため正しい丸め（最近接）とは異なる本家の結果も、そのまま再現する。

- 引数は`sqlite3_value_double`と同じく数値へ変換する。NULLは0.0、TEXT / BLOBは先頭の数値部分、INTEGERはDoubleへ丸める。
- 既定の精度は6、`%g`の精度0は1。有効桁は最大16桁（`!`付きは20桁）で、それより下は0で埋める。`%!.17g`のように17桁になる場合は、短い桁で元の値へ戻れるなら短くする（49.47は`49.47`）。
- `#`は小数点を必ず出し、`%g`の末尾0を残す。値が0と表示される`%#f`の負号は出さない。`!`は`%f / %e`の末尾0を削り、`.0`は残す。`,`は整数部へ3桁ごとの区切りを入れる。ゼロ埋めは符号の後ろへ入る。`-0.0`は正の0として出す。
- 無限大は`Inf / -Inf / +Inf / " Inf"`で、空白で幅を埋める。`0` flagがあると本家と同じく`9e999`として描く（`%05f`は`9`の後に999個の0と`.000000`）。NaNはSQLiteの値として現れない。

3.53.4と3.54.1の`util.c`・`printf.c`を比べ、浮動小数点の経路に違いは型の幅とcastだけで、表・分岐は同じことを確認した。テストでは両版の結果が一致することを先に確かめてから、SQLikeと比べる。開発時のfuzzでは、境界値と疑似乱数のDouble（ビット列の乱数と十進の短い値）約800個 × 1,360書式の約410万組を、本家3.53.4とWASM 3.54.1のそれぞれと比べ、差は0だった。既存のREAL→TEXT変換も約20万値（CASTと3書式で約80万組）で本家と一致した。こちらは変更していない。

## ordinalと追加escape

- `%r`は符号付き64bit整数に`st / nd / rd / th`を付ける。本家と同じく接尾辞もゼロ埋めの桁数に数え（`%05r`の1は`001st`）、`,`は無視する。
- `%#q`は制御文字を`\u00XX`、`\`を`\\`にする。`%#Q`は制御文字がある時だけ`unistr('…')`で囲み、ない時は通常の`'…'`になる。`%#w`は`%w`と同じ。精度は変換前の文字列へ適用する。

NULLのformatや引数なしはNULL。空formatは本家3.53.4がNULL、WASM 3.54.1が空文字を返すため、バージョンをまたいだ成功値を保証できず明示拒否する。NULで始まるformatも同じ扱い。欠けた変換引数はNULLとして扱う。文字列はNULで終端し、`%c`はSQLの文字列引数から最初のUnicode scalarを取る。`%q / %w`のNULLは参照版の`(NULL)`、`%Q`は引用符なしの`NULL`で、指定精度も適用する。仕様の根拠は[公式書式説明](https://sqlite.org/printf.html)と[pinned 3.53.4の実装](https://raw.githubusercontent.com/sqlite/sqlite/version-3.53.4/src/printf.c)。

## 明示拒否と上限

- `%j / %J`は3.54.1だけにあり、3.53.4では不明な変換として途中までの出力になるため、明示拒否を続ける。
- 未知の変換・不完全な幅や精度は拒否する。SQLiteの不明書式に対する途中までの文字列を成功値として返さない。末尾の単独`%`は対応する。
- byte単位の精度がUTF-8文字を途中で切る場合、portable TEXTへ置換文字を入れず拒否する。非UTF-8 BLOBからのTEXT変換も同様。文字単位なら`!`を使う。
- 出力、幅、精度は最大1 MiB。桁数の読込・repeat・最終追加時に上限を検査し、失敗した書込文を取り消す。浮動小数点の0埋めも同じ上限に従い、本家の精度上限（1億）には届かない。SQLite標準の大きな文字列上限への完全互換は主張しない。

## 容量

浮動小数点の処理はformat関数群に含まれる。formatの書式は実行時の値でもよいため、整数だけのformatでも同じruntimeになる。1問のcatalogで、formatを使うAOT runtimeはJS 331,863→343,574 bytes（Brotli 65,845→68,268）、Wasm 299,301→305,506 bytes（Brotli 96,355→98,727）。definedも同程度。formatを使わないruntimeは変更前とbyte単位で同じ。[計測](../../measurements/format-float-size-current.json)

[整数・書式の組合せと6経路差分](../../tests/sqlike-format.test.ts)、[浮動小数点・ordinal・escapeの6経路差分と両版の一致](../../tests/sqlike-format-float.test.ts)、[JS / Wasmの独立選択・コード除去・capability拒否](../../tests/sqlike-format-profile.test.ts)を用意した。日時・乱数・数学関数全体はこの関数群へ含めない。
