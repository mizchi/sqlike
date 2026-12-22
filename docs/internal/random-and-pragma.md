# random / randomblob と PRAGMA user_version / journal_mode

2026-12-22、未リリース。関数群`random`（`random`・`randomblob`）と、`PRAGMA user_version`・`PRAGMA journal_mode`を追加した。baseline / fullで使え、固定catalogのAOT / definedは関数を使うときだけ残す。以前はいずれも未対応として拒否していた。PRAGMAの値の構文も本家の文法に合わせた（下記）。

```sql
SELECT typeof(random()), length(randomblob(16)), lower(hex(randomblob(16)));
CREATE TABLE token(id INTEGER PRIMARY KEY, v BLOB DEFAULT (randomblob(8)));
PRAGMA user_version = 3;      -- 以後 PRAGMA user_version は 3
PRAGMA journal_mode = WAL;    -- memory（本家の:memory:と同じ）
```

## 乱数源

- [random_source.mbt](../../packages/sqlike/src/full/random_source.mbt)は本家の`random.c`と同じChaCha20の鍵流を作る。44 byteの種を状態の語4〜14へ写し、語12を15へ移して12を0にする。block counterは各blockの前に増やし（桁上がりは語13へ）、64 byteのblockを末尾から読む。
- 種はhostが渡す。[sqlike-random.ts](../../src/sqlike-random.ts)の`seedRandom`がWeb Cryptoの`getRandomValues`で44 byteを得て、runtimeの`database_seed_random` / `aot_seed_random` / `defined_seed_random`へ16進で渡す。imageを開く・復元する前と、各文の実行前（時計の設定と同じ所）に試し、runtimeのinstanceごとに一度だけ鍵を入れる。instanceは種の書き出し関数で見分ける。接続ごとにruntimeの関数を写したwrapperを作っても、同じ関数なら鍵は1つ（鍵を入れ直すと乱数の列が始めからになる）。Cloudflare Workersはmodule評価時の乱数を禁じるため、`getRandomValues`が失敗したときは鍵を入れず、次の文の前に試し直す。
- 乱数源はruntimeのinstanceごとに1つで、その接続と複製が共有する。transactionの取消・snapshot・imageの保存の対象にならない（本家の`sqlite3Prng`と同じ）。種のないruntimeでは`random()`と`randomblob()`が`unsupported SQL: random() needs a random seed from the host`で失敗する（呼び出しを評価しない文は成功する）。実験的なnative AOT（`experimental-aot-typed`）も`seed_random`を書き出し、`openNativeCompiled`が種を渡す。
- 同期では、ローカルと正本で値が変わる。[同期の扱い](development.md)のとおり、結果が変わった操作は正本の試行を取り消して保留する。キーなどはクライアントで決めてbindする。

## random() / randomblob()

- `random()`は64 bit整数を返す。負の値は`-(v & INT64_MAX)`にするため、`-9223372036854775808`は返さない（本家と同じ）。
- `randomblob(N)`のNは`sqlite3_value_int64`と同じ変換で読む：NULL・`'abc'`・`x'01'`は0、`2.7`は2、`'3'`は3。1未満は1 byteにする。10億を超えると本家と同じ`string or blob too big`、64 MiBを超えると`unsupported SQL: randomblob() larger than 64 MiB`（SQLikeの値の上限）で失敗する。
- 引数の数の誤りは本家もprepare時に失敗する。文言はSQLikeの`unsupported SQL function or arity`。
- 本家と同じく決定的でない関数として扱う：生成列・式索引・部分索引のWHEREには置けない（文言は異なる）。DEFAULT・view・trigger・CTASでは使える。`ALTER TABLE … ADD COLUMN … DEFAULT (random())`は、行がある表では本家と同じ`Cannot add a column with non-constant default`で失敗し、空の表では成功する。
- CHECK制約には置けない（本家は置ける）。SQLikeはimageの復元とdeltaの再生で格納済みの行をCHECKで検査し直すので、乱数を引き直すと書込時に通った行を拒み、DBを開けなくなる。CREATE TABLE・ALTER TABLE ADD COLUMN・SQLiteファイルの取込・imageの復元を`unsupported random() in a CHECK: SQLike checks stored rows again when it restores them`（`randomblob()`も同様）で明示拒否し、表は作られない。imageの読込は乱数を呼ばない（DEFAULTは行の挿入時だけ計算する）。
- WHEREの項を走査の前に試す規則（`constant_term`）、HAVINGの項の移動（`having_to_where`）は、以前から`random`・`randomblob`を除いている（[評価の順序](evaluation-order.md)）。

## 評価の回数

本家は呼び出しを書かれた場所ごとに評価する。値は毎回変わるため、どこで何回評価するかが結果に出る。本家の2つの書き換えがその場所を動かす。

- **相関しないsubqueryは文の実行に1回**（OP_Once）。`SELECT (SELECT random()) FROM t`は全行に同じ値を返す。INSERT / UPDATE / DELETEで使っていた文1回のframe（[subquery_once.mbt](../../packages/sqlike/src/full/subquery_once.mbt)）を、乱数を呼ぶSELECT文にも入れる（[random_statement.mbt](../../packages/sqlike/src/full/random_statement.mbt)の`random_select_rows`）。文のSELECT・INSERT SELECT・CTAS・UPDATE FROMのFROM・trigger本体のSELECTが対象で、相関するsubqueryの中の相関しないsubqueryも1回。UPDATE FROMは全ての代入を最初の書込の前に計算するので、SETの相関しないsubqueryも1回にする（`UPDATE t SET r=(SELECT random()) FROM u WHERE …`は全行に同じ値）。乱数を呼ばないSELECTは、1回でも行ごとでも結果が同じなので従来の評価のまま。
- **FROMのsubquery・view・CTEの平坦化**（flattenSubquery）は、結果列の式を読む場所ごとに写す。`SELECT r, r FROM (SELECT random() AS r)`は本家では2つの値になり得る。SQLikeは平坦化しないため、こうした文を明示拒否する：
  - 対象は、本家が平坦化し得るFROMの項（集約・DISTINCT・window・UNION ALL以外のcompound・再帰CTEでないもの）の、乱数を呼ぶ結果列。subqueryで呼ぶ列、そうした列をさらにFROMから読む列も含む。UNION ALLのcompoundは、どこかで乱数を呼べば全列を対象にする。
  - 1つのSELECTがその列を2回以上読むと、`unsupported SQL: SQLite may compute random() again at each read of column r`で失敗する。結果列・`*`・WHERE・ON・USING・NATURAL・GROUP BY・HAVING・windowの引数・subquery・UPDATE FROMのSETとRETURNINGを数える。
  - ON・WHERE・GROUP BY・HAVING・ORDER BYの式（その中のsubqueryを含む）の修飾のない名前が結果列のAS名に当たるときは、その結果列の式も数える。本家のresolveAliasはAS名へ式を写すため、`SELECT r AS x FROM (SELECT random() AS r FROM t) WHERE x > 0`・`… ORDER BY x + 0`・`… JOIN u ON x <> 0`も同じ列を2回評価する。
  - GROUP BYとORDER BYの項は、結果列を指す（列番号・AS名・同じ式・`*`の列）ときは数えない。本家もgroupやsorterの値を結果列に使い、並びは表示する値の順になる（`SELECT r AS x, count(*) FROM (…) GROUP BY x`の`x`は各groupの値）。`ORDER BY -r`・`ORDER BY r COLLATE nocase`のように別の式なら数える。GROUP BYの修飾のない名前はAS名より先にFROMの列を指すので、乱数を呼ぶFROMの列と同じ名前のAS名（`SELECT 1 AS r, r + 1 FROM (…) GROUP BY r`）は結果列を指さない。`q.*`は`q`の列だけを持ち込み、`SELECT a.*, b.r + 0 FROM a, (…) AS b ORDER BY b.r`の項は結果列を指さない。ORDER BYの修飾のない名前は、`q.*`が持ち込む同じ名前の列をFROMの列より先に指す（resolveAsName）。`SELECT s.* FROM (SELECT random() AS r FROM t) AS s ORDER BY r`は、別のFROMの項に`r`があっても並ぶ。
  - FROMの項自身のORDER BYがその列を指すときは、読むたびに1回多く数える。平坦化でそのORDER BYは読む側へ移り、並べる値と表示する値を別に評価するため（本家の`SELECT * FROM (SELECT random() AS r FROM t ORDER BY r)`は並ばない）。
  - windowの`PARTITION BY`・`ORDER BY`・frameが乱数を呼び、文のORDER BYが乱数を呼ぶ結果列を指すwindowのSELECTも拒否する（sqlite3WindowRewriteの後、本家の結果は並ばない）。
  - 1回だけ読む文、WHEREの絞り込み（本家は決定的でない列へWHEREを押し下げない）、2回以上参照されるCTEを参照ごとに1回読む文（本家は実体化する）は拒否しない。
  - 安全側の規則なので、本家が平坦化しない形の一部も拒否する（集約の外側に包まれたLIMIT付きsubquery、2回以上参照されるCTEの1つの参照から列を2回読む文、subqueryが自身のFROMの同じ名前の列を読む文など）。名前を解決せず数えるため。拒否は文の実行前で、表は変わらない。

## PRAGMA user_version

- 値は本家の`sqlite3Atoi`（`sqlite3GetInt32`）と同じく、tokenの原文の先頭から読む：`'12abc'`は12、`' 33'`は0、`1.9`と`1e3`は1、`.5`は0、`0x10`と`'0x10'`は16、`0x7fffffff`まで（`0x80000000`は0）、`-0x10`は0、`'-5'`は-5、`2147483648`は0、`-2147483648`は可、名前（`abc`・`ON`・`DEFAULT`）は0、`"5"`・`[5]`・`` `5` ``は5。
- `PRAGMA user_version(9)`、`main.`付き、引用した名前も使える。`temp.`などmain以外のschemaは`unsupported PRAGMA schema: temp`で明示拒否する（本家の`temp.user_version`は0を返す）。
- 値は`Store.user_version`に持つ。transactionとsavepointの取消で戻り、`changes()`・schema versionは変えない。schemaの同一性（hash）にも含めない。
- 保存：JSON image（`moon-sql@1`・AOT image）と差分（全体の`sqlike-flush@1`、増分の`sqlike-flush@2`の`meta`）に、0でないときだけ`user_version`を書く。0のimageは以前と同じbyte列。以前のruntimeはこのfieldを無視して開き、次の保存で値を落とす。SQLite fileの読込はheaderのoffset 60（符号付き4 byte big endian）を読み、書出し・増分ページもそこへ書く。catalogのbinary schemaは対象外（常に0）。
- Durable Objectのadapterは、実workerd自体が禁じるため従来どおり明示拒否する（[DOのSQL](do-consumer-sql.md)）。固定catalogは読むPRAGMAだけを置け、`PRAGMA user_version = …`はbuild時に`runtime query catalog cannot contain DDL or writable PRAGMA`で拒否する。

## PRAGMA journal_mode

本家の`:memory:`と同じく、読むときも、どの値を設定するときも（transaction中も）`memory`を1行返す。`PRAGMA journal_mode = NULL`は構文エラー。`temp.`はuser_versionと同じく明示拒否する。

## PRAGMAの値の構文

[parser.mbt](../../packages/sqlike/src/full/parser.mbt)の`Parser::pragma`を本家の`parse.y`に合わせた。値は`= v`か`(v)`で、数（符号付き）、文字列、名前、`ON`・`DELETE`・`DEFAULT`を受け付け、tokenの原文のまま渡す。`5 + 1`・`(1+1)`・`x'31'`・`NULL`・parameter・予約語（`select`等）・`1_000`は本家と同じく構文エラー（文言は異なる）。`PRAGMA table_info = t`は`table_info(t)`と同じ。`integrity_check(t)`・`quick_check(t)`の値も表名で、読むだけのPRAGMAのまま（固定catalogに置ける）。

`foreign_keys`・`defer_foreign_keys`・`recursive_triggers`の値は`sqlite3GetBoolean`と同じく読む：数字で始まる値は整数の下位8 bit（`256`はoff）、`on`・`yes`・`true`はon、それ以外（`-1`を含む）はoff。

## 関数群と生成コード

関数群`random`は[runtime-capabilities.json](../../src/runtime-capabilities.json)と[build graph](../../src/sqlike-build-graph.json)の`function/random`（`CAP_FUNCTION_RANDOM`）にある。使わないcatalogのruntimeからは乱数源・評価回数の検査・SELECTへの文1回のframeを除去する。種の書き出しは常に残し、hostは関数群の有無を見ずに種を渡す。関数群のないruntimeでは種を読まずに`{}`を返す。

`select_rows`などの分岐は`CAP_FUNCTION_RANDOM`を条件の先頭に置く。`depth == 0 && CAP_FUNCTION_RANDOM && …`の順ではWasm-GCの出力が検査を残した（JSはminifierが畳む）。

[size-budget.json](../../size-budget.json)の記録（main 7435390）からの増分：

| 成果物 | minified / raw | Brotli |
| --- | ---: | ---: |
| full/js | +26,649 B (+2.53%) | +4,870 B (+2.55%) |
| full/wasm | +20,575 B (+2.20%) | +6,325 B (+2.21%) |
| aot/js（全関数） | +25,211 B (+2.77%) | +4,415 B (+2.67%) |
| aot/wasm（全関数） | +20,371 B (+2.49%) | +6,206 B (+2.49%) |
| aot-crud/js（random不使用） | +761 B (+0.15%) | +181 B (+0.19%) |
| aot-crud/wasm（random不使用） | +1,808 B (+0.40%) | +447 B (+0.31%) |

関数群を使うruntimeの増分の大半（未minifyのJSで約70 KB中の約7割）は評価回数の検査で、乱数源が約12 KB、PRAGMAの値の構文が約9 KB。使わないruntimeに残るのは種の書き出しと`user_version`の保存。検査の式の走査は1つの訪問関数（`random_visit`）にまとめた。

## テストと残る差

[6経路差分・評価回数・拒否時の非変更・PRAGMAの値と保存](../../tests/sqlike-random-pragma.test.ts)、[関数群の独立選択](../../tests/sqlike-catalog-profile.test.ts)、[PRAGMAの結果型](../../tests/sqlike-describe.test.ts)を用意した。乱数は本家の`random.c`の手順をTSで書いた参照と、固定した種で値を照合する（JS / Wasm / 再鍵入れ / blockの境界）。

残る差：

- 平坦化に関する安全側の拒否（上記）。`WITH … AS [NOT] MATERIALIZED`は以前から構文として未対応。
- `temp.`のuser_version / journal_mode、`pragma_user_version`などPRAGMAの表値関数、`schema_version`への書込は明示拒否。
- 引数の数・生成列・索引・PRAGMAの構文エラーの文言。
- 乱数の値そのもの（種がhostごとに異なる）。
