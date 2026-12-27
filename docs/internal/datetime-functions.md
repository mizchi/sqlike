# 日時関数の規則

2026-12-27、未リリース。`date()`・`time()`・`datetime()`・`julianday()`・`unixepoch()`・`strftime()`を本家の`date.c`の移植にした（[#23](https://github.com/mizchi/sqlike/issues/23)の7）。以前の実装は時刻をミリ秒の整数だけで持ち、本家が受け付ける修飾子の多くをNULLにし、小数秒・丸め・`strftime`の書式も本家と違っていた。日時の文字列と0〜2個の修飾子を乱択した3,000呼び出しでは約半数（1,494）が本家と違った。実装は[datetime.mbt](../../packages/sqlike/src/full/datetime.mbt)。

```sql
SELECT datetime('2026-01-01 00:00:00', '+09:00');
-- 本家・現在: 2026-01-01 09:00:00
-- 以前:       NULL
SELECT time('12:34:59.9999');
-- 本家・現在: 12:34:59（小数秒は0.999で止まる）
-- 以前:       12:35:00
SELECT datetime('2026-01-01', '+0.0005 seconds', 'subsec');
-- 本家・現在: 2026-01-01 00:00:00.001（最も近いmsに丸める）
-- 以前:       2026-01-01 00:00:00.000
SELECT strftime('%e|%k|%J', '2026-01-05 03:04:05');
-- 本家・現在: ' 5| 3|2461045.627835648'
-- 以前:       '5|3|2461045.6278356481'
```

## SQLiteの規則

本家は日時を`DateTime`構造体で持つ。ミリ秒単位のユリウス日（`iJD`）と、年月日・時分・秒（double）・時差（分）を別々に持ち、それぞれに有効かどうかの印がある。月末を越えた日数（`nFloor`）、まだ解釈していない数（`rawS`）、`subsec`、UTCと分かっているか（`isUtc`）も持つ。修飾子は、必要な形だけをもう一方から計算して書き換える。

- **時刻の値**: 次の順に試す。`[-]YYYY-MM-DD`（年は0〜14712、空白と`T`の後に任意の時刻）、`HH:MM[:SS[.F…]]`（時は0〜24、任意の`Z`か`±HH:MM`の時差、後ろは空白だけ）、`now`、数（`sqlite3AtoF`で文字列全体を読み、前後の空白を許す）、`subsec` / `subsecond`（現在時刻を小数秒付きで）。小数秒は0.999で止める。数が0以上5373484.5未満ならユリウス日で、それ以外の数は`unixepoch` / `auto`がなければNULL。年は-4713〜9999の外でNULL。数・文字列の値はC文字列としてNULの手前まで読み、BLOBは文字列として読む。引数がなければ現在時刻。
- **修飾子**: 大文字小文字を区別しない。
  - `NNN days / hours / minutes / seconds / months / years`（末尾の`s`は任意、間の空白は任意個）: 数は`sqlite3AtoF`で読み、単位ごとの上限（Cの`float`の値: 秒464269992787968、分7737900007424、時128969998336、日5373485、月176546、年14713）より絶対値が小さいときだけ受け付ける。日・時・分・秒はミリ秒にして符号の向きに0.5を足して切り捨てる（最も近いmsに丸める）。月・年は整数部を暦の上で足し（日付は変えず、月末を越えた日数を`nFloor`に記録する）、端数を30日・365日として足す。
  - `±HH:MM[:SS[.F…]]`: 時刻を24時間で割った余りだけを足し引きする。`±YYYY-MM-DD[ HH:MM[:SS[.F…]]]`（年は4桁か5桁、月は0〜11、日は0〜30）: 年・月を暦の上で、日をミリ秒で足し引きし、続く時刻も足し引きする。
  - `ceiling`・`floor`（月末を越えた日を翌月に送る／月末に戻す）、`start of day / month / year`、`weekday N`（0以上7未満の整数、その曜日まで進む）、`subsec` / `subsecond`。
  - `auto`・`julianday`・`unixepoch`は最初の修飾子だけで、まだ解釈していない数に使う。`auto`は、ユリウス日として読める数（0以上5373484.5未満）はそのままにし、それ以外は秒の値が-210866760000〜253402300799のときunix時刻とし、どちらでもなければNULLにする。
  - `localtime`はホストの`localtime_r`で変換し、`utc`は`isUtc`でなければ`localtime_r`の逆を推測する。
  - 知らない修飾子・NULLの引数・範囲外の結果は全体をNULLにする。引数が1つの`YYYY-MM-DD`で日が28を超えるときは正規化する（`2023-02-31`は`2023-03-03`）。
- **出力**: `datetime` / `date` / `time`は各桁を書き、年が負なら`-`を付ける。`subsec`では秒を`(int)(1000*s + 0.5)`から3桁の小数で書く。`strftime`はprintfの書式で書く: `%e %k %l`は`%2d`（空白で埋める）、`%f`は`%06.3f`、`%J`は`%.16g`、`%s`は`subsec`のとき`%.3f`。知らない変換と末尾の`%`は全体をNULLにする。`strftime()`（引数なし）はNULL。

### 3.53.4と3.54.1の違い

本家Node（3.53.4）と公式SQLite WASM（3.54.1）の`date.c`の差は3つで、他は文字列の組み立て方だけ。

- **時の24**: 3.53.4は`24:MM:SS`を時24のまま受け付け、そのまま書く（`time('24:00')`は`24:00:00`、`datetime('2026-01-10 24:00')`は`2026-01-10 24:00:00`）。3.54.1は`24:00`（秒と小数秒も0）を翌日の0時にし（`00:00:00`、`2026-01-11 00:00:00`）、`24:30`などはNULLにする。
- **`end of day / month / year`**: 3.54.1で加わった修飾子で、その日・月・年の最後のミリ秒に進む。3.53.4ではNULL。
- **マイナス付きの`weekday`**: 3.54.1は-6〜6の整数を受け付け、`weekday `の後に`-`があれば前の同じ曜日へ戻る（`weekday -0`、`weekday 3e-0`も）。3.53.4は0以上7未満だけで、常に進む。

`date.c`の差とは別に、小数秒の桁がdoubleを溢れる（`1`の並びなら310桁、`9`なら309桁から）と、`parseHhMmSs`の秒は無限大÷無限大でNaNになる。Cの`(sqlite3_int64)`変換はNaNで未定義で、x86-64の本家（3.53.4）はINT64_MINにしてNULLなどを返し（`time('12:34:56.111…')`はNULL、`datetime('2026-01-01', '+12:34:56.111…')`は`2025-12-31 05:21:04`）、WASMの3.54.1は0にして秒を0とする（`12:34:00`、`2026-01-01 12:34:00`）。

## SQLikeの対応

`DateTime`の欄と有効の印、各関数（`getDigits`・`parseTimezone`・`parseHhMmSs`・`computeJD`・`computeYMD`・`computeHMS`・`computeFloor`・`parseModifier`・`isDate`など）を同じ順でMoonBitに移した。Cと同じく整数の割り算は0に向かって切り捨て、doubleから整数へも切り捨てる。文字列はUTF-8のbyte列としてNULの手前まで読み、比較はASCIIの大文字小文字だけを同一視する。

- 数の文法は`sqlite3AtoF`と同じ規則で検査し、値はCASTと同じ移植（[10進の文字列](decimal-text.md)）で読む。
- `%f`・`%J`は`printf`の浮動小数点の実装（[format](format-functions.md#浮動小数点)）で書く。このため実装領域`unit/dateTime`は`unit/format`を必要とする（ビルドグラフの辺が1本増えた）。`%s`の`%.3f`はミリ秒の整数から書く（9999年までの値では同じ文字列になる）。
- 現在時刻は以前と同じくhostが文ごとに渡す時計を使う。`now`・`subsec`の時刻の値・引数のない呼び出しが読む。
- `unixepoch()`の結果の型は、時刻の値が`'subsec'`の文字列（列などの値はTEXT / BLOBになりうるとき）でもREALを含める。`typeof(unixepoch('subsec'))`は`real`。

### 明示拒否

版で結果が違う呼び出しと、ホストの時間帯が要る呼び出しは、NULLや片方の版の値を返さずに失敗する。NULLの引数があるときは先にNULLを返す。

| 形 | エラー |
| --- | --- |
| 解析できた時刻の時が24（時刻の値、`±HH:MM`、`±YYYY-MM-DD HH:MM`） | `unsupported SQL: hour 24 differs across SQLite versions` |
| 3.54.1が受け付ける`end of day / month / year` | `unsupported SQL: end of day, month or year differs across SQLite versions` |
| マイナス付きの`weekday`で、片方の版だけが受け付けるか、日付がその曜日でない | `unsupported SQL: weekday with a minus sign differs across SQLite versions` |
| 解析できた時刻の小数秒の桁がdoubleを溢れ、秒がNaNになる | `unsupported SQL: a fraction of a second beyond a double's range differs across SQLite versions` |
| `localtime` | `unsupported date and time modifier: localtime` |
| UTCと分からない時刻の`utc` | `unsupported date and time modifier: utc` |

`utc`は、`now`・`Z`・時差（`+00:00`を含む）を書いた時刻・前の`utc`の後では何もしない修飾子として受け付ける。時が24でも`24:00`のユリウス日は両版で同じだが、書き出す日付と時刻が違うので一律に拒否する。マイナス付きの`weekday`で日付が既にその曜日なら、両版とも何もしないので受け付ける。小数秒のNaNは、後の`start of day`などで両版が同じ値になる場合も拒否する。どれも本家がNULLを返す呼び出しも拒否することがある（拒否の後の修飾子でNULLになるときなど）。

## 測定

**サイズ**（[記録](size-budget.md)）: 日時関数を持つruntimeは、full JS +6.2 KB（0.51%）・Brotli +2.2 KB、Wasm +8.2 KB（0.77%）・Brotli +2.0 KB。defined・AOTも同じ程度（JS +6.3 KB、Wasm +7.6〜8.0 KB）。日時関数を持たない`baseline`と`aot-crud`は変わらない。

**速さ**: 2万行の表を読む1文（JS、15回の中央値）。`datetime(at)`は114 msから67 ms、`datetime(at, '+1 day', 'start of month')`は128 msから115 ms、`strftime('%Y-%m-%d %H:%M:%S', at)`は231 msから168 ms、`julianday(at)`は88 msから62 ms、`unixepoch(jd)`は86 msから36 ms、`date(jd, '+3 months')`は118 msから83 ms。

## 検証

[テスト](../../tests/sqlike-datetime.test.ts)で本家と比べる。

- 6経路（SQLike JS / Wasm、AOT JS / Wasm、defined JS / Wasm）の24文と5行の表: 時刻の値の形（区切り、時差、時刻だけ、小数秒と長い小数秒、数とその文字列、BLOBとNUL、年の範囲、月末を越えた日）、NNN単位（月・年と`floor` / `ceiling`、丸め、上限）、`±HH:MM`・`±YYYY-MM-DD`、`start of`・`weekday`、`auto` / `julianday` / `unixepoch` / `subsec`、UTCの時刻の`utc`、知らない修飾子とNULL、`strftime`の全ての変換・知らない変換・引数なし、`subsec`の出力、結果の型、列から読む値。
- 両版の一致: 上の全ての文で本家Node（3.53.4）と公式SQLite WASM（3.54.1）が同じ結果になること。
- 拒否: 版で違う9文が実際に両版で違うこと、小数秒がdoubleを溢れる3文のうち2文がx86-64で両版で違い、`start of day`の1文は同じこと、時間帯の4文を本家が受け付けること、全16文が6経路で上の文言で失敗すること。
- 時計: 固定した時計で`date()`・`time()`・`'NOW'`・`'subsec'`・`unixepoch()`・`strftime('%s %f')`・`julianday('now')`・`'now', 'utc'`。
- 擬似乱数の比較: 時刻の値・0〜3個の修飾子・`strftime`の書式を乱択した3,000呼び出しを、本家の両版とSQLike JS / Wasmで比べる。両版が同じならSQLikeは同じ値か上の拒否、違えば上の拒否で、同じ値が8割を超えること。テストと別に、同じ方法の24,000呼び出しで値の違いは0、両版が違う呼び出しは全て拒否した。冒頭の3,000呼び出し（本家3.53.4だけと比べる以前の方法）では、違うのは55件で、全て3.54.1が受け付けるマイナス付きの`weekday`の拒否。

## 残る差

- **時間帯**: `localtime`と、UTCと分からない時刻の`utc`は拒否する。ホストの時間帯の規則を移植していないため。
- **`timediff()`**: 未実装（`unsupported SQL function or arity`）。
- **版差の拒否**: 時の24・`end of`・マイナス付きの`weekday`・doubleを溢れる小数秒は、両版が同じ値を返す場合の一部も拒否する。
- **純粋でない関数の禁止**: 本家はCHECK・索引の式・生成列で`now`などを使うとエラーにする。SQLikeは以前と同じく日時関数を索引の式に使えない。
