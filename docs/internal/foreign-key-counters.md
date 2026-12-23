# 外部キーの違反の数え方

2026-12-23、未リリース。SQLikeは本家と同じく、文が書く行ごとに外部キーの違反を数え、文の終わりに数が0でなければ文を失敗させるようにした。以前は文の後に、行のある全ての表の違反を調べていた。そのため、外部キーを切って作った違反や、その状態の画像があると、関係のない書き込みも失敗した。違反とは、親のない行、親の表がない非NULLのkey、keyのない親やviewを指す行のこと。

実装は[foreign_key.mbt](../../packages/sqlike/src/full/foreign_key.mbt)の`foreign_count`・`foreign_statement_end`・`foreign_drop_table`と、[transaction.mbt](../../packages/sqlike/src/full/transaction.mbt)の数。表・画像・catalogの形式は変わらない。

```sql
PRAGMA foreign_keys = OFF;
CREATE TABLE p(id INTEGER PRIMARY KEY);
CREATE TABLE c(x REFERENCES p, z);
INSERT INTO c VALUES(1, 0);        -- 親のない行
CREATE TABLE o(a);
PRAGMA foreign_keys = ON;
INSERT INTO o VALUES(1);           -- 本家・現在: 成功 / 以前: FOREIGN KEY constraint failed
UPDATE c SET z = 1;                -- 本家・現在: 成功（keyを書かない） / 以前: 失敗
INSERT INTO c VALUES(7, 0);        -- 本家・現在・以前: FOREIGN KEY constraint failed
CREATE TRIGGER tr AFTER INSERT ON o BEGIN
  INSERT INTO c VALUES(new.a, 2);  -- 違反を1つ増やし
  INSERT INTO p VALUES(new.a);     -- 同じ文の中で1つ減らす
END;
INSERT INTO o VALUES(9);           -- 本家・現在: 成功 / 以前: 失敗
DROP TABLE p;                      -- 本家・現在: FOREIGN KEY constraint failed（c(9)の親を消す） / 以前: 成功
```

## SQLiteの規則

3.53.4の`vdbe.c`・`vdbeaux.c`・`fkey.c`・`pragma.c`・`build.c`を読み、外部キーを有効にした本家Node（3.53.4）で確かめた。

- **3つの数**
  - 文の数（`nFkConstraint`）、遅延の外部キーの数（`nDeferredCons`）、`defer_foreign_keys`の下の即時の外部キーの数（`nDeferredImmCons`）がある。
  - `OP_FkCounter`は、遅延の外部キーなら遅延の数に足す。即時の外部キーは、`defer_foreign_keys`がonなら3つ目の数に、offなら文の数に足す。
- **失敗する時点**
  - 文の終わりに、文の数が0でなければ失敗する。
  - 自動のcommit・COMMIT・一番外のsavepointのRELEASEは、遅延の2つの数の和が0でなければ失敗する。失敗したCOMMITはtransactionを残す。
  - commitとrollbackは、成否によらず2つの数と`defer_foreign_keys`を0に戻す。`PRAGMA defer_foreign_keys = OFF`も2つの数を0に戻す。
  - SAVEPOINTは遅延の2つの数を覚え、ROLLBACK TOがそれに戻す。失敗した文も、文の前の数に戻す。
- **行の数え方**（`sqlite3FkCheck`）
  - 子の側: 表の外部キーを、最後に定義したものから辿る。
    - UPDATEは、書く列を含まない外部キーを飛ばす。表自身を指す外部キーは飛ばさない。
    - 消す行: 数が0なら調べない（`OP_FkIfZero`）。keyにNULLがあれば数えない。親が見つからなければ1を引く。
    - 書く行: keyにNULLがあれば数えない。表自身を指し、行が自分を指すなら数えない。親が見つからなければ1を足す。
  - 親の側: 表を指す外部キーを`sqlite3FkReferences`の順に辿る。UPDATEは、指される列を書く外部キーだけを辿る。
    - 消す行: その行を指す子の数を足す。表自身を指す外部キーでは、その行自身を除く。
    - 書く行: 数が0なら調べない。0でなければ、その行を指す子の数を引く。
  - 1行のINSERT（[条件](foreign-key-writes.md#sqliteの規則)）では、即時の外部キーの親がなければ、数えずにその場で失敗する（`OP_Halt`）。表を指す即時の外部キーも辿らない。
  - UPDATEは、子のkeyも指されるkeyも書かなければ数えない（`sqlite3FkRequired`）。
  - 数は行を書く順に変わる。そのため、DELETEとUPDATEの対象の順（[規則](write-order.md)）で、文の成否が変わることがある。
- **3つの比べ方**
  - 子から親を探すとき（`fkLookupParent`、`PRAGMA foreign_key_check`も）: 子の値に親の列のaffinityを当て、親の索引のcollationで探す。INTEGER PRIMARY KEYを指すなら、値を整数にしてrowidで探す（`OP_MustBeInt`）。
  - 親から子を数えるとき（`fkScanChildren`）: `親 = 子`で比べる。どちらかの列のaffinityが数値ならば両方をNUMERICにし、そうでなければ変換しない。collationは親の列のもの。INTEGER PRIMARY KEYを指すならrowidで比べる。
  - 外部キーの動作のWHERE（CASCADE・SET NULL・SET DEFAULT・RESTRICT）: 親の古い値に子の列のaffinityを当て、親の列のcollationで比べる。
- **RESTRICT**: `defer_foreign_keys`の下では即時に失敗させず、数に任せる。
- **DROP TABLE**（`sqlite3FkDropTable`）: 外部キーが有効で次のどちらかのとき、表を消す前に`DELETE FROM t`を行う。
  - 表を指す外部キーがあるとき。
  - 遅延の数が0でなく、表が遅延の外部キーを持つとき。`defer_foreign_keys`がonなら、表が外部キーを1つでも持つとき。
  - 表のtriggerは起こさない。外部キーの動作と、それが起こす子のtriggerは起こす。`changes()`は消した行の数になる。
  - 表自身の外部キーの誤りは無視する。親の表がなければ、keyが非NULLの行ごとに1を引く（`OP_FkIfZero`なし）。viewやkeyのない親を指す外部キーは飛ばす。
  - その後、`defer_foreign_keys`がoffで文の数が0でなければ失敗し、表は消えない。

## SQLikeの対応

- **数**: `TransactionRuntime`に3つの数を持つ。`foreign_counter_add`が`OP_FkCounter`、`foreign_counter_zero`が`OP_FkIfZero`にあたる。
  - SAVEPOINTは`Store`の写しとして数を覚え（`copy_store`）、`restore_transaction`が遅延の2つを戻す。文の数は、triggerの外の書き込みの始めに0にする。
  - COMMITとRELEASEは`foreign_check_deferred`で遅延の数を調べ、commitとrollbackは`foreign_reset_deferred`で0に戻す。
- **行を書くとき**: `foreign_count`が、消す行は消す前に、書く行は保存する前に数える。呼ぶ位置は次の通り。
  - DELETE・REPLACEが消す行・ON DELETE CASCADE: `remove_row`。
  - UPDATE・外部キーの動作のUPDATE・upsertのUPDATE: 行を置き換える前に、古い行と新しい行。
  - INSERT・REPLACEの後のINSERT: 行を足す前。1行のINSERTは`insert_write`が`InsertRows(false)`を返す文で、表を指す即時の外部キーを数えない。
- **文の終わり**: `foreign_statement_end`が、triggerの外の書き込みの後に文の数を調べる。transactionの外なら遅延の数も調べ、2つの数と`defer_foreign_keys`を0に戻す。失敗した文は、数と`defer_foreign_keys`も文の前の状態に戻る。
- **親を探す**: `foreign_parent_found`が、rowidか、親の主キー・UNIQUEの索引（`table_unique_index`）を親のaffinityで探す。UPDATEの新しい行は、表自身を指すときだけ古い行を除く。
- **子を数える**: `ForeignBuckets`が、子の表の外部キーごとに、keyの値ごとの行の数を持つ。
  - keyは`fkScanChildren`の比べ方で作る（`primary_part_key`に、NUMERICか変換なしのaffinityと親のcollation）。
  - 子の表を最初に数えるときに作り、行を書くたびに`update_table_indexes`が更新する。schemaの変更とROLLBACKで捨て、8つの表まで持つ。
- **動作の比べ方**: `foreign_action_matches`が、CASCADE・SET NULL・SET DEFAULT・RESTRICTの子を、動作の比べ方で選ぶ。以前は子から親を探す比べ方を使っていた。RESTRICTは`defer_foreign_keys`の下では何もしない。
- **順序**: 外部キーが関わるDELETEとUPDATEは、対象を走査の順に書く（`foreign_keys_involved`、`update_order_seen`）。
- **DROP TABLE**: `foreign_drop_table`が、上の条件で、表のtriggerなしの`DELETE FROM t`を走査の順に行い、`changes()`を消した行の数にする。
- **以前の検査をやめた**: 文の後、画像の復元、flushの再生、差分の適用で全ての表を調べていた`validate_foreign_keys`を消した。`foreign_key_errors`は`PRAGMA foreign_key_check`だけが使う。
- **TypeScriptの公開時の検査**: 次の3つは変えない。外部キーが有効なら、本家と違って文の前からある違反も拒否する。
  - `Sqlike.transaction()`の終わりの`PRAGMA foreign_key_check`（[sqlike-runtime.ts](../../src/sqlike-runtime.ts)）。
  - snapshotのimport（[engine.ts](../../src/engine.ts)）。
  - materializedの差分の適用（[materialized-replication.ts](../../src/materialized-replication.ts)）。
- **機能のないbuild**: `FEATURE_FOREIGN_KEYS`のないbuild（aot-crud）では、どれも何もしない。
- **速さ**: 外部キーを有効にしたDBで、JSの実行時間を比べた。DBを作る時間を含み、3回の中央値。main（4e87b6f）は、書き込みのたびに行のある全ての表を調べていたので、子の行の数に比例して遅かった。

| 処理 | DB | main | 現在 |
| --- | --- | ---: | ---: |
| 子への1行のINSERTを200回 | 親1,000行・子2,000行 | 30,160 ms | 42.6 ms |
| 関係のない表への1行のINSERTを200回 | 親1,000行・子2,000行 | 32,097 ms | 30.8 ms |
| 子のない親の1行のDELETEを200回 | 親1,000行・子500行 | 4,132 ms | 24.5 ms |
| 子への5,000行のINSERT SELECT | 親1,000行 | 467 ms | 69.5 ms |
| 親のDELETE（ON DELETE CASCADE） | 親1,000行・子5,000行 | 2,640 ms | 582 ms |
| 子のDELETE | 親1,000行・子5,000行 | 2,180 ms | 67.9 ms |
| 子の他の列のUPDATE | 親1,000行・子5,000行 | 2,616 ms | 73.8 ms |
| 子のkeyのUPDATE | 親1,000行・子5,000行 | 2,532 ms | 72.4 ms |
| 子と親のDROP TABLE | 親1,000行・子5,000行 | 2,155 ms | 54.0 ms |
| DBを作るだけ（500行ずつのINSERT） | 親1,000行・子5,000行 | 2,152 ms | 50.5 ms |

- **サイズ**: [記録](size-budget.md)（main 4e87b6f）からの増分は下の表の通り。増分の大半は、数える`foreign_count`、子の数を持つ`ForeignBuckets`、`foreign_drop_table`。

| 成果物 | minified / raw | Brotli |
| --- | ---: | ---: |
| full/js | +13,845 B (+1.27%) | +2,159 B (+1.09%) |
| full/wasm | +11,573 B (+1.19%) | +2,942 B (+1.00%) |
| baseline/js | +13,533 B (+1.69%) | +2,217 B (+1.47%) |
| baseline/wasm | +10,975 B (+1.53%) | +2,772 B (+1.24%) |
| aot-crud/js | +3,068 B (+0.64%) | +682 B (+0.74%) |
| aot-crud/wasm | +4,767 B (+1.09%) | +1,183 B (+0.85%) |

## 検証

[テスト](../../tests/sqlike-foreign-key-counters.test.ts)は、外部キーを切って作った状態から始め、外部キーを有効にした本家とSQLikeのJS / Wasmで、文ごとの成否・文言と、最後の表の内容を比べる。SQLikeは動的な実行とpreparedの文の両方。119の並びのうち、mainのSQLike（4e87b6f）は68が違った。

- **関係のない書き込みと、違反を増やす書き込み**（16）
  - 関係のない表へのINSERT、子の他の列のUPDATE、transactionの中の書き込み。
  - 新しい親のない行、別のないkeyへの移動、親を得た行、消した行。
  - keyのない親、主キーのない親、viewの親、親の表がない子。
  - 表自身を指す外部キー。他のkeyを変えるUPDATEが、表自身を指すkeyを調べること。
- **文の中で打ち消す数**（18）
  - triggerの中で、親のない行と、その親を書く文。親が2行の親になると、数が0を下回って失敗する。
  - 前からある違反の行を消す文と、その順。親のkeyを、親のない行のkeyに移すUPDATE。
  - ON DELETE CASCADE・SET NULL・ON UPDATE CASCADE・RESTRICTと、親のない行。
  - 走査の順に消す、表自身を指す行。行自身を指す行。rowidでないkeyを指す行。
  - 1行のINSERTがその場で失敗し、INSERT SELECT・upsert・RETURNINGは数えること。RETURNINGの行より先の失敗。
- **遅延の数**（18）
  - COMMITの失敗とtransactionの残り、transactionの外の遅延の外部キー、前からある違反。
  - 0を下回る数。ROLLBACK TOとRELEASE、失敗した文が数を戻すこと。
  - `defer_foreign_keys`のon / off、COMMITが戻すこと、transactionの外、RESTRICT。
- **DROP TABLE**（16）
  - 子のある親、親のない行だけを持つ親、子の表。
  - ON DELETE CASCADEと`changes()`、SET NULLと子のtrigger・表のtrigger、RESTRICT。
  - 行のない親、keyのない親、表自身を指す表。`defer_foreign_keys`の下の、外部キーと関わらない表。
  - 遅延の外部キーと、親の作り直し。親の表がない遅延の子。
- **比べ方**（10の型と値の組 × 5）: TEXT・INTEGER・REAL・型なしとNOCASE・RTRIMの組で、`foreign_key_check`、NO ACTION、CASCADE・SET NULL・RESTRICT・ON UPDATE CASCADE。
- **動作の順**（1）: 2つの子と1つの子の2つの外部キーの動作が、triggerを起こす順。
- **画像の復元と差分の再生**（1）: 違反のある画像を復元したDBと、差分を適用したDBへの書き込み。

調査では、このテストのほかに、本家とSQLikeで81の文の並びと、[書き込みの外部キーの検査](foreign-key-writes.md)の110の文（違反のある状態の11例を含む）を比べた。違ったのは下の「残る差」の文だけ。

## 残る差

- **transactionの外の`defer_foreign_keys`**: 本家は、transactionの外でDBを読み書きする文の後に、成否によらず`defer_foreign_keys`を0に戻す（`sqlite3VdbeHalt`の自動のcommitとrollback）。SQLikeが戻すのは、成功した書き込みの後だけ。以前は書き込みの後にも戻さなかった。
  - 読むだけの文: 本家は、表・view・`json_each`のSELECTや`table_info`・`user_version`の後に戻し、`SELECT 1`や`PRAGMA foreign_keys`の後には戻さない。VDBEのprogramがtransactionを始めるかどうかで決まる。
  - 失敗した書き込み: 本家は、実行中の失敗（UNIQUEや外部キーなど）の後に戻し、準備での失敗（ない表、値の数など）の後には戻さない。SQLikeは失敗した文の前の状態に戻すので、どちらの後にも戻さない。準備と実行の失敗を区別できないため。
  - その後のtransactionでは、本家が文ごとに失敗させる即時の外部キーの違反を、SQLikeはCOMMITまで数える。COMMITは失敗するので、違反は残らない。
- **行を消した後に失敗したDROP TABLEの`changes()`**: 本家は0、SQLikeは文の前の値を返す。失敗した文の`changes()`の差（[#23](https://github.com/mizchi/sqlike/issues/23)の影響の小さいもの）の1つ。
- **triggerの本文のない表**: 本家は`no such table: main.o`、SQLikeは`no such table: o`。外部キーとは関わらず、mainも同じ。
- **書き込みの外部キーの検査**の[残る差](foreign-key-writes.md#残る差)は変わらない。
