# 書き込みの外部キーの検査

2026-12-23、未リリース。書き込みの外部キーの検査を、本家と同じく文の準備で行うようにした。本家は行を読む前に、文の外部キーの検査・外部キーの動作・triggerをcompileする。そのため、親の表がない外部キーや、親にkeyのない外部キー（`foreign key mismatch`）で文が失敗するかどうかは、文の形だけで決まり、行の数によらない。SQLikeは、子に書く文を全て親の表がないことで失敗させ、keyのない親は行を調べる時にだけ見つけていた。実装は[foreign_key.mbt](../../packages/sqlike/src/full/foreign_key.mbt)の`prepare_foreign_write`と、[trigger.mbt](../../packages/sqlike/src/full/trigger.mbt)の`prepare_write_program`。表・画像・catalogの形式は変わらない。

```sql
CREATE TABLE p(id INTEGER PRIMARY KEY);
CREATE TABLE c(x REFERENCES p, z);
INSERT INTO c VALUES(NULL, 0);
DROP TABLE p;            -- 子のkeyがNULLだけなので、外部キーを有効にしても通る
UPDATE c SET z = 1;      -- 本家・現在: 成功 / 以前: no such table: p
UPDATE c SET x = NULL;   -- 本家・現在: no such table: main.p / 以前: no such table: p
CREATE TABLE q(id INTEGER PRIMARY KEY);
CREATE TABLE r(x REFERENCES p, y REFERENCES q ON DELETE CASCADE);
DELETE FROM q WHERE 0;   -- 本家・現在: no such table: main.p（CASCADEがrに書く） / 以前: 成功

CREATE TABLE a(id INTEGER PRIMARY KEY, k);
CREATE TABLE b(x REFERENCES a(k));   -- kにUNIQUEがない
DELETE FROM a WHERE 0;   -- 本家・現在: foreign key mismatch - "b" referencing "a" / 以前: 成功
```

## SQLiteの規則

3.53.4の`fkey.c`・`insert.c`・`update.c`・`delete.c`・`trigger.c`を読み、外部キーを有効にした本家Node（3.53.4）で確かめた。

- **子の側**（`sqlite3FkCheck`）: 表の外部キーを`pFKey`のlistの順に調べ、最初の失敗で止まる。listは定義の逆順なので、最後に定義したものが先。親の表がなければ`no such table: main.<REFERENCESに書いた名前>`で失敗する。親がview・schema表のとき、またはkeyがないときは`foreign key mismatch - "<子>" referencing "<親>"`で失敗する（名前の`"`は二重にする）。keyがないとは、列がない、主キーがない、同じ列とcollationのUNIQUEがないこと。UPDATEは、書く列（その列を読む生成列を含む）を含まない外部キーを飛ばす。ただし表自身を指す外部キーは飛ばさない。
- **親の側**: 表を指す外部キーを`sqlite3FkReferences`の順に辿り、親のkeyを探す。
  - DELETEは全てを辿る。
  - UPDATEは、指される列を書く外部キーだけを辿る。列を書かない外部キーでは主キーの列。
  - INSERTは、1行だけを書く文では即時の外部キーを飛ばす。次の場合は全てを辿る。
    - VALUESが複数行の文、SELECTの文、RETURNINGのある文。
    - INSERT triggerを起こす文、keyのある表へのREPLACE。
    - triggerを起こすUPDATEを持つupsert。
    - triggerの中のINSERT、`defer_foreign_keys`の下のINSERT。
  - 遅延の外部キーはINSERTでも常に辿る。
- **UPDATE**: 子のkeyの列も、指されるkeyの列も書かなければ、外部キーを何も調べない（`sqlite3FkRequired`）。調べるときは`sqlite3FkOldmask`が表を指す外部キーを全て探す。そのため、他の子のkeyを変えるUPDATEでも、keyのない親は`foreign key mismatch`になる。
- **外部キーの動作**（`fkActionTrigger`）: 次のように子への文として、文と一緒にcompileする。RESTRICTとNO ACTIONは何もcompileしない。動作の文も同じ検査とtriggerを持つ。
  - ON DELETE CASCADEは子のDELETE。
  - SET NULL・SET DEFAULT・ON UPDATE CASCADEは、子のkeyの列のUPDATE。
- **trigger**: 文が起こし得るtriggerを全てcompileし、その中の文も再帰的にcompileする。BEFORE / AFTERのどちらも含み、WHENの値によらない。UPDATE OFは、書く列が重なるものだけ。各triggerは一度だけcompileする。REPLACEが消す行のDELETE triggerは、`recursive_triggers`のときだけ。
- **ON CONFLICT**: 文の`OR REPLACE`などは、triggerの中の文にも及ぶ（`codeTriggerProgram`）。triggerの中の普通のINSERTも、REPLACEとして消す行の外部キーの動作とtriggerを持つ。
- **順序**: 名前（SET・WHERE・列）を解決してから外部キーを調べる。INSERTは値の数（VALUESとSELECTの列の数）も先に調べる。triggerは新しいものから先にcompileする。UPDATEとDELETEは全てのtriggerを先にcompileし（`sqlite3TriggerColmask`）、外部キーの動作をその後にする。INSERTはBEFOREのtriggerを先に、AFTERのtriggerを後にcompileする。文自身の失敗は、triggerや動作の中の失敗より優先する。triggerや動作の中では、最初の失敗が残る。
  - triggerの本文は文ごとに、その文の名前と外部キーを調べ、その文が起こすtriggerと動作をcompileしてから、次の文に進む（`codeTriggerProgram`）。
  - 外部キーの動作は、表を指す子のうち新しいものから先にcompileする（`sqlite3FkReferences`のlistは、子を作るたびに先頭に足す）。1つの子の中では、最後に定義した外部キーが先。

## SQLikeの対応

- **外部キーの検査**: `prepare_foreign_write`は、書き込みを`ForeignWrite`（`InsertRows`・`UpdateColumns`・`DeleteRows`）で表し、上の規則で子と親のkeyを調べる。
  - `check_foreign_parents`が子の側を調べ、`foreign_key_located`がkeyの有無を判定する（`unique_keys`に同じ列の集合があるか）。
  - INSERTが全てを辿るかどうかは`insert_write`が決める。UPDATEの書く列は`update_write` / `changed_columns`が決め、生成列を加える。
- **呼ぶ位置**: 名前を解決した後、行を読む前に呼ぶ。
  - UPDATE: `prepare_update`のtemplateの後。
  - DELETE: RETURNINGの後。
  - INSERT: 値の式と値の数の後、SELECTを動かす前。
  - preparedの文: `prepare_update` / `prepared_names`。
- **文のprogram**: `prepare_write_program`は、文が起こすtriggerと外部キーの動作（`foreign_write_actions`）を本家の順に辿り、各triggerと動作を一度だけ準備する。
  - triggerの本文は`prepare_trigger`が文ごとに名前と外部キーを検査し、その文の書き込みを再帰的に準備してから次の文に進む。
  - 外部キーの動作は、`foreign_children`の順（schemaのrecordの新しい順）で子を辿り、子の中では外部キーを定義の逆順に辿る。
  - 本文のINSERTには、実行時の`insert_rows`と同じく外側のON CONFLICTを及ぼす。
  - triggerの中で動く文は、自分が起こすtriggerだけを準備する。他のtriggerと動作は、文を起こした側が準備している。
- **準備の再利用**: 本家はprepared statementにprogramを持つが、SQLikeは書き込みのたびに準備する。そのため`prepare_program_once`が、UPDATE・DELETEの外部キーの検査とprogram、INSERTのprogramを、次の組ごとに一度だけ準備する。
  - 組: 表、書く列（INSERTはON CONFLICTとupsertの列）、`foreign_keys` / `defer_foreign_keys` / `recursive_triggers`、外側のON CONFLICT。
  - schemaの変更（`schema_changed`）とROLLBACK / ROLLBACK TOで全て忘れ、失敗した準備は覚えない。triggerの中で動く文は毎回準備する。
  - 再利用しないと、30段のON DELETE CASCADEを持つ表の、行のないDELETEが1文16 µsから104 µsになった。再利用すると、行のないDELETE（2万回、JS）はmainと誤差の範囲（10.2〜10.8 µs）。
- **文言**: 文の後の外部キーの検査（`foreign_key_errors`）の文言も本家に揃えた。以前は`foreign key mismatch: c`と`no such table: p`だった。この検査は後に、文が書く行ごとに違反を数える方法（[外部キーの違反の数え方](foreign-key-counters.md)）に置き換え、`foreign_key_errors`は`PRAGMA foreign_key_check`だけが使う。
- **keyのない親のUPDATE**: keyのない親のUPDATEは、外部キーの動作でkeyが変わらないものとして扱う。本家はこのUPDATEで外部キーを調べず、keyを書けば上の規則で失敗する。以前は行の後で`foreign key mismatch`で失敗していた。
- **以前の検査**: 子に書く文を全て失敗させていた`prepare_foreign_table`は`check_foreign_parents`に置き換え、binary catalogの読込だけが使う。
- **機能のないbuild**: `FEATURE_FOREIGN_KEYS`と`FEATURE_TRIGGERS`のないbuild（aot-crud）では、準備は何もしない。
- **サイズ**: [記録](size-budget.md)（main 5fae8e2）からの増分は下の表の通り。外部キーとtriggerのないaot-crudは0.3%。

| 成果物 | minified / raw | Brotli |
| --- | ---: | ---: |
| full/js | +10,302 B (+0.95%) | +1,650 B (+0.84%) |
| full/wasm | +8,336 B (+0.87%) | +1,999 B (+0.68%) |
| baseline/js | +10,558 B (+1.33%) | +1,774 B (+1.19%) |
| baseline/wasm | +6,646 B (+0.93%) | +1,800 B (+0.81%) |
| aot-crud/js | +1,541 B (+0.32%) | +321 B (+0.35%) |
| aot-crud/wasm | -262 B (-0.06%) | +94 B (+0.07%) |

増分の大半は、triggerと動作を辿る`prepare_write_program`、`prepare_foreign_write`、`foreign_write_actions`、`check_foreign_parents`。準備の再利用はfull JSで約1.2 KB。子の側の検査を1つの関数にまとめ、外部キーのないbuildで準備を畳むようにして、aot-crudのJSの増分を最初の実装の3.3 KBから1.5 KBにした。

## 検証

[テスト](../../tests/sqlike-foreign-key-writes.test.ts)は、外部キーを有効にした本家と、SQLikeのJS / Wasmの動的な実行とpreparedの文で、同じ文の成否・文言と、文の後の表の内容を比べる。93例。最初の85例で、mainのSQLike（5fae8e2）は67例が違った。内訳は、本家が成功しSQLikeが失敗するもの10、本家が失敗しSQLikeが成功するもの23、文言の違い34。

- **親の表を消した子**（25）
  - 他の列のUPDATE。行のない場合、RETURNING、UPDATE FROM、UNIQUEの失敗を含む。
  - keyの列のUPDATE。INTEGER PRIMARY KEY、keyの列を読む生成列を含む。
  - DELETE、INSERT、INSERT SELECT、REPLACE、upsert。
  - 大小の違う名前、2つの親がないとき。
  - 名前の解決が先であること、子のDROP、外部キーを切った接続。
- **子に書くtrigger**（16）
  - INSERT / UPDATE / DELETEのtrigger、UPDATE OF、偽のWHEN。
  - triggerが起こすtrigger、子自身のtrigger、再帰するtrigger、読むだけのtrigger、入れ子のtriggerの名前。
  - triggerの順（新しいもの、BEFOREが先）、triggerの中のINSERTに及ぶOR REPLACE。
- **外部キーの動作**（11）: ON DELETE CASCADE・SET NULL・SET DEFAULT・RESTRICT、ON UPDATE CASCADE、2段のCASCADE、子に書くtriggerを持つ表への動作、triggerと動作の順。
- **失敗の順**（8）: 後から加えた。#29のmain（4e87b6f）のSQLikeは6例が違った。
  - INSERT SELECTの値の数と、keyのない親。VALUESの値の数。
  - triggerの本文の書き込みが起こすtriggerの失敗と、次の文の外部キー・名前の失敗。本文がINSERTとUPDATEの場合。
  - 2つの子の動作の順（子を作る順を変えた2例）。1つの子の2つの外部キーの動作の順。
- **準備の再利用**（8つの並び）: 各段の成否を本家と比べる。ROLLBACKで準備を忘れないようにすると失敗することも確かめた。
  - 親のDROPと作り直し。
  - ROLLBACK / ROLLBACK TO。準備したときのschemaが取り消される場合を含む。
  - 後から作るtriggerとそのDROP。
  - ALTER TABLE（RENAME、外部キーを持つ列のADD COLUMN）。
  - `foreign_keys` / `defer_foreign_keys`、`recursive_triggers`とREPLACE。
- **keyのない親**（33）
  - 子への書き込み。
  - 親のDELETE・UPDATE。指される列とそうでない列、他の子が指すkeyを含む。
  - 親へのINSERT: 1行、DEFAULT VALUES、2行、SELECT、RETURNING。
  - triggerのあるINSERT、遅延の外部キー、`defer_foreign_keys`。
  - OR REPLACE / OR IGNORE、upsert、triggerの中のINSERT。
  - ない列・主キーのない親・viewの親、引用符を含む名前、失敗の順、`PRAGMA foreign_key_check`。

調査では、この85例のほかに、本家とSQLikeで110の文の成否を比べた。違ったのは下の「残る差」の文と、外部キーを切って作った違反のある状態の11例。後者は[外部キーの違反の数え方](foreign-key-counters.md)で直した。[foreign_key_checkの行の順序](../../tests/sqlike-foreign-key-check-order.test.ts)のテストに、親の表を消した子の他の列のUPDATEを加えた。

## 残る差

- **未対応として拒否する構文**: `SET rowid`、`UPDATE OR REPLACE` / `OR IGNORE`、列のON CONFLICT REPLACEは、以前から明示拒否する。
- **INSERTの列名の誤り**: 本家は`table c has no column named x`、SQLikeは`no such column: x`。
- **INSERTの中の失敗の順**: upsertやREPLACEの中の失敗と、AFTER triggerの中の失敗の両方がある文では、失敗の文言が違う。本家はupsertとREPLACEを、BEFOREとAFTERのtriggerの間でcompileする。SQLikeはtriggerの後に準備する。
- ~~**既存の違反**~~: 外部キーを切って作った違反や、その状態の画像があると、関係のない書き込みも失敗していた。本家と同じく文が増やした違反だけを数えるようにした（[外部キーの違反の数え方](foreign-key-counters.md)）。
