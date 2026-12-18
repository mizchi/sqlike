# INSERT / UPDATE / DELETEのsubquery可視性と評価順

2026-12-17、未リリース。書込文の中のsubqueryが、同じ文の書込・triggerの変更・FK actionをいつ見るかをSQLite 3.53.4 / 3.54.1に合わせる。IN SELECTの再利用（[範囲と計測](in-select-performance.md)）は、この順序を変えない範囲でだけ行う。

SQLiteの[RETURNING](https://sqlite.org/lang_returning.html)と[式のsubquery](https://sqlite.org/lang_expr.html#subq)、`update.c` / `delete.c` / `insert.c` / `trigger.c`の生成コードを読み、両版のNode組込みSQLiteで確認した。修正前のSQLikeは確認した36例のうち25例で結果か最終状態が異なっていた。

## 規則

- **UPDATE / DELETEのWHEREは先に全行を判定する。** 相関subqueryを含め、最初の書込より前に全候補を評価する。2回目の走査ではWHEREを再判定しない。triggerやFK actionが削除した行は飛ばし、変更した行は現在値からSETを計算する。triggerが追加した行は対象にしない。
- **行に依存しないsubqueryは文ごとに一度、最初に使われた時点で評価する。** scalar・EXISTS・IN SELECTの各出現が別々の結果を持つ。CASEの後半で初めて使われると、それまでの書込を見た値で固定する。WHERE・SET・UPSERTのSET / WHERE・RETURNINGが対象。
- **相関subqueryは行ごとに評価する。** 前の行の書込とtriggerの変更を見る。相関subqueryの中にある独立したsubqueryは、文に一度だけ評価する。その句・ORDER BY・CTE・FROM subquery・viewの本体にあるものも同じ。この判定では囲むSELECTのCTEとFROM subqueryを解決したまま検証し、同名の表とは取り違えない。外側の行を読むCTE（それを読むCTEも含む）を参照するsubqueryは行ごとに評価する。外側の行を読むCTEやONがあっても、同じSELECTの独立したsubqueryは一度だけ評価する。viewは参照ごとに展開されるので、viewの本体の中のsubqueryは参照ごとに別の結果を持つ。viewの中のSELECTが自身のIN SELECTに検索構造を作る場合も、その参照の保持結果を使う。ORDER BYでは結果列の別名が元の列より先に解決されるため、別名を読むsubqueryは行ごとに評価する。`TRUE` / `FALSE`は同名の列があればその列を読むので、外側の行のその列を読む場合だけ相関とみなす。
- **RETURNINGは、式が保持するSELECT（compoundなら最後の項）がFROMで対象表を直接指すときだけ行ごとに評価する。** view・FROM subquery・内側のsubqueryだけの参照・最後以外のcompound項・同名CTEは一度だけ評価する。
- **RETURNINGはその行の書込とFK actionの後、AFTER triggerの前に計算する。** UPDATE / INSERTは既にこの順序だった。DELETEはAFTER triggerの後に計算していたため修正した。
- **INSERT VALUESは、INSERT trigger・RETURNINGがある場合か、値が対象表を読む場合に、全行を先に評価する。** view・FROMが参照するCTE・FROM subquery・内側のsubqueryを辿り、判断できない場合は読むとみなす。参照されないCTEは辿らない。判定は後に宣言されたCTEの参照を解決した後のCTEを依存の順に辿るため、後に宣言されたCTEも書込前に評価するかを左右する（宣言の順ではない）。再帰CTEの自己参照は作業表を読む。各CTE本体は参照の数によらず一度だけ辿る。それ以外は1行ずつ挿入し、後の行は`last_insert_rowid()`などで前の行を見る。先に評価した値は式に戻さずそのまま格納する。
- **triggerやFK actionの後、行は元の識別子で読み直す。** rowid表はrowid、WITHOUT ROWID表は元の主キーで探す。cascadeやtriggerが主キーを動かした行や、別の行に置き換えた行は対象にしない。同じ主キーで入れ直された行は、その現在値を対象にする。
- **trigger本体の文は、発火ごとに独立した文として扱う。** NEW / OLDは発火中は定数なので、それだけを参照するsubqueryも本体の文ごとに一度だけ評価する。本体の文が終われば、発火元の文の保持結果へ戻す。

## 実装

文の開始時に、WHERE・SET・UPSERT・RETURNINGの式から、外側の行を読めないものとしてprepare検証を通るsubqueryを集める。この検証はON・GROUP BY・HAVING・ORDER BY・LIMIT・compoundの各項・CTE・内側のsubqueryまで名前を解決するため、行に依存しないことの証明として使える。結果は式ノードの同一性で照合し、view本体の式はそこへ至ったFROM項の列（外側から）も一致させる。最初に使われたときに実体化して文の終わりまで保持する。件数で打ち切ると結果が変わるため、意味上の保持に上限は置かない。scalar subqueryとEXISTSは先頭行だけを保持し、IN SELECTは全行を保持する。

保持はtrigger runtimeに置き、`execute_data_statement`の終了時に元へ戻す。発火元の文の結果をtrigger本体の文が置き換えたり持ち越したりしない。次のexecute・restore・再bindには残らない。

`inSelectLookup`が有効なら、保持したIN SELECTの結果にhash探索を作る。比較のaffinityとcollationは文の行の範囲で決めるため、対象は文の範囲で集めたIN（最大64件）に限る。相関subqueryの中のINは、保持した結果を通常の比較で読む。保持予算は[INリスト / IN SELECTの共有予算](in-select-performance.md#保持量の契約)を使い、超えた場合は保持した結果を逐次比較する。無効にしたbuildでも一度だけの評価は意味上必要なため残る。subqueryを使わないcatalogからは除去される。

## 版差と対象外

- SQLiteのmasterでは、RETURNING内の対象表参照を内側のsubqueryまで辿って行ごとの評価にする変更が入っている。SQLiteの文書はこの種の自己参照を「Self-Referential Subqueries Are Indeterminate」として結果を保証していない。SQLikeは公開版3.53.4 / 3.54.1の規則に合わせ、版が上がったら再確認する。
- SQLiteは結合を含むsubqueryに自動索引を作ることがあり、その索引は文に一度だけ作られる。RETURNINGで対象表と別の表を結合したsubqueryは、自動索引が古い値を返し、行ごとの評価と異なる結果になる。`PRAGMA automatic_index=OFF`のSQLiteはSQLikeと同じ値を返す。SQLikeは自動索引を持たず、行ごとの値を返す。
- INSERT SELECTは、SQLiteではINSERT triggerもRETURNINGもなく対象表を読まない場合に1行ずつ挿入する。SQLikeも行ごとに進められる形は同じく挿入し、計算時点が計画で決まる形で`last_insert_rowid()`を読むものや、REPLACE / DO UPDATEが変えうる表を読むものは書込前に拒否する。条件と残る差は[INSERT SELECTの逐次挿入](insert-select-streaming.md)。
- VALUESとSELECTの値の個数の拒否はSQLiteと同じく書込前に行い、文言も本家に揃えた。行を返さないSELECTそのものは誤りではないが、結果列の数が合わなければ行がなくても拒否する。
- 相関subqueryの中のCTE・FROM subquery・viewを、SQLiteは2回以上展開されるときやco-routineにできない位置にあるときに文で一度だけ計算する。SQLikeは計算する時点を揃えられる形で同じく一度だけ計算し、揃えられない形で文が変更する表を読むものは書込前に拒否する。条件と残る差は[文で一度だけ計算するCTE](cte-materialization.md)。`MATERIALIZED`指定は構文エラーのまま。
- SELECTのCTE解決（後に宣言されたCTEの参照、非再帰CTEの自己参照、LIMIT / OFFSETで見える名前）は[CTEの名前解決](cte-resolution.md)でSQLiteに合わせた。INSERT VALUESが対象表を読むかの判定もこの解決に従う。

## 検証

[70例の書込可視性](../../tests/sqlike-dml-visibility.test.ts)は、本家Nodeを基準に通常SQLのJS / Wasm、portable AOTのJS / Wasm、binary definedのJS / Wasmで、結果・`changes()`・全表の最終状態を比較する。triggerの変更・削除・追加、FK cascadeと自己参照cascade、UPDATE FROM、UPSERT、INSERTの先行評価と逐次挿入、RETURNINGのcompound / view / CTE、ORDER BYの別名、`TRUE`列、CTEの解決順と行に依存するCTE、view参照ごとの結果、WITHOUT ROWIDの主キー移動と置換を含む。UTF-16 databaseでの先行評価値の格納は通常SQLのJSで比較する。SQLiteが拒否する長いCTE連鎖は、通常SQLのJSで値と時間を確かめる。[optimizerの有無](../../tests/sqlike-in-select-profile.test.ts)ではDMLのIN SELECTも比較し、無効時の除去を確認する。この比較は2行を更新し、1行目のtriggerがIN SELECTの右辺の表を変えても2行目が最初の結果を読むことを確かめる。
