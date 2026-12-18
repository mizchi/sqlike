# named WINDOWとEXCLUDE（未リリース）

既存の`windowFunctions`に、WINDOW句による名前付きwindowとframeのEXCLUDEを追加した。動的SQL、JSON AOT、binary定義のJS / Wasmで同じ結果になる。新しい任意機能やIRのvariant・fieldは追加していない。

```sql
SELECT id,
       sum(v) OVER w,
       avg(v) OVER (w ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW)
FROM t
WINDOW w AS (PARTITION BY g ORDER BY id)
ORDER BY id;
```

## 名前付きwindow

- WINDOW句はHAVINGの後、ORDER BYの前に置く。compoundの各armは自分のWINDOW句を持つ。`window`の後に名前とASが続かなければ、本家と同じく別名として扱う。
- `OVER name`は定義をそのまま使う。`OVER (name …)`と、WINDOW句の後の定義の`(name …)`は、PARTITION BYを追加できず、ORDER BYは元にない場合だけ、frameは元にない場合だけ追加できる。違反は本家と同じ`cannot override PARTITION clause / ORDER BY clause / frame specification of window: name`で拒否する。WINDOW句内の違反は、使われない定義でも本家と同じく拒否する。
- 名前は引用なしの識別子として大文字小文字を区別せずに照合する。SELECTの外側のwindowは見えない（`no such window: name`）。使われない定義の列は解決しない。
- 名前付きwindowはparse時に解決し、展開後の式を保存する。AOT / binaryのcatalogはparserを含めず、解決済みの同じIRを実行する。WHERE・GROUP BY・HAVINGのwindow関数は参照を残し、prepareが従来どおり誤用として拒否する。

### 明示拒否

本家が受理するが、SQLikeが拒否する形は次のとおり。

- 引用付きの名前（`OVER "w"`）。本家は引用符を含めて書いたとおりに照合するため、`OVER w`と`WINDOW "w"`は一致しない。この規則は写さない。
- 参照される名前の重複。本家は後の定義を使う。
- WINDOW句内で、より前の定義ではない名前をbaseにする定義（前方参照・自己参照・存在しない名前）。本家はそのbaseを黙って無視する。

## EXCLUDE

- `EXCLUDE NO OTHERS / CURRENT ROW / GROUP / TIES`をROWS / RANGE / GROUPSのframeに指定できる。frameの種類を書かないEXCLUDEは本家と同じく構文エラー。
- CURRENT ROWは現在行、GROUPは現在行とpeer、TIESは現在行を残してpeerを除く。ORDER BYがなければpartitionの全行がpeer。除いた後もframeの並び順を保ち、空のframeはNULLになる。
- 集約、FILTER付き集約、first_value / last_value / nth_valueに適用される。順位関数とlag / leadはframeを使わないため影響しない。

frameの種類の文字列に記録する（例：`rows exclude ties`）。`EXCLUDE NO OTHERS`も`rows exclude no others`と記録し、EXCLUDEなしと区別する。本家は両者を別のwindowとして扱い、それが行の順と値に影響する（[出力順](window-order.md)）。AOT JSON・binaryのcodecは変わらない。EXCLUDEを知らない以前のreaderは、ROWS / RANGE / GROUPS以外の種類をload時に`unsupported SQL window frame`で拒否するため、除外を黙って無視しない。

## 検証

[差分テスト](../../tests/sqlike-window-named.test.ts)は名前付きwindow 21件、EXCLUDE 14件を本家Nodeと動的SQL / AOT / binary定義の各JS / Wasmで比較する。base window、FILTER、GROUP BY後のwindow、view・CTE・FROM subquery・IN subquery内のWINDOW句、`window`という別名、compoundの各armを含む。同点・NULL・DESC NULLS FIRST・RANGE offsetをEXCLUDEの各modeで確認する。拒否側は、本家と同じ文言の12例、本家も拒否する7例、明示拒否の7例について、表の非変更とcatalog構築の失敗を確認する。未知のframe種類をload時に拒否することも確かめる。[機能の除去](../../tests/sqlike-optional-functions.test.ts)では、名前付きwindowとEXCLUDEのcatalogが`windowFunctions`を要求し、機能のないruntimeがload時に拒否することを確認する。

JSON集約のwindow利用（S08）と集約代表行規則の残りは対象外。
