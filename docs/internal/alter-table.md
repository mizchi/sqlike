# ALTER TABLE

`ALTER TABLE … RENAME TO / RENAME COLUMN / ADD COLUMN / DROP COLUMN`を、本家SQLite 3.53.4 / 3.54.1（`alter.c`）と同じ順序で検査し、同じSQL文に書き換え、同じ文言で失敗させる。両版はこの範囲で同じ結果を返す。

## 検査の順序

| 文 | 順序（最初に当たったものの文言） |
| --- | --- |
| 共通 | `no such table: X`（schemaは書いたまま`no such table: main.X`。`main` / `temp`以外のschemaと、schema表のない`temp.X`もこの文言）→ schema表は`table N may not be altered`。Nは`sqlite_master` / `sqlite_schema`なら`sqlite_master`、`sqlite_temp_master` / `sqlite_temp_schema` / `temp.sqlite_master`なら`sqlite_temp_master`、AUTOINCREMENTの表があるときの`sqlite_sequence`なら`sqlite_sequence` |
| RENAME TO | 新しい名前の衝突（表・view・索引・schema表。triggerは数えない。tempのschema表はtempのschema表の名前とだけ衝突する）`there is already another table or index with this name: X` → schema表 → 予約名`object name reserved for internal use: X` → viewは`view v may not be altered` → view・triggerの事前検査 → 書き換え → 読み直しと検査。衝突をschema表より先に調べるため、`ALTER TABLE sqlite_master RENAME TO t`は表`t`があれば衝突の文言になる |
| RENAME COLUMN | viewは`cannot rename columns of view "v"` → `no such column: "a"` → view・triggerの事前検査 → 書き換え → 読み直し（重複は`error in table t after rename: duplicate column name: b`）。`RENAME COLUMN a TO a`は成功する |
| ADD COLUMN | viewは`Cannot add a column to a view` → `duplicate column name: A` → PRIMARY KEY → UNIQUE → 行がある表だけ: 外部キーを有効にしたREFERENCESと非NULLのDEFAULT → NOT NULLでDEFAULTなし → 定数でないDEFAULT（定数はliteral・単項±・CASTだけ）→ STORED → 読み直し → quick check |
| DROP COLUMN | viewは`cannot drop column from view "v"` → `no such column: "a"` → `cannot drop PRIMARY KEY column: "a"` → `cannot drop UNIQUE column: "a"`（列の制約だけ。表の制約のUNIQUEは読み直しで失敗する）→ `cannot drop column "a": no other columns exist` → 事前検査 → 書き換え → 読み直しと検査 |

- 事前検査はschemaのviewとtriggerを準備し、失敗を`error in view v: msg` / `error in trigger tr: msg`で返す。ない表は`no such table: main.z`になる。ADD COLUMNは事前検査も事後のview・triggerの検査もしない。
- 読み直しと事後の検査の失敗は`error in {table|index|view|trigger} {名前} after {rename|drop column|add column}: msg`で返し、schemaを文の前に戻す。読み直しはschemaのhashの順序（[foreign_key_check](foreign-key-check-order.md)）も本家と同じく進める。
- ADD COLUMNのquick checkは、列にCHECKがあるか、NOT NULLの生成列か、STRICTの表のときに行ごと・列ごとに、NOT NULL、STRICTの型（`type mismatch on DEFAULT`）、CHECK（`CHECK constraint failed`）の順で調べる。CHECKが読む`rowid`はその行の本当のrowidで、ADD COLUMNの後の書き込み・イメージの読み込み・永続化の検査でも同じ。
- ADD COLUMNの定義は、書いた文字列のまま`CREATE TABLE`の閉じ括弧の前に入る。末尾の`-- comment`は閉じ括弧を隠し、本家と同じく`error in table t after add column: incomplete input`で失敗する。

## 書き換え

名前の解決は本家の`renameColumnFunc` / `renameTableFunc`に合わせ、SQL文の該当tokenだけを置き換える。

- 表の新しい名前は常に`"…"`で囲む。列の新しい名前は、ALTERに書いた名前と元のtokenの両方が引用なしの場合だけ引用しない。
- INTEGER PRIMARY KEYの列の名前を変えると、その表を指す`rowid` / `oid` / `_rowid_`（triggerの`new.rowid`を含む）も新しい名前に変わる。
- ORDER BYの項は、COLLATEの下にあってもAS名を先に読み、AS名なら書き換えない。compoundのORDER BYの項は、その名前を結果に持つ最初のarmで解決する。
- `true` / `false`は、その名前の列が見えるところでは列を読む（本家の`sqlite3ExprIdToTrueFalse`は名前の解決に失敗したときだけ真偽値にする）。その列の名前を変えると`true`も書き換わる。
- 表の定義の列の区切りは、文字列や引用付きの名前の中の`(` `)` `,`を数えない。外部キーの`NOT DEFERRABLE`のようなkeywordは、表や列の名前と同じ綴りでも構文として読む。triggerのUPSERTの`excluded.x`は、表の名前を変えると新しい表の名前に変わる。
- USINGで結合するviewは、片方の列の名前を変えると`error in view v after rename: cannot join using column x - column not present in both tables`で失敗する。
- triggerの本体の`UPDATE o AS x … x.col`があると、本家は（どの表に対しても）RENAMEとDROP COLUMNを`error in trigger tr: no such column: x.d`で拒否する。SETをWHEREより先に調べる。ADD COLUMNとtriggerの実行は成功する。SQLikeもこれを再現する。
- 索引の式と部分索引の条件は、表にない列（rowidを含む）を、式のどこにあっても他の検査より先に`no such column: x`で拒否する。DROP COLUMNの後の索引の失敗はこの文言になる。
- 生成列を持つ表（生成列どうしの参照を含む）のRENAME / DROP COLUMNとVIRTUAL生成列のADD COLUMNも同じ規則で扱い、生成値を読み直し後に計算し直す。

## triggerの本体の名前

triggerの本体とWHENは、triggerの表の行を`new.x` / `old.x`としてだけ読む。修飾のない`x`はその文のFROMにある表の列で、なければ`no such column: x`で失敗する。SQLikeは修飾のない名前もtriggerの行から読んでいたため、本家が失敗する書き込みを成功させ、本家が事前検査で拒否するALTERも成功させていた。FROMの表の別名が`new` / `old`でも、修飾のない名前はその表の列を読む。

## 検証

[テスト](../../tests/sqlike-alter-table.test.ts)は、同じ文を本家とSQLikeのJS / Wasmで実行し、各ALTERの成否と文言、その後の文の結果、schemaのSQL文・`table_info`・全ての表とviewの行を比べる。

- 名前の検査: ない表、schema表（`sqlite_sequence`とtempのschema表を含む）、衝突（schema表の名前を変える場合を含む）、予約名、view、`RENAME COLUMN a TO a`、大文字小文字だけ違う重複。
- 書き換え: CHECK・部分索引・式の索引・外部キー・相関subquery・CTE・compound・JOIN・window・GROUP BY / HAVINGを使うview、triggerのWHENと本体、引用付きの列名。名前を変えた後の書き込みでtriggerが新しい名前を使うこと。
- INTEGER PRIMARY KEYとrowid、UPSERTの`excluded`、USINGのview、triggerのUPDATEの別名。
- 失敗の後: 事前検査・読み直しの失敗でschemaと行が変わらないこと、transactionの中のALTERのROLLBACK。
- ADD COLUMN: 定義の検査の順序、行がある表だけの検査、quick check（CHECK、NOT NULLの生成列、STRICTの型）、STRICTの型名の検査。
- DROP COLUMN: 列・PRIMARY KEY・UNIQUE・最後の列の検査、表の制約・生成列・索引が使う列、生成列の連鎖。
- triggerの本体の名前は[triggerのテスト](../../tests/sqlike-trigger.test.ts)で、本体の各文とWHENについて本家と比べる。

調査では、表・索引・view・trigger・外部キー・CHECK・引用付きの名前・STRICT・WITHOUT ROWID・AUTOINCREMENT・コメント・生成列を持つ14種類のschemaと、21個のviewと4個のtriggerを持つschemaに各ALTERの文を当て、個別の場合を加えた892の場合を本家と比べた（後者はALTERの後の書き込みと問い合わせの結果も比べる）。直す前は当時の852の場合のうち558が違った。残りは下の18で、両版で同じ。

## 残る差

- **構文エラーの文言**: `ALTER TABLE t RENAME TO u.v`は本家が`near ".": syntax error`、SQLikeは`unsupported or trailing SQL: .`。括弧のない`DEFAULT CAST(…)`は本家が`near "(": syntax error`、SQLikeは`SQL DEFAULT expression requires parentheses`。どちらも失敗する。
- **未対応として拒否するもの**: 空の表への`ADD COLUMN … STORED`（STORED生成列が未対応）は、本家は成功する。行がある表では本家と同じ文言で失敗する。`ADD COLUMN … DEFAULT (random())`は[random](random-and-pragma.md)の追加で本家と同じになった（空の表は成功、行がある表は`Cannot add a column with non-constant default`）。`PRAGMA legacy_alter_table`は未対応で拒否する。
- **ダブルクォートの名前**: どこにも解決しない`"x"`は両方とも失敗するが、本家（文字列literalとして読む扱いを切ったNodeのbuild）は`no such column: "x" - should this be a string literal in single-quotes?`、SQLikeは`no such column: x`。ALTERに限らずSELECTやCREATE INDEXでも同じ。SQLikeの式は名前の引用の有無を持たない。
- **ALTERの外の差**: SQLikeは`sqlite_sequence`の表を持たず、viewの`PRAGMA table_info`は行を返さない。
