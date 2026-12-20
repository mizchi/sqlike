# foreign_key_checkの行の順序

2026-12-20、未リリース。表を指定しない`PRAGMA foreign_key_check`は、表を作成順に、表ごとに外部キーを定義順に、外部キーごとに全行を調べていた。本家は表をschemaのhash表の順に、各表で行を走査順に、行ごとに外部キーを`fkid`の順に調べる。行の集合は同じで順序だけが違った。実装は[schema_hash.mbt](../../packages/sqlike/src/full/schema_hash.mbt)の`SchemaHash`、[execute.mbt](../../packages/sqlike/src/full/execute.mbt)の`foreign_key_errors` / `scan_rows`、[transaction.mbt](../../packages/sqlike/src/full/transaction.mbt)、[migration.mbt](../../packages/sqlike/src/full/migration.mbt)、[sqlite_import.mbt](../../packages/sqlike/src/full/sqlite_import.mbt)。表・画像・catalogの形式は変わらない。

```sql
PRAGMA foreign_keys = OFF; -- SQLikeの既定はON
CREATE TABLE p(id INTEGER PRIMARY KEY);
CREATE TABLE a(x REFERENCES p, y REFERENCES p);
CREATE TABLE b(x REFERENCES p);
INSERT INTO a VALUES(5, 6), (7, 8);
INSERT INTO b VALUES(9);
PRAGMA foreign_key_check;
-- 本家・現在: b 1 p 0 / a 1 p 0 / a 1 p 1 / a 2 p 0 / a 2 p 1
-- 以前:       a 1 p 1 / a 2 p 1 / a 1 p 0 / a 2 p 0 / b 1 p 0
```

## SQLiteの規則

本家Node（3.53.4）とNode 22（3.54.1）で同じ結果になることを確かめた。`hash.c`は両版で同じ。

- **表の順**（`pragma.c`）: 表を指定しなければmainのschemaの`tblHash`を先頭から辿り、外部キーのない表と通常の表でないものを飛ばす。表を指定すればその表だけを調べ、viewと`sqlite_master` / `sqlite_schema`は行を返さず、ない表は`no such table`で失敗する。どの表の外部キーも、行を読む前に親のkeyを探し、使えるkeyがなければ`foreign key mismatch`で失敗する。親がviewやschema表でも同じ。
- **行の順**: 子の表を走査する順（rowid、WITHOUT ROWIDは主キーの索引の順で、列のcollationとDESCに従う）。行ごとに外部キーを`pFKey`のlistの順に調べる。listは定義の逆順なので、`fkid` 0（最後に定義したもの）が先。`parent`はREFERENCESに書いた名前（`REFERENCES P`なら`P`）。親の表がなければ、子のkeyにNULLのない行を全て違反とする。WITHOUT ROWIDの`rowid`はNULL。
- **hash表**（`hash.c`）: 名前のUTF-8の各byteを`h += byte & 0xdf; h *= 0x9e3779b1`で畳む（ASCIIの大小を区別しない）。挿入する要素は、bucketが空でなければその先頭の要素の前、空ならlist全体の先頭に入る。要素の数が5以上でbucketの数の2倍を超えると、`数×3`個のbucketに作り直し、listの順に入れ直す。削除した要素がbucketの先頭なら、bucketはlistの次の要素から始まる。
- **bucketの数**: 作り直しは`数×sizeof(struct _ht)`が`SQLITE_MALLOC_SOFT_LIMIT`（1024）を超えると`1024 / sizeof`個に抑え、確保した大きさ（`sqlite3MallocSize`）からbucketの数を決める。64-bit（`sizeof`が16）では0→15（5要素）→64（31要素）で止まる。32-bit（8）の公式SQLite WASMでは15→93→128で、31要素（`sqlite_master`・表・view・`sqlite_sequence`の合計）以上で順序が64-bitと違う。確保の大きさを切り上げるallocatorでも変わる。
- **読込**: 接続がschemaを読む（`sqlite3InitOne`）と、`sqlite_master`を入れ、次にschemaの表・view・`sqlite_sequence`の記録をrowidの順に入れる。接続の中では、CREATEが要素を入れ、DROPが除く。最初のAUTOINCREMENTの表は、`sqlite_sequence`を自分より先にhashへ入れ、記録は自分の後に置く。
- **読み直し**: 次の場合にhashを空にしてschemaを読み直す。
  - 接続を開き直したとき。
  - ALTER TABLE（ADD / RENAME / DROP COLUMN、RENAME）が`sqlite_master`を書き換えたとき（`renameReloadSchema`）。成功した場合に加え、書き換えの後で失敗した場合も読み直しは残る。書き換えの前の検査で失敗した場合は読み直さない（下の表）。
  - ROLLBACK: transactionがschemaを変えた（`DBFLAG_SchemaChange`、失敗したALTERの書き換えを含む）とき。
  - ROLLBACK TO: transactionの開始からschemaを変えたとき（savepointより前の変更でもよい）。flagは残り、COMMITと最外のRELEASEで消える。
  - DMLの取り消し、COMMIT、失敗したCREATE UNIQUE INDEXでは読み直さない。何も変えない`CREATE ... IF NOT EXISTS`・`DROP ... IF EXISTS`もflagを立てない。

| ALTER TABLE | 書き換えの前に失敗（読み直さない） | 書き換えの後に失敗（読み直す） |
| --- | --- | --- |
| ADD COLUMN | PRIMARY KEY / UNIQUE、STORED、同名の列、行のある表へのNULL既定のNOT NULL・定数でない既定 | STRICTの型がない・不明、STRICTの既定値の型、CHECK、生成列のNOT NULL |
| RENAME COLUMN | ない列 | 使われている名前、viewが曖昧になる |
| RENAME | 使われている名前、`sqlite_`で始まる名前 | — |
| DROP COLUMN | ない列、PRIMARY KEY / UNIQUEの列、最後の列 | 索引・CHECK・view・trigger・生成列・外部キーが読む列 |

## SQLikeの対応

- **hashの再現**: `SchemaHash`がhashのlistの名前とhash値・bucketの数・記録の順を持ち、`hash.c`の挿入・削除・作り直しを同じ手順で行う。bucketの要素はlistで連続し、bucketは最初の要素から始まるので、bucketの先頭と要素数はlistから求める。bucketは64-bitの本家（16 bytes、最大64個）に合わせる。Node・Bun・Denoの本家とサーバーのSQLiteが64-bitで、SQLikeの差分検査の基準もそれらのため。storeの派生状態で、画像・catalogには保存しない。`FEATURE_FOREIGN_KEYS`のないbuildには入らない。
- **始まり**: `database_open`の空のstoreは`sqlite_master`だけを持つ。履歴のないstore（論理画像・binary画像の復元、AOT / defined catalog）は最初に使うときに作る。記録の順は表を保存順に、最初のAUTOINCREMENTの表の後に`sqlite_sequence`、最後にview（SQLikeは記録のrowidを持たず、表とviewを別に保存する）。SQLite画像のimportは画像の記録をrowidの順に読む。
- **更新**: schemaを変える文は、実行の前にhashを作っておき、成功の後に作った表・viewを入れ、除いたものを消す。ALTER TABLEは成功の後に記録から読み直す。上の表の「書き換えの後」の検査の前に`schema_hash_rewritten`で読み直し、文が失敗してstoreを戻しても読み直しを残す。transactionの中ではschemaを変えた（ALTER TABLE、または文の前後で表・viewなどの数が変わった）ときにflagを立て、ROLLBACK / ROLLBACK TOはflagがあればsavepointの記録から読み直し、なければhashをそのままにする。COMMITと最外のRELEASEがflagを消す。
- **PRAGMA**: `foreign_key_check`は`foreign_key_errors`に表（指定しなければ空）を渡し、hashの順に表を、`scan_rows`の順に行を、行ごとに`fkid`の順に外部キーを調べ、親は書いた名前で返す。親のない外部キーは子のkeyにNULLのない行を全て返し、親がviewなら`foreign key mismatch`で失敗する。表を渡さないDMLの外部キー検査は行と外部キーのある表を調べ、違反の有無だけを使う。ここでも親の表がなければ子のkeyにNULLのない行を違反とする。本家は子のkeyが全てNULLなら親の表を消せ、その後は子に書く文だけが`no such table`で失敗するため。SQLikeでも子に書く文は`prepare_foreign_table`が同じく失敗させ、他の表への書き込みと画像の復元は通る。
- **公開時の検査**: SQLの結果は本家に合わせるが、MoonDatabaseと`openSql`の`transaction`は、外部キーを強制していれば、親の表がない外部キーを残すschemaの変更をcommitせず`FOREIGN KEY constraint failed: "c" references missing table "p"`で戻す。このPRAGMAが`no such table`で失敗していたときと同じものを拒否し、以前のSQLikeより厳しくしない。拒否しないと、以前のruntimeはその画像を開けず、子のUPDATEとsnapshotの導入も失敗する。検査は`schema_version`が開いたとき・前回通ったときから変わったときだけ、表ごとの`PRAGMA foreign_key_list`で行う（[`foreign-key-parents.ts`](../../src/foreign-key-parents.ts)）。そのため、その状態で開いたDBでもschemaを変えない書き込みはcommitできる。同じtransactionの中で後から作る親は通る。外部キーを強制していなければ調べず、その状態で`PRAGMA foreign_keys=ON`にする書き込みを拒否する。Drizzleのmigrationとmaterialized replicationはこの`transaction`の中で動くため、migrationは履歴ごと戻る。UPDATE FROMの対象の走査も`scan_rows`を使う。
- **サイズ**: [記録](size-budget.md)からfull JS +6.2 KB（0.62%）、Wasm +7.6 KB（0.86%）、baseline Wasm +8.7 KB（1.36%）増えた。hash表の再現、PRAGMAの行の順、WITHOUT ROWIDの走査順の分で、外部キーを除くaot-crudは0.1%。PRAGMAと外部キーの検査を1つの関数にまとめ、bucketの先頭と要素数をlistから求めるようにして、最初の実装からfull JSで3.2 KB、Wasmで6.0 KB減らした。レビュー対応（文の後の外部キー検査、何も変えないDDL）でfull Wasmが4.1 KB増えたが、関数と型の数は同じで、type sectionと各関数の型の参照が長くなった分（wasm-gcの型の並びの変化）で、変更を一部だけ戻しても減らなかった。

## 検証

[テスト](../../tests/sqlike-foreign-key-check-order.test.ts)は、同じ文を本家（外部キーを強制しない）とSQLikeで実行し、`foreign_key_check`の行を順序まで比べる。

- 3〜200個の子の表（5・15・31・64・128の作り直しの前後）を接続の中で作った場合と、SQLite画像としてimportした場合。ASCIIの大小・非ASCII・空白を含む名前、view、AUTOINCREMENT。
- 40個の表とviewを作り、一部を消した履歴に、ALTER TABLEの成功と上の表の各失敗、ROLLBACK / ROLLBACK TO / COMMIT / RELEASE、STRICTのADD COLUMNの失敗、CREATE UNIQUE INDEXの失敗、AUTOINCREMENTの表の削除、transactionの中で何も変えない`IF [NOT] EXISTS`の文、transactionの中のtriggerの作成を加えた31の場合。各場合で、本家がその後にschemaを読み直した順と同じか違うかも確かめ、読み直しの有無を区別できる履歴にしている。
- 表・view・ALTER・transaction・STRICTの失敗を乱数で組み合わせた200の履歴（調査では別の種で3.53.4の800、3.54.1の400の履歴）。
- 外部キーを有効にした本家と、子のkeyがNULLだけの親を消した後の他の表と子への書き込みの成否、`foreign_key_check`、論理画像の復元とSQLite画像のimport。
- 公開時の検査: MoonDatabaseと`openSql`で、親の表を消すDROP・ない表を指すCREATE TABLEの拒否と状態・画像が変わらないこと、後から作る親、外部キーを強制しないときと`foreign_keys=ON`、その状態で開いたDBの書き込み、Drizzleのmigrationの履歴。
- 1行の複数の違反、ない親、viewの親、WITHOUT ROWIDの主キーのNOCASE・DESC・複合、view・schema表・ない表の指定。
- 論理画像の復元が、表を保存順に、viewを最後に読むこと。
- 6経路（SQLike JS / Wasm、AOT JS / Wasm、defined JS / Wasm）: 37個の表（AUTOINCREMENTを含む）と最後のviewのschemaで、遅延外部キーの違反を置いたtransaction内の行が本家と同じ順になる。接続の中で作る2経路は本家の接続内の順と、画像を読む4経路は開き直した本家の順と比べる。[PRAGMAの型の検査](describe-types.md#pragma)も行の順序まで比べるようにした。

## 残る差

- **32-bitのSQLite**: 公式SQLite WASMなど32-bitのbuildは、hashの要素が31以上で表の順が違う。SQLikeは64-bitの本家に合わせる。
- **履歴のない画像**: 論理画像・binary画像・AOT / defined catalogは記録の順を持たない。表の間に作ったview、最初のAUTOINCREMENTの表を消した後の`sqlite_sequence`の位置（AUTOINCREMENTの表が残っていなければ`sqlite_sequence`自体）は、本家が開き直した順と違うことがある。
- **公開時の検査**: 本家の接続（node-databaseなど）はこの状態を公開でき、そのsnapshotは本家・SQLikeのどちらの受け側でも`importSnapshot`が導入できない（子への挿入が`no such table`で失敗し、呼び出し側のtransactionの中では`foreign_keys`を切れない）。
- **未対応として拒否するALTER**: SQLikeが拒否するADD COLUMNのCHECK・生成列、生成列を持つschemaへのALTERは、hashを変えない。本家はこれらを成功しても失敗しても読み直す。RENAMEの名前の検査の後の失敗も読み直さない。
- **調査で見つけた別の差**（[TODO](../../TODO.md)に記録）:
  - WITHOUT ROWIDの表の制約`PRIMARY KEY(a DESC, b)`のDESCを捨てる。また、表を走査するSELECTは主キーのDESCを無視して昇順に返す（`foreign_key_check`とUPDATE FROMはDESCに従う）。
  - `ALTER TABLE t RENAME COLUMN a TO a`を`duplicate column name`で拒否する（本家は成功する）。
  - `ALTER TABLE t RENAME TO sqlite_x`が成功する（本家は`object name reserved for internal use`）。
  - 親の表を消した子に対し、外部キーの列を変えないUPDATEも`no such table`で失敗する（本家は成功する）。SQLikeの公開時の検査はこの状態を作るschemaの変更を拒否するため、外部キーを強制しない接続か、その状態の画像を開いた場合に起きる。また、子に書くtriggerを持つ文は、対象の行がなくても本家ではtriggerのcompileで失敗するが、SQLikeは成功する。
  - 外部キーの不一致の文言が`foreign key mismatch: c`（本家は`foreign key mismatch - "c" referencing "p"`）。
