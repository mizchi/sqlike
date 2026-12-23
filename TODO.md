# TODO

更新: 2026-12-22。現在の作業ツリーを基準にした残タスクと着手順。実装済みでも未コミット・未公開の変更を含む。npm / Mooncakesの公開版は0.2.0で、0.3.0の候補を準備中（[準備記録](docs/internal/release-0.3.0-preparation.md)）。0.2.0の公開artifact・registry consumer・provenanceの[検証記録](measurements/release-0.2.0.json)を保存した。

優先順と完了条件はここで管理し、仕様・過去の測定は[状態台帳](docs/internal/status-and-improvement-plan.md)と各詳細ページへ残す。チェックは実装・必要な検証が完了したときだけ付ける。未対応の明示拒否は許容するが、成功した値・型・列名・順序と失敗後の状態を変えない。

## 現在地

- [x] Vite pluginでSQLファイルをスキャンし、依存する機能だけのJS AOTを生成。`@mizchi/sqlike/aot` import・型生成・サイズレポート・dev/build watch・engine cacheと独立tarball consumerを検証。通常SQL・別engineの混在はimport元を示して失敗させる。[利用方法](docs/vite-aot.md)
- [x] jev-lintの26ルールとMoonBitパーサーを導入。CIではキー不要の設定・対象範囲・マッチを検証。同期APIの型を実装から分離し、直列化キューの返り値保持を解消。[対象と実行方法](docs/internal/semantic-lint.md)
- [x] `mizchi/sqlike` / `/full` / `/aot`を分離。npmにもbaseline / full / portable AOT / JS native AOTのentryを用意。[利用方法](docs/build-targets.md)
- [x] catalogから関数群・文・JOIN / CTE / compound・JSON処理を選択。9種類のoptimizerを意味上の機能と別に選択。
- [x] JS / Wasm直接出力は単一engineを一度だけリンク。MoonBit出力はソースを生成し、利用側でリンク。AOTの外部MoonBit consumerとJS / Wasmのprepared handleを検証。
- [x] 公開APIを含む125ノード・160依存辺の閉包をZ3で検証。生成物の型・export・未使用コード除去は別の実ビルドで検査。[検証範囲](docs/internal/sqlike-build-contract.md)
- [x] 集約内ORDER BY、行値比較・複合キー探索、UPDATE FROM、VIRTUAL生成列、json_each / json_treeの初期範囲を任意機能として追加。
- [x] AOTのmetadata / 実行IR再利用、通常SQLのprepared cache、索引ブロック化、INSERT / UPDATE / DELETEの主要改善。通常式PK検索・JSON tableの単純集約・JS AOTのtyped bind / 結果も実装。[改善記録](docs/internal/performance-next.md)
- [x] 最小CRUDと全機能版のJS / Wasm容量を計測し、英語・日本語READMEへ反映。[CRUD](measurements/sqlike-crud-size-current.json) / [entry別](measurements/sqlike-entrypoints-current.json)
- [x] **B03c（portable AOT）**: 公開APIを選択し、実行用4 exportとengineなしの小さいhostを追加。既定15 exportとJS nativeの14 exportは維持。
- [x] **JS / Wasmのサイズ予算**: 動的SQL（full / baseline）・binary defined・portable AOT・4文のCRUD catalogのAOTの5構成をPRごとにビルドし、JS minifiedとWasmの未圧縮・Brotliを`size-budget.json`の記録と比べるCIの`size` jobを追加。記録から0.5%（最小512 B）を超えて増えても減っても失敗し、`just size-update`で同じPRに記録させる。最初の記録で、subqueryの外側の集約がCRUDだけのAOTをWasmで4.3%増やしていたのを見つけて除去した。[判定と更新の手順](docs/internal/size-budget.md)

直近のローカル確認はMoonBit 96件×JS / Wasm、Node 582件、Chromium 73件、型チェック・本家Litestream復元。601ケースの共有差分監査は各環境3,598一致・4件AOT prepare拒否・4件対象外で、不一致0。全機能監査は508 probe一致・230 atomic拒否で、SQLite全機能互換は未達。これらの件数は固定のKPIではない。CRC binary化・logical snapshotの行chunk化・旧形式移行に加え、outbox満杯時の保留とACK回収後の再開、Vite AOTのproduction/dev/watchと独立tarball consumerを検査した。

## 次に進める順番

S06a / S06bとP12a / P12bに続き、P12c・P13・C02・S03の初期範囲を実装した。続いてS02の増分pagerを、構造変更時のfallbackを残す初期範囲で実装した。未対応範囲と次の改善を下で分けて管理する。リリース準備は下のP0を別途確認する。

- [x] **S06a**: 式DEFAULT。行ごとの不足列評価、明示値の評価省略、clock・metadata・FK / trigger・再開を比較。literalの評価用データを省いて10万行INSERTを改善。
- [x] **S06bの初期範囲**: CTASの型・列名・行順・正規化SQL・rollback、catalog初期行、binary kind 7、IndexedDB offline再開、SQLite画像 / LTXを検証。compound affinity等の拒否範囲と後続は[詳細](docs/internal/schema-expressions.md)へ残す。
- [x] **P12a**: 行値metadataをprepare時に再利用。行値のaffinity / collationと値を分け、現在のbind・各行の値を使う。汎用経路とのJS / Wasm paired比較とコード除去を検証。
- [x] **P12b**: 16要素以上のscalar / 行値INリストを実行ごとに遅延索引化。int64キーを文字列化せず、NULL・NOCASE・REAL境界・restoreを検証。compoundの144型組合せ、scalar subqueryのaffinity / collationも修正。[仕様・計測](docs/internal/row-values.md)
- [x] **P13のIN集約**: 列だけを左辺にしたscalar / 行値INとCOUNT / SUM / AVG / TOTALの組合せでEnvironment / group生成を省略。[同条件の速度・容量](docs/internal/in-list-performance.md)を保存し、不要な行値実装の除去も検査。一般の結合・SET値の保持は後続として残す。
- [x] **P12cの初期範囲**: 非相関の単一表IN SELECT、一般source、DMLのliteral / bind INへcacheを拡張。4,096 entry / 推定256 KiBを保持前に共有判定。再bind・restore・相関・大payload・NULL・collation・コード除去を検査。[範囲と計測](docs/internal/in-select-performance.md)
- [x] **P13のUPDATE FROM**: 既存のrowid / IPK探索に列slot評価を接続。対象・sourceの列、SET・全predicateを準備し、必要時だけEnvironmentを生成。全SET確定後の書込順は維持。[前後比較](docs/internal/update-from.md)
- [x] **C02の代表行**: 単一MIN / MAXで代表が一意、または同点の参照列値が完全に同じ入力を受理。曖昧な値・複数極値・volatile引数は拒否し、INSERT SELECTの非変更を検査。[契約](docs/internal/aggregate-representative.md)
- [x] **S03の整数・文字列format**: format / printfを独立した関数群に追加。64bit整数、幅・精度・Unicode・NULL・上限を差分検証。版差のある空formatと未対応変換は明示拒否。[範囲](docs/internal/format-functions.md)
- [x] **S02の初期範囲**: 任意選択の増分pager、上限付きclean cache、Memory / IndexedDBのpage provider、同一transactionのLTX file / checksum状態を追加。rowidを保つUPDATEを対象にし、構造変更は全量writerへ戻す。JS / Wasm / MoonBit、native SQLite・実Litestream復元、abort / stale / ACK消失を検査。[利用方法](docs/incremental-pager.md) / [実装と計測](docs/internal/incremental-pager.md)
- [x] **S02のcheckpoint接続**: `AotDatabase`の任意ページ保存、logical / page二重CAS、同一strict transactionのcheckpointとACK済みoutbox回収を追加。旧inline履歴の切替、再開・送信再試行、abort / ACK消失を検査。[契約・利用方法](docs/incremental-pager.md#existing-durable-checkpoint-adapter)
- [x] **S02の実IndexedDB計測**: 5,000 / 100,000行、通常更新とlogical snapshotを分け、時間・全record提出量の推定・CDP観測peakを採取。全15構成のLTX / SQLite byte一致とnative integrity、reopen / ACK回収を確認。[結果と定義](docs/internal/incremental-pager-idb.md)
- [x] **S02のbinary CRC**: 8 byte / pageのCRC recordと小さいsealed headerへ分離。通常は変更分だけを読み書きし、page / LTX / logical stateと原子的に確定。旧JSON API・移行・JS / Wasm・破損拒否・再開を検査。[同じbundleの比較](docs/internal/ltx-page-checksums.md)
- [x] **S02のlogical snapshot（永続AOT）**: 全DBのJSON tree生成・hostでの再parseを、最大64行のbinary chunkへ分割。旧JSON reader・任意providerのfallbackを残し、snapshot / journal / page / CRC / LTXを同じstrict transactionで確定する。JS / Wasm、行制約・破損・欠落・abort・ACK消失・再開を検査。追加メモリは全chunk bytesに比例し、一定量にはまだ抑えていない。[契約と計測](docs/internal/logical-snapshot-chunks.md)
- [x] **S02の差分logical checkpoint**: immutableな旧partを世代付きmanifestから再利用し、変更blockだけを符号化。metadataだけなら新partを保存しない。旧partのGC・journal clear・page / CRC / LTXを同じstrict transactionに含め、旧形式移行、世代不一致、破損、abort、ACK消失を検査。初回とcold再開後の最初のcompactionは全量。[契約と比較](docs/internal/incremental-logical-checkpoint.md)
- [x] **R02のoutbox上限対応**: 既定128件でcheckpointを保留し、SQLの論理保存を継続する。再読込後も保留を判定し、検証済みACK回収後に最新SQLをLTXへ反映。再接続は既存pendingの送信→checkpoint→追加分の送信を最大2巡とし、ACK消失・実IDB・本家復元・Worker UIを検査。[契約と検証](docs/internal/aot-outbox-backpressure.md)
- [x] **V02のDrizzle relational query（1段の関連）**: `db.query.*`の`findMany` / `findFirst`を、Drizzleのselectionから列ごとの型で復元する。関連行のJSONは整数を`bigint`のまま読み、int64・safe number・BLOB拒否をトップレベルと揃える。Drizzle公式mapperの結果と本家Node・JS / Wasm・SQLite WASMで照合し、npm tarball consumerで`/full`の実行と既定entryの拒否を確認。relationの中のrelationは、scalar subquery境界のJSON subtypeがSQLite 3.53.4（残す）と3.54.1（落とす）で逆になるため、SQLike engineでは明示拒否を維持。ブラウザIDB・実DOのe2eは未追加。[範囲と値の規則](docs/internal/drizzle.md#relational-query)
- [x] **P12c後続（一般RHS・DML）**: 外側の行を読めないものとしてprepare検証を通るIN SELECTを、JOIN・集約・compound・CTE・view・内側のsubqueryを含めて再利用。INSERT / UPDATE / DELETEの可視性と評価順をSQLite 3.53.4 / 3.54.1に合わせた。WHEREの全行先行判定、行に依存しないsubqueryの文ごとに一度の評価、RETURNINGの対象表規則とAFTER trigger前の計算、INSERT VALUESの先行評価、trigger・FK cascadeが変えた行の再読込。DMLのIN SELECTはその保持結果へhash探索を作る。WITHOUT ROWID表は元の主キーで読み直す。相関subquery内の判定は囲むCTEを解決したまま行い、viewは参照ごとに結果を持つ。70例を6経路で差分検証し、optimizer無効時の除去も確認。[可視性と評価順](docs/internal/dml-subquery-visibility.md) / [範囲と計測](docs/internal/in-select-performance.md)
- [x] **P13後続（UPDATE FROM一般結合）**: rowid探索を使えない結合で、対象列とRHS列の`=`をprepare時のaffinity / collationでhash化し、候補だけを完全なWHEREで再評価する。WHERE全体が例外を出さない式で、UTF-8 DB、実体化結果のmetadataがlayoutと一致する場合に限る。集約subqueryの一般GROUP BYもhash化した。SET値の書込前確定はSQLiteと同じく維持し、trigger・FK動作のない表では書込時の再探索を省いた。28値×8型の比較行列、複数一致の拒否、100万組上限、UTF-16・trigger・FKを6経路で差分検証し、optimizer無効時の除去も確認。[範囲と計測](docs/internal/update-from.md#一般結合のhash探索)
- [x] **S04（先頭WITHのUPDATE・行値SET）**: 文のCTEを、名前を書いた各SELECTへparse時に付け加え、SQLiteと同じくそのFROMのscopeで解決し評価ごとに計算し直す。前方参照・RECURSIVE省略の再帰・未使用CTE・重複名・循環参照を本家と揃えた。`SET (a,b)=(…)`は同じ幅のリストを任意機能なしで展開し、subquery形式は最初の行（なければNULL）を`rowValues`で代入する。FROMのない`UPDATE t AS d`を行ごとの評価へ直し、trigger本体でも許可。`(VALUES …)`のscalar / IN subqueryも受理。SQLiteが文で一度だけ計算しうるCTE（2回以上の参照・再帰）で変更される表を読むものをSET / RETURNINGから参照する形、入れ子WITHでの名前の再定義は明示拒否。36例を6経路で差分検証し、拒否時の非変更、trigger / FK、parserなしのcatalog、baselineの拒否も確認。相関subqueryの行値SETは列ごとに評価する（結果は同じで費用は列数倍）。[範囲と拒否条件](docs/internal/update-with.md)
- [x] **S05（named WINDOW・EXCLUDE）**: 既存のwindowFunctions内で、WINDOW句・`OVER name`・`OVER (base …)`をparse時に解決し、PARTITION / ORDER BY / frameの上書き規則と文言を本家に合わせた。WINDOW句内の上書き違反は未使用でも拒否し、未使用定義の列は解決しない。`window`だけの別名も維持。EXCLUDE CURRENT ROW / GROUP / TIES / NO OTHERSをROWS / RANGE / GROUPSで評価し、frame種類の文字列へ記録してcodecを変えず、知らない種類を以前のreaderが拒否することを確認。引用付きwindow名、重複名の参照、前方・自己・不明のbaseは明示拒否。35例を6経路で差分検証し、拒否時のcatalog失敗と機能除去も確認。[範囲と拒否](docs/internal/named-window.md)
- [x] **S03後続（浮動小数点format・ordinal・追加escape）**: `%f / %e / %E / %g / %G`を本家の`sqlite3FpDecode`と浮動小数点printfの整数演算移植で実装した。10の冪の表と128 / 160bit積、桁列での四捨五入、16桁（`!`で20桁）の上限、`%!.17g`の短縮、`# / ! / , / 0`、無限大を本家と揃えた。`%r`、`%#q / %#Q`、後に書いた符号flagを優先する規則も追加。3.53.4 / 3.54.1の浮動小数点経路が同じことを確認し、両版それぞれとの4,128,960組のfuzz、6経路の差分と両版の一致、1 MiB上限での原子性、コード除去を検査。formatを使うruntimeはBrotli約2.4 KiB増、使わないruntimeは不変。`%j / %J`は版差のため拒否を維持。[範囲と計測](docs/internal/format-functions.md#浮動小数点)
- [x] **S03後続（unistr・unhex・likelihood）**: 関数群`unistr`（`unistr / unistr_quote`）・`unhex`・`likelihood`（`likely / unlikely / likelihood`）を追加した。`%#Q`と`unistr_quote`は同じescape処理を共有し、埋め込みNUL・区切り文字・NULLを本家と揃えた。`likely`系は値とJSON subtypeを保ち、列のcollation / affinityは引き継がない。`likelihood`の第2引数は0.0〜1.0の浮動小数点literalに限り、本家と同じ文言でprepare時に拒否。surrogateとU+10FFFF超の`unistr`はportable TEXTに入らないため明示拒否。両版の一致を確かめた17問を6経路で差分検証し、生成列・式索引、拒否時の非変更、関数群ごとの独立選択とコード除去を検査。使わないruntimeはJS +698 / Wasm +524 bytes（Brotliでは最大+95）。libm依存の数学関数・乱数・日時は別の関数群として残す。[範囲と計測](docs/internal/text-escape-functions.md)
- [x] **P12c残り（相関subquery内CTEの実体化）**: INSERT / UPDATE / DELETEの式の中で、SQLiteが文で一度だけ計算するCTE・FROM subquery・view（平坦化されず、2回以上展開されるかRETURNINGから届くか、外部結合・CROSS JOIN・平坦化されない項の後にあるもの）を、計算時点を揃えられる形で同じく一度だけ計算する。同じSELECTが2回読むCTEはそのSELECTの開始時、先頭WITHのCTEは読むSELECTがすべて開始時に計算する形の場合。揃えられない形で変更される表を読むものは書込前に明示拒否し、catalog構築でも拒否する。WITH UPDATEの一律の拒否を外した。CROSS JOINはIR形式を変えずに記録し、JSON AOTではCTE本体を名前で繋ぎ直す。45例を6経路で差分検証し、拒否21例の非変更と両版の一致も確認。外部結合のWHEREによる単純化は拒否側に倒す。[条件と残る差](docs/internal/cte-materialization.md)
- [x] **P12c残り（INSERT SELECTの逐次挿入）**: SQLiteが1行ずつ挿入する場合（INSERT triggerもRETURNINGもなく対象表を読まない）、一つのarmでGROUP BY・集約・window・ORDER BYのないSELECTを行ごとに、ORDER BYのないUNION ALLの鎖をarmごとに進め、各行を挿入してから次の行を計算する。SELECTの`last_insert_rowid()`が前の行を見て、`changes()`は文の前の値、後の行の失敗は前の行の制約違反の後に出る。計画で計算時点が決まる形（ORDER BY・GROUP BY・window・UNION / INTERSECT / EXCEPT）やFROM項の中で`last_insert_rowid()`を読むもの、REPLACE / DO UPDATEのtrigger・外部キー動作が変えうる表を読むものは書込前に明示拒否する。値の個数はSELECTを動かす前に検査し、文言を本家に揃えた。受理51例・失敗12例・拒否18例を6経路で差分検証し、両版の一致も確認。FROMの結合で起こるエラー後の`last_insert_rowid()`は異なる。[条件と残る差](docs/internal/insert-select-streaming.md)
- [x] **P14（UNIQUEの衝突検査）**: INSERT / UPDATE / UPSERT / REPLACE、CREATE UNIQUE INDEX、SQLite画像のimportが衝突を全行の走査で調べていたのを、列だけの索引（部分索引を含む）は問い合わせと共有する整列した索引のコピーの範囲検索にした。コピーは索引ごとに約log2(行数)回走査した後で構築し、書込で更新する。8個に達すると他の表の古いものから捨てる（同じ表の索引どうしは追い出し合わない）。検査の順序を本家に揃えた（ON CONFLICTの対象、rowid、索引を新しい順。CREATE TABLEの制約は書いた順で、整数でないPRIMARY KEYの位置は衝突時に文を読み直す）。文言も`t.a` / `t.a, t.b` / `index 'name'` / `t.rowid`にした。対象のないDO UPDATEが別の行を更新し、REPLACEが別の順に削除していた（外部キー動作・triggerで見える）不一致を直した。12構成を6経路・両版で差分検証し、取り消し・importもJS / Wasmで確認。5,000行のUNIQUE索引付き画像のimportはJS 88.0s→0.47s、Wasm 4.88s→71ms、全keyのUPDATEはJS 56.0s→0.25s、Wasm 3.52s→23ms。SQLite画像の読込が隣接したfragment（合計4 bytes以上）を誤って拒否し、4万行以上の画像をimportできなかったのも直した。[順序・計測・残る差](docs/internal/unique-conflict.md)
- [x] **P12c残り（CTE解決・LIMIT範囲）**: WITH句の前方参照を参照順に並べ替えて解決し、文が辿らないCTEはIRから外して評価しない。RECURSIVEなしの再帰、複数armのseed、自己参照・循環・重複名の拒否と文言を本家に合わせた。LIMIT / OFFSETは列のない範囲で解決し、外側の列は`no such column`、そのSELECTのCTEはsubqueryから読める。60例を6経路・両版で差分検証し、拒否時の非変更とcatalog構築時の拒否も確認。外側のWITHで外側の行を読むCTEを内側のLIMIT subqueryが読む形は受理のまま。[範囲と残る差](docs/internal/cte-resolution.md)
- [x] **S05（windowを使うSELECTの出力順）**: 本家の`sqlite3WindowRewrite`と同じ段にwindowを分け、最初のwindowと等しいもの（PARTITION BY・ORDER BY・frame、順位関数は固定frame）を最後に、残りを深い段から安定に並べ替えて計算する。行は最初のwindowの順に出て、同点の並び・ROWS frame・LIMITも本家と揃う。ORDER BYが結果列を指す項（AS名・列番号・同じ式）と式の中のAS名は本家と同じくコピーのwindowで並べ、DISTINCTがなければその値を表示する。同時に、ORDER BYの式の中でFROMの列をAS名より優先し、`+2`を列番号として扱い、範囲外の列番号を本家の文言で行がなくても拒否するようにした。`EXCLUDE NO OTHERS`はEXCLUDEなしと区別して記録する。51文を6経路で差分検証し、両版の一致、以前のcatalogの`RowNumber`、INSERT SELECTのrowid順も確認。GROUP BYの出力順、本家が捨てるsubqueryのORDER BY、実体化したCTE、索引・結合順による入力順は残る差として下に分けた。[計算順と残る差](docs/internal/window-order.md)
- [x] **S05（GROUP BYとFROM subqueryのORDER BYによる出力順）**: GROUP BYのgroupを本家のsorterと同じくkeyの順（各項のcollation、NULL < 数値 < 文字列 < BLOB）に並べ、groupを並べるORDER BY（SELECTのもの、windowの最も深い段の並び、compoundのarmが持つコピー）がGROUP BYと同じ項数なら各keyに同じ位置の項のDESCを受け継がせる。FROMのsubquery・view・CTEのORDER BYは、本家と同じく、集約でなくLIMITがなく、外側にORDER BYかFROMの2項以上があり、window・count / min / max以外の集約・UPDATE FROMのどれもない場合に捨て、その式を評価しない。UNION ALL以外の演算子の下のarmはORDER BYがあるとして判定し、EXISTSは展開したsubqueryのORDER BYを捨てる。本家が外側へ展開するsubquery・viewは、そのFROMの項を外側の情報で判定する。CTEは参照ごとに判定し、どの参照も読まない形のエラーは出さない。123文を6経路で、本家が残すORDER BYのエラー11文を本家と差分検証し、両版の一致も確認。索引による順序、LIMITのあるsubqueryの展開、FROMの1項を読むCTEの展開、文で一度だけ計算するCTE、scalar subquery・EXISTSの中のcompoundの版の差は残る差として記録した。[規則と残る差](docs/internal/group-order.md)
- [x] **C02（GROUP BYの列番号・AS名・collation付きkey、集約の結果列のsubquery）**: GROUP BYの列番号（COLLATEの下の32bit整数、`*`の展開列を含む）とAS名を、本家の`resolveOrderGroupBy` / `lookupName`と同じく結果列のコピーへ置き換え、項の一番外のCOLLATEを残す。WHERE・ON・HAVINGのAS名もFROMの列を優先して解決し、相関subqueryは自分のAS名を外側の列より先に読む（以前は外側の列を読んでいた）。範囲外の番号、GROUP BYの集約・window、AS名経由のwindowを本家の文言と順序で拒否する。集約の結果列はGROUP BYの項とCOLLATEを外し列を解決して比べ、外側のSELECTの列は受理する。結果列のsubqueryは、GROUP BYの列だけ（MIN / MAXがあればこのSELECTの列なし）を読む場合に各groupの最初の行で評価する。外側の列だけを読むsubqueryの集約（本家は外側の集約にする。以前は行ごとの値を返していた）と、subqueryから囲むSELECTのAS名を読む名前（以前は外のFROMの同名の列を読みえた）は明示拒否に変えた。160文を6経路で、エラー46文を本家と差分検証し、拒否29文の非変更と本家3.53.4 / 3.54.1の一致も確認。TRUE / FALSEのAS名・列、RIGHT / FULL JOIN USINGのkey、ORDER BYのsubqueryが読むAS名とCOLLATEの下のAS名、引数にsubqueryを持つ外側の集約、GROUP BYとONのエラー順も本家に合わせ、AS名で前のviewを読むviewの連鎖と入れ子の集約のsubqueryの準備を段数に比例させた。 [規則と残る差](docs/internal/group-resolution.md)
- [x] **C02後続（subqueryの外側の集約とsubqueryから読むAS名）**: 引数が外側のSELECTの列だけを読む集約を、本家の`sqlite3ReferencesSrcList`と同じくそのSELECTのgroupで計算する内部の参照に置き換えた（`SELECT (SELECT sum(t.w)) FROM t`は1行）。結果列のsubqueryに移る集約はSELECTを集約にし、HAVING・ORDER BYのものは集約するSELECTのgroupで計算し、単一MIN / MAXの代表行の判定にも数える。置けない場所（WHERE・ON・GROUP BY・集約しないSELECTのORDER BY・集約の引数・windowと同じSELECT）は本家の文言で拒否する。WHERE・ON・GROUP BY・HAVINGのsubqueryの名前は、本家の`lookupName`と同じく間のFROMになければ囲むSELECTのAS名として、結果列を置いた場所で読み、collation・affinity・JSON subtypeとエラーを保つ。ORDER BYのsubqueryから集約の結果列・MIN / MAXのSELECTのAS名を読む形と、AS名のコピーが持ち込むsubqueryも受理した。150文を6経路で、本家と同じ文言のエラー17文を差分検証し、残る拒否30文の非変更と本家3.53.4 / 3.54.1の一致、describeCatalogの型の健全性も確認。集約を置けない場所のEXISTSの結果列に移る集約、FROMのsubquery・CTE越しのAS名、CTEの本体・FROMのsubquery・subqueryのGROUP BYから移る集約、RIGHT / FULL JOIN USINGの片方の名前のkeyは残る差として明示拒否。NULLIF・行値の照合順序をCAST・単項+・AS名のコピー越しに本家と揃え、関数呼出しのないcatalogのAOT buildでもAS名のコピーを評価でき、CRUDだけのAOT buildからはsubqueryの機能ごと外した。[規則と残る差](docs/internal/group-resolution.md#外側の集約)
- [x] **T01（DDLに対する型推論）**: `describeCatalog(source, { types })`で、DDLと名前付きクエリから各クエリのパラメータ・結果列のstorage class・NULL可否・出所（表・列・宣言型）とTypeScriptのtupleを返す。名前はengineのprepareと同じ処理で解決する。既定の`declared`は宣言型を信頼し、`sound`はSTRICT・NOT NULL・INTEGER PRIMARY KEY・affinityの変換だけを仮定する。出所69文を本家の列metadataと、60の読取りと4つのRETURNINGの全ての値を本家と6経路で、空・宣言どおり・全storage class・無限大のデータに対して検査。検査で見つかった`abs()`のTEXT / BLOB（本家は常にREAL）と、TEXTをREALとして読むときと単項マイナスの負のゼロの差も直した。[利用方法](docs/describe-types.md) / [規則と検証](docs/internal/describe-types.md)
- [x] **T01後続（Vite d.ts・行のmapper・Drizzle・CHECK・PRAGMA）**: Vite pluginのd.tsを`describeCatalog`の型でクエリごとに型付けし（`execute` / `prepare` / `values` / `get`の引数と行。`rowObjects()`は列名をkeyにしたobjectを返し、`types: false`で以前の型に戻せる）、生成したengineが返す全ての値と列名がd.tsの型に入ることと、型の合わない呼出しを`tsc`が拒否することを確かめた。`compareDrizzleSchema`はDrizzleのtableとDDLを比べ、表・列の過不足、Drizzleの列が読まない記憶クラス、NULLの両方向の不一致を報告する。16種類のDrizzle列×14の宣言型で、差のない列が許される全ての値を列のTSの型へ読むか明示的に拒否することを、本家・公式SQLite WASM・SQLike JS / Wasmと6経路の値で検査した。`typeof()`と`IS [NOT] NULL`を調べるCHECKで両モードの型を絞り、catalogが読む12のPRAGMAの結果を型付けして、本家と6経路の値で検査した。表を指定しない`foreign_key_check`の行の順序が本家と違うことを見つけ、記録した。[Vite](docs/vite-aot.md) / [Drizzle](docs/drizzle.md#ddlとの差の検査) / [規則と検証](docs/internal/describe-types.md)
- [x] **C03（`foreign_key_check`の行の順序）**: 表を指定しない`PRAGMA foreign_key_check`を、本家の`hash.c`を再現したschemaのhash表の順に表を、走査順（rowid、WITHOUT ROWIDは主キーのcollation・DESC）に行を、行ごとに`fkid`の順に外部キーを調べるようにした。hashは接続内のCREATE / DROP、ALTER TABLEの読み直し（`sqlite_master`を書き換えた後の失敗を含む）、schemaを変えたtransactionのROLLBACK / ROLLBACK TO、SQLite画像の記録の順を追う。bucketの数がpointer幅とallocatorに依存する点は64-bitの本家に合わせ、32-bitの公式WASMとは31要素以上で違うことを記録した。親は書いた名前で返し、親のない外部キーとviewの親も本家に合わせた。本家（3.53.4 / 3.54.1）との接続内・import・論理画像の復元・乱数の履歴の比較と、6経路で検査した。[規則と残る差](docs/internal/foreign-key-check-order.md)
- [x] **C03後続（ALTER TABLEを本家と一致させる）**: RENAME TO / RENAME COLUMN / ADD COLUMN / DROP COLUMNを本家の`alter.c`と同じ順序で検査し、同じ文言で失敗させる。表・schema表・衝突・予約名`sqlite_x`・viewの検査、`RENAME COLUMN a TO a`の成功、view・triggerの事前検査（`error in view v: …`）、読み直しと事後の検査（`error in index i after drop column: …`）と失敗後のschemaの復元、ADD COLUMNの行がある表だけの検査とquick checkを本家に合わせた。名前の書き換えは本家と同じtokenを同じ引用で置き換え、INTEGER PRIMARY KEYとrowid、compoundのORDER BY、UPSERTの`excluded`、USINGのview、triggerのUPDATEの別名による拒否も再現する。ADD COLUMNのCHECK・REFERENCES・VIRTUAL生成列と、生成列を持つschemaへのRENAME / DROP COLUMNの明示拒否をやめた。triggerの本体とWHENが修飾のない名前でtriggerの行を読めていた（本家は`no such column`）のも直した。調査の892の場合のうち874が本家（3.53.4 / 3.54.1）と一致し、残る18は構文エラーの文言と、未対応として拒否する空の表へのSTORED列・`random()`のDEFAULT、`legacy_alter_table`。代表的な場合を本家とJS / Wasmで比べるテストを加えた。[規則と残る差](docs/internal/alter-table.md)
- [x] **C03後続（WITHOUT ROWIDの主キーのDESC）**: 表の制約`PRIMARY KEY(a DESC, b)`のDESCを、parserが捨てた向きを表のSQLから読み戻して保持し（model・JSON画像・binaryのwire・schemaIdは変えない）、表を走査するSELECTを`foreign_key_check`・UPDATE FROMと同じ主キーの索引の順（collation・DESC）で返す。INTEGER PRIMARY KEYのrowidの別名と索引の作成順の規則は変えず、先に作る宣言のままの同じ列のUNIQUE制約が主キーの索引になって昇順になる規則と、重複した列の最初の向きを本家に合わせた。主キーの索引と、`CREATE INDEX`の後ろに付く主キーの列の`index_xinfo`の`desc`を返し（UNIQUE制約のものは本家と同じく昇順）、主キーとUNIQUE制約を持つ表の`index_list`の番号を`table_primary_slot`で読み戻して、以前の拒否をやめた。DESCの主キーを持つ本家のSQLiteファイルのimportも通る（以前は拒否）。DESCを無視するスキーマ形式4より前のファイルは、スキーマ形式4ならDESCになる索引（主キーの索引か`CREATE INDEX`の索引）があれば明示拒否する。6経路で走査74文・metadata 53文・`CREATE INDEX`の索引のmetadata 24文、UNIQUE制約との13の組み合わせ、本家のファイルのimportと画像の復元、スキーマ形式1のファイルを差分検証し、両版の一致も確認。索引で満たすORDER BY / GROUP BY（S05）、UPDATE / DELETEの対象の順、主キーの重複した列は残る差として記録した。[規則と残る差](docs/internal/primary-key-order.md)
- [x] **C03後続（UPDATE / DELETEの対象の順）**: 対象の行を本家と同じ走査の順（rowid、WITHOUT ROWIDは主キーの索引のcollation・DESCの順）に書き、RETURNINGの行・triggerの実行・外部キーのaction・行ごとのUNIQUE / NOT NULLの検査をその順にした（以前は行を保存した順で、`INSERT OR REPLACE`で置き換えた行は最後だった）。外部キーのactionは本家の`sqlite3FkReferences`の順（schemaのrecordの逆順の表、宣言の逆順の外部キー）に回り、子の行を走査の順に集めてから1行ずつ読み直す。順が見えない文（RETURNING・trigger・外部キーのaction・文の衝突の指定・SETのsubquery・SETのRAISE・変わりうるUNIQUEのkeyのないUPDATE、RETURNING・trigger・外部キーのactionのないDELETE）は速い保存した順のまま書き、失敗したときだけ走査の順で最初に失敗する行の文言を返す。並べる比較の大半を占めるTEXTの比較を、UTF-8に符号化せずに同じ順で行うようにした。6経路の33文と、JS / Wasmの7つの場合を本家と比べ、両版の一致も確認。triggerもRETURNINGも外部キーもない文で本家がWHEREを満たす索引の順に書く場合は残る差。[#23](https://github.com/mizchi/sqlike/issues/23)の1。[規則と残る差](docs/internal/write-order.md)
- [x] **S04後続（本家が読まない行と式）**: 本家が値の決まった時点で計算をやめる式と、読まない行の結果列を計算しないようにした。値としてのAND / ORは32 bitのliteralとTRUE / FALSEで決まる辺を畳み、subqueryを持つ辺を他方で決まれば計算しない。条件（WHEREの項・CASE WHEN・iif・HAVING・FILTER・ON・triggerのWHEN・CHECK・部分索引）は決まった辺で止まる。WHEREは項に分け、FROMを読まない項を走査の前に一度だけ、索引のない1つの表では残りを節の順に試す。LIMITを行を読む前に計算し（0でなければOFFSETも）、LIMIT 0は行を読まない。sorterを使わない走査（ORDER BYなし、rowid、WITHOUT ROWIDの主キーの先頭の列）と、索引のない1つのrowid表のGROUP BYのgroupはLIMITで止め、OFFSETの行の結果列を計算しない。集約は、AND / OR・CASE・coalesce・iifが読まないものとscalar / IN subqueryに移るものも含め、HAVINGの前に全て計算する。GROUP BYの項と定数だけを読むHAVINGの項は本家と同じくWHEREへ移し（`havingToWhere`）、EXISTSはkeyの順に読むgroupの集約を最初に残すgroupまで計算する。1つの表を読むSELECTでは、`列 = 定数`が他の項の列を決める本家の定数の伝播（`propagateConstants`）を同じ回の順に行い、決まった項を走査の前に試す。置き換えた列の定数は項がその列を読む時にだけ計算し、行の列を読まない左の項の、値が2つ以下のINと条件としてのBETWEENは決まった所で止まる。scalar subqueryとEXISTSはLIMITを`<> 0`（なければ1）に置き換え、UNION ALLのarmはLIMIT / OFFSETを共有する。6経路の71文と、JS / Wasmの14の場合を本家と比べ、部分索引のSQLiteへの書出しを本家の`integrity_check`で確かめ、両版の一致も確認。結合・平坦化されるFROMのsubquery / view / CTE・sorter・DISTINCT・window・索引を持つ表は全てを評価する（本家より多く評価する向きの差）。定数の伝播を行わない結合・UPDATE FROM・平坦化されるsubqueryと、置き換えた列を行の値で読む項には、本家だけが失敗する文が残る（以前からの差）。[#23](https://github.com/mizchi/sqlike/issues/23)の2。[規則と残る差](docs/internal/evaluation-order.md)
- [x] **S03後続（random / randomblob と PRAGMA user_version / journal_mode）**: 関数群`random`を本家の`random.c`と同じChaCha20の生成器で追加し、hostがWeb Cryptoの44 byteで最初の文の前に鍵を入れる（種のないruntimeは明示拒否）。相関しないsubqueryは本家と同じく文の実行に1回評価し、本家が平坦化して結果列を読むたびに計算し直し得る文は明示拒否する。`PRAGMA user_version`は`sqlite3Atoi`と同じ値の読み方で、transactionの取消・JSON image・差分・SQLite fileのheaderに保存する。`journal_mode`は本家の`:memory:`と同じく常に`memory`。PRAGMAの値の構文を`parse.y`に合わせ、真偽値PRAGMAを`sqlite3GetBoolean`と同じに読む。CHECK制約のrandom()は、格納済みの行を検査し直す復元と食い違うため明示拒否する（本家は置ける）。random不使用のcatalogの増分はJS 761 B / Wasm 1.8 KB。[仕様と残る差](docs/internal/random-and-pragma.md)
- [x] **C03後続（書き込みの外部キーの検査）**: 書き込みの外部キーの検査を、本家と同じく文の準備で行うようにした。親の表を消した子では、keyの列を書く文だけが`no such table: main.p`で失敗し、他の列のUPDATEは成功する。keyのない親とviewの親は、本家が調べる文（DELETE、指される列のUPDATE、複数の書き込みのINSERTなど）を、行の数によらず`foreign key mismatch - "c" referencing "p"`で失敗させる。外部キーの動作（CASCADE・SET NULL・SET DEFAULT）と、文が起こすtrigger（BEFORE / AFTER、WHENによらない）を本家の順に辿って準備し、外側のOR REPLACEもtriggerの中のINSERTに及ぼす。外部キーを有効にした本家と85例を、JS / Wasm、動的 / preparedで比べた（mainは67例が違った）。毎回の準備は、schemaと外部キーの設定が変わるまで再利用する。full JS +10.3 KB（0.95%）、aot-crud JS +1.5 KB。[規則と残る差](docs/internal/foreign-key-writes.md)
- [x] **schema互換性の修正**: IF NOT EXISTS / DROPの種別判定・予約名・triggerの独立namespace、schema TEXT affinityを修正。物理rootpage / rowidは明示拒否し、snapshotとtrigger再適用はadapterの`schemaEntries()`契約で順序を保つ。

本家との差のうち実害が懸念されるものは[#23](https://github.com/mizchi/sqlike/issues/23)にまとめ、下の表はその優先度の順に並べる。

| 順番 | ID / 優先度 | 作業 | 完了の判断 |
| --- | --- | --- | --- |
| 1 | C03後続 / P3 | 文が増やした外部キーの違反だけを数える（[#23](https://github.com/mizchi/sqlike/issues/23)の影響の小さいもの） | 外部キーを切って作った違反（親のない行、親の表がない非NULLのkey、keyのない親やviewを指す行）や、その状態の画像があっても、関係のない書き込みを本家と同じく成功させる。本家は文が増やした違反だけを数え、文の前からある違反では失敗しない。外部キーを有効にした本家と文ごとの成否を比べる。[現状](docs/internal/foreign-key-writes.md#残る差) |

### B03c: 最小CRUDをさらに軽くする（portable AOT完了時の記録）

同じソースの標準15 export版はJS **412.68 KiB / Brotli 77.43 KiB**、実行専用4 export版は**387.00 / 74.01 KiB**。JS約6.2% / Brotli約4.4%を削減。実行専用JS＋hostは**388.75 / 74.66 KiB**。13構成の個別API選択とhost込みを測定した。過去の403.42 KiBとは再リンク条件が異なるため、同条件対照の差で判断する。

- [x] API能力単位の到達・容量を測る。SQL JSON関数とProgram / 保存形式のJSON codecを区別する。
- [x] 実行、prepared handle、snapshot / restore、host transaction、deltaをグラフと型へ反映。SQLite / LTXの従来のfeature選択も維持し、内部rollbackは削らない。
- [x] 同じcatalog・同じ索引 / optimizer設定で比較し、最終成果物とhostを測定。deltaのみ除外した構成でも従来hostのrestore / rollbackを検査。
- [x] JS / Wasm・MoonBitソースで同じ契約を使用。不足ABIは接続作成前に拒否し、無効snapshotの読込拒否、未使用export / parser / optimizerの除去、外部consumerからの非公開API拒否を検査。

### B03d: AOTの共有処理を削る

- [x] 最小SELECT・最小CRUD・Vite既定CRUDを同条件で計測。最小CRUDのエンジンは396,291 → 373,203 B、Brotliは75,790 → 73,358 B。[計測と残る候補](docs/internal/aot-minimum-size.md)
- [x] 関数能力を直接Bool判定し、Expr / DataStatementのJSON decoderをwire契約から生成。無効なvariantはfieldを読む前に拒否する。
- [x] GROUP BYを集約関数と別の能力として収集。最小構成から不要な集約出力検証を除き、GROUP BYのみのSQLもJS / Wasmで差分検証する。

### B03e: 式の種類から必要な処理だけ残す

- [x] call / subquery / cast / case / betweenの5分類をtyped IRから収集。DDLの式や未到達のCASEも追跡し、JSON / binary readerとprepare / evaluateを同時に制御する。[結果と契約](docs/internal/aot-expression-size.md)
- [x] CASTのBoundExpression経路と、LIKEの関数検証dispatcherへの依存も切り分ける。LIKE・CTE・windowと、無効catalogの拒否をJS / Wasmで確認する。
- [x] window等の内部依存はグラフで閉じ、実際の能力定数を`plan.constants`から出力する。Z3で121ノード・155辺の宣言を再検証する。
- [x] 最小CRUDは373,203 → 356,104 B、Brotli 73,358 → 70,752 B。既定の索引・optimizer設定を維持したVite CRUDも387,678 Bへ縮小する。

### B03f: schema readerとSELECT構造を削る

- [x] FK・triggerのJSON / binary readerを、featureが有効な分岐からだけ参照する。optional fieldの既存形式、無効catalogの拒否、CASCADE・triggerの結果を検査する。[契約と計測](docs/internal/aot-structure-size.md)
- [x] source / orderBy / distinct / limitOffsetの4能力をtyped IRから収集し、不要なSource reader・FROM展開・最終sort・重複検査・LIMIT評価を除去する。windowの内部sortと集合演算は独立に残す。
- [x] 最小SELECTは300,762 → 279,898 B、最小CRUDは356,104 → 346,601 B。Brotliは61,008 → 57,231 B / 70,752 → 69,209 B。既定の索引・optimizer選択を維持し、READMEも更新する。

### B03g: 既存形式のまま小さくできる範囲

- [x] Selection / Table等のstruct JSON readerと、必須・optionalのフィールド取得を共通化。テスト専用のderive版と、受理・拒否・成功値を比較する。[範囲・費用・計測](docs/internal/aot-compact-size.md)
- [x] FROMなしのcatalogからpoint / simple scan / table集約のprepare・実行参照を切る。既定の索引・optimizer設定は維持する。
- [x] 最小SELECTは279,898 → 269,205 B、最小CRUDは346,601 → 341,255 B。Brotliは57,231 → 54,798 B / 69,209 → 67,751 B。READMEにVite既定のSELECT構成も追加する。
- [x] JSON readerのJS / Wasm microbenchmarkを保存。Wasmでは遅い平均とばらつきもあり、速度改善とは判断しない。既存API / wireを保った小型化はここで区切り、schema能力・typed ABI・query形状による選択は後続に残す。

## P0: 次のリリース前に確認すること

- [x] **意味lintの初回判定と採用箇所の修正**。プロファイルからキーを読み込み、8,518対象・回答欠落0で全体判定を記録。誤った拒否理由・private helper名・古いコメントを修正し、変更した15ファイルを3回再判定した。[結果と採用判断](docs/internal/semantic-lint.md)
- [ ] **意味lintの残余候補をレビュー**。初回530候補すべてを承認したわけではない。変更範囲の再判定にも21候補が残る。FFIのJSON error / sentinel、IDB abort経由のrejectは既存契約を維持し、failure-pathのテストexcerpt不足と実際の未到達分岐、検証と派生値回復を兼ねる関数名などを個別に照合する。cutoff変更で指摘を消さない。
- [x] **V03 — 0.2.0の性能・配信基準を再採取**。11月20日にP0必須レポート、最小AOT・entry別・CRUD容量、browser bundle・catalog比較と図表、Z3記録を再採取した。`just p0-check`でsource / artifact hashと独立consumerを照合。既存のIN list / IN SELECT・row metadata・UPDATE FROM・DEFAULT・JSON reader・10万行の専用計測は、それぞれの日付のsnapshotとして保持し、現行値としてhashだけ更新しない。[準備記録](docs/internal/release-0.2.0-preparation.md)
- [x] **R03 — entry分割を含む現行差分のLinux CIを確認**。公開commit `e4dcad8`で[4 jobが成功](https://github.com/mizchi/sqlike/actions/runs/44574482800)。MoonBit JS / Wasm各96件、Node584件、Chromium73件、601差分caseとZ3依存検証を確認した。ログとartifactのdigestを[公開記録](measurements/release-0.2.0.json)へ保存。CIの失敗を`tee`が隠す問題と、LinuxでのVite SQL即時修正の復旧を回帰テスト付きで修正した。
- [x] **R03 — 配布・移行手順を確定**。0.2.0としてmanifestを揃え、Mooncakes dry-run ZIPと独立したnpm tarballのJS / Wasm / browser consumerを確認した。既定機能の縮小に伴う`/full`への移行、各entryの型の独立性、JS engine併用時の重複を[英語の移行ガイド](docs/releases/v0.2.0.md)に記載。0.2.0をnpm / Mooncakesへ公開し、registry consumerとGitHub Releaseの全10 assetを確認済み。
- [x] **V04 — 0.3.0の計測を再採取**。12月22日にP0必須レポート、最小AOT・entry別・CRUD容量、browser bundle・catalog比較と図表、Z3記録を再採取した。性能はLinux x64のcloud container（Intel Xeon @ 2.10GHz・4 vCPU）での値で、0.2.0のApple M5の値とは比べられない。native Litestream付きの`just p0-check`（MoonBit JS / Wasm各99件、Node1069件、Chromium73件、601差分case）、npm tarball・Mooncakes archiveの独立consumer、公開済み0.2.0とのimage / catalog互換を[準備記録](docs/internal/release-0.3.0-preparation.md)に残した。Mooncakesは`moon publish --dry-run`がloginを要するため`moon package`で作ったarchiveを検査した。
- [x] **R04 — 0.3.0のサイズ増を判断**。2026-12-22、このサイズで公開すると決定。速度は改善済み: 同じ機械での比較で、少数行の通常SQLは0.2.0の0.28〜0.40倍（JS）・0.72〜0.93倍（Wasm）の時間になった。主因はASCIIの識別子をUTF-8経由で小文字にしなくなったこと（計測はSQL文字列を毎回渡し、毎回パースする）。prepared文・任意のstatement cache・AOT catalogでは名前解決も再利用する。サイズは、FROM・ORDER BY・集約を使わないcatalogからその解決処理を除き、0.2.0比で最小SELECT AOTがJS +18%、CRUD AOTが+21〜24%、baseline / fullが+37%（Brotliも同程度）。残りは結果列名・別名の置換・IN SELECT・衝突検査など全catalogが使うSQLiteの意味で、INSERT…SELECTの解析（CRUDの未minify JSで約42 KB）を外すには新しいcapabilityが要るため後続とする。[サイズ](docs/releases/v0.3.0.md#sizes) · [速度](docs/releases/v0.3.0.md#performance)
- [ ] **R05 — 0.3.0を公開**。準備PRのLinux CI、annotated tag `v0.3.0`、npm OIDC公開、Mooncakes公開、registry consumer、GitHub Release。
- [ ] **Issue #1の整理**。[既存の最適化Issue](https://github.com/mizchi/sqlike/issues/1)のUPDATE metadata・parse / prepare再利用・JSON writer・索引移動等は実装済み。完了証拠と残るcold build / ABI / plannerを照合して更新または分割する。既存Issue #1の本文は未更新。AOT容量改善の後続は[schemaの除去 #7](https://github.com/mizchi/sqlike/issues/7)・[binary初期化とtyped ABI #8](https://github.com/mizchi/sqlike/issues/8)・[optimizer選択 #9](https://github.com/mizchi/sqlike/issues/9)へ分割した。

## 機能の残り

下記は初期サポート済み機能の拡張。対応済み部分を未実装へ戻さない。詳細は[段階的な互換機能](docs/internal/staged-sqlite-compatibility.md)を参照。

- [ ] **S03 — scalarの残り**: libm依存の数学関数（三角・対数・pow等）、format / printfの`%j / %J`（3.54.1のみ）、有効数字が19桁を超える10進文字列のREAL変換（本家sqlite3AtoFは20桁目以降を捨て、SQLikeは正しく丸めるためCAST / formatの結果が異なる）。JS / Wasmと両版の丸め差を固定してから関数群ごとに追加する。[範囲](docs/internal/staged-sqlite-compatibility.md)
- [ ] **S04 — 行値・UPDATE・CTEの残り**: 行値のsubquery operand / IN右辺compound、trigger本体のUPDATE FROM、CTE MATERIALIZED指定、相関subqueryの行値SETを行ごとに一度だけ評価する改善、`WITH … INSERT`。本家が読まない行と式のうち残るもの：結合の項の外側のloopへの移動とLIMITでの打ち切り、平坦化されるFROMのsubquery・view・CTEのLIMIT、sorter・DISTINCT・windowを使う文のLIMIT、左の項が行の列を読むINとBETWEEN・定数でない値を持つ3つ以上の値のIN（いずれも本家が読まない行や式のエラーをSQLikeが出す）、定数の伝播の結合・UPDATE FROM・平坦化されるsubqueryと行の列も読む項（本家だけが失敗する。[残る差](docs/internal/evaluation-order.md#残る差)）。先頭WITHのUPDATEと行値SET、LIMIT / OFFSETとAND / ORの評価の範囲、EXISTS内の小数LIMITは対応済み。[行値](docs/internal/row-values.md) / [UPDATE FROM](docs/internal/update-from.md) / [WITH UPDATE](docs/internal/update-with.md)
- [ ] **S05 — window・集約の残り**: 集約代表行規則の残り（MIN / MAXのない集約のbare column・式のGROUP BY keyを読むsubquery）、集約を置けない場所のEXISTSの結果列に移る集約とFROMのsubquery・CTE越しに読むAS名、CTEの本体・FROMのsubquery・subqueryのGROUP BYから移る集約、結果が読まない集約のエラー（本家はgroupごとに確定して`integer overflow`を出す）、LIMITのあるsubquery・FROMの1項を読むCTEの展開によるORDER BYの扱い、本家が実体化するCTE（2回以上の参照・MATERIALIZED）でORDER BYが指すwindow列の値、索引による並べ替えの省略（逆順走査の同点、DESCの主キーの索引の順のGROUP BY）・covering index・結合順による入力順。windowを使うSELECTの出力順、GROUP BYのgroupの順と本家が捨てるsubqueryのORDER BY、GROUP BYの列番号・AS名・collation付きkeyと集約の結果列のsubquery、subqueryの外側の集約とsubqueryから読むAS名、named WINDOW・EXCLUDE、単一MIN / MAXの一意な代表行は実装済み。集約内ORDER BY / FILTERは実装済み。C02と重複して実装しない。[残る差](docs/internal/window-order.md#残る差) / [GROUP BYとsubqueryのORDER BY](docs/internal/group-order.md#残る差) / [GROUP BYの名前の解決](docs/internal/group-resolution.md#残る差) / [主キーの索引の順](docs/internal/primary-key-order.md#残る差)
- [ ] **S06 — schemaの残り**: CTASのcompound affinity・乱数を伴う重複列名・固定日時初期化、引用付きDEFAULT式、生成列のREAL affinity / STORED（`ALTER TABLE … ADD COLUMN … STORED`を含む）、TEMP、ATTACH / DETACH。[式DEFAULT / CTAS](docs/internal/schema-expressions.md) / [生成列](docs/internal/generated-columns.md)
- [ ] **S07 — trigger・競合処理**: BEFORE書込、INSTEAD OF、RAISE(FAIL / ROLLBACK)、INSERT OR FAIL / ROLLBACK、`INSERT OR REPLACE / OR IGNORE … ON CONFLICT … DO UPDATE`の対象外制約の置換・無視（現在は制約違反）、`UPDATE OR REPLACE / IGNORE`、複数のON CONFLICT句、列順の異なるON CONFLICTの対象、制約の`ON CONFLICT`句（現在は明示拒否）、prepare時のエラー後の`changes()`（本家は前の値を保ち、SQLikeは0）、REPLACEで解決するUPDATEの索引削除中に対象tableへ書くAFTER DELETE trigger（本家はSQLITE_CONSTRAINT_PINNEDの`constraint failed`、SQLikeは成功するか書戻し時のUNIQUE違反）。部分成功・文取消・transaction取消と同期journalを区別する。
- [ ] **S08 — JSON・日時の残り**: JSON tableの複合root・hidden入力制約・subtype追跡、JSON集約window等、JSON5 / JSONB、timediff / timezone。[JSON table](docs/internal/json-table-functions.md)
- [ ] **S09 — 診断・metadata**: 本家と異なるエラー文言（未知関数は本家`no such function`・SQLike`unsupported SQL function or arity`、LIMIT / OFFSETの型は本家`datatype mismatch`・SQLikeは`: LIMIT/OFFSET`付き、解決しないダブルクォートの名前は本家`no such column: "x" - should this be a string literal in single-quotes?`・SQLike`no such column: x`、構文エラーは本家`near "…": syntax error`・SQLikeは独自の文言、CHECKの失敗は本家が制約の名前か式の原文`CHECK constraint failed: a > 0`・SQLikeは表の名前`CHECK constraint failed: t`）、`sqlite_sequence`の表（AUTOINCREMENTの値を読む文・戻す文が`no such table`で失敗する）、その他PRAGMA、ANALYZE / REINDEX / VACUUM / EXPLAIN、実際に検査するintegrity_check。sqlite_schemaの物理rootpage / rowidは追跡しておらず明示拒否。旧形式から復元できない索引宣言順・方向は移行契約を先に決める。
- [ ] **S10 — 仮想table**: FTS5 SQL / 保存互換、RTree、汎用virtual table API。既存の独立したFTS APIとは別の実装として扱う。
- [ ] **S11 — SQLite VFS・復旧**: WAL / hot journal recovery、VFS lock、online backup。増分ページ出力とは別の契約で、SQL行の遅延読込と総メモリ上限もここで設計する。

## 性能・メモリ・永続化の残り

- [ ] **P03 / P2 — planner拡張**: 式indexの検索利用、複雑なOR / JOINの候補限定、範囲索引・sort / LIMITのprepared plan。二次索引と複合キー探索自体は実装済み。[実行IR](docs/internal/prepared-execution-plan.md)
- [ ] **B03 / P2 — evaluatorの細分化**: schema制約の有無の分類、binary / 値生成による初期化とtyped ABI、queryの形によるoptimizer選択を測る。GROUP BY・関数判定・enum decoderはB03d、式の5分類はB03e、FK / trigger readerとSELECT構造の4分類はB03f、struct readerの共通化とFROMなしoptimizer除去はB03gで実施済み。[根拠と優先順](docs/internal/aot-compact-size.md)。SQL / defined / JS nativeのAPI選択も後続候補。追跡: [schema #7](https://github.com/mizchi/sqlike/issues/7) / [初期化・ABI #8](https://github.com/mizchi/sqlike/issues/8) / [optimizer #9](https://github.com/mizchi/sqlike/issues/9)。
- [ ] **B05 / P2 — typed ABIの残り**: binary defined、streaming / chunk。JS AOTのtyped bind・named execute・SELECT handle・独立npm entryは実装済み。Wasmの標準AOTはCell JSONを維持する。[ABI](docs/native-aot.md)
- [ ] **JSON table / P2 — 一般のWHERE / JOIN展開を軽くする**: 必要列だけの生成、DOMを作らない解析、pushdownの評価、peak / allocation計測。単純集約のvisitorは実装済み。
- [ ] **生成列 / P2 — 派生cacheの保持量を減らす**: 遅延評価・依存列だけの再計算・不要値の破棄。現在は行数×生成列数に応じて保持する。
- [ ] **B02b / P2 — 旧形式import・schema migration・exporter共通化**: 固定DDL / binary queryと行データの分離は実装済み。移行は別entryとし、旧reader・拒否後状態・総配信量を検査する。
- [ ] **S02後続（永続化）/ P2 — 増分SQLite pager / writer**: 初期のUPDATE増分化・page provider・LTX原子保存は完了。insert / delete / split / merge / freelist、cold reopenの全量生成回避を続ける。logical stateとの原子保存・既存upload / receiptによるoutbox回収は接続済み。実IndexedDBの時間・提出record推定量・CDP観測peakは計測済み。物理I/O・厳密なpeak上限は未計測。全論理行のメモリ保持とO(行ブロック数)の変更検出、logical snapshotの初回 / cold再開後の全chunk byte保持と、差分時の全manifest処理を残す。永続AOTの全量JSON化はbinary行chunkへ分離済み。CRCは変更ページ分のbinary保存へ分離済み。[初期範囲と計測](docs/internal/incremental-pager.md)。WAL recovery / VFS lock / backupはS11として分ける。
- [ ] **R02後続 / P2 — LTX gatewayの長期運用**: 履歴GC・所有権移譲・live replica・背景同期・LTX集約。pending file上限128件でのcheckpoint保留とSQL保存継続、ACK回収後のcatch-upは実装済み。単一publisherのdurable uploadと再送を維持する。複数writerの物理ページmergeとして扱わない。[gateway](docs/internal/aot-ltx-upload.md)
- [ ] **X01 / 実験 — LSMのGCとI/O**: reader保護付き物理GC、orphan、transaction集約、compactionのpayload再転送を検証。SQL接続や既定化は別判断。通常・npm bundleから引き続き除外。[LSM](docs/internal/lsm-experiment.md)

## 検証対象を広げる

- [ ] **V02 / P2 — Firefox / WebKit・モバイル**: JS / Wasm GC・Worker・IDB / OPFSの能力差、オフライン再開、保存中断、ACK消失をPlaywright等で検証。Chromiumの結果を流用しない。
- [ ] **V02 / P2 — 追加consumer**: Turso async SDK、他のORMを固定版・固定SQLで検証。Drizzleの1段のrelational query（Node 4経路）、既存のDrizzle migrationと独立npm / MoonBit consumerは確認済み。relationの中のrelation（参照SQLiteの版を揃えるか版を選ぶ契約が先）、relational queryのブラウザIDB・実DO e2e、事前コンパイルentryでの結果変換は未対応。
- [ ] **ビルドグラフの追加検査**: 公開APIや他の出力能力を追加したら宣言・定数・実装依存の漏れを検査する。Z3は宣言したDAGの性質を保証し、全call graph・SQL意味論・全コンパイラの正しさを証明したものとはしない。

## 作業の進め方

1. 対象IDと受入SQL / 入力 / 失敗後状態を決め、現行ソースの基準を採る。速度は5,000 / 100,000行の短いサンプル、配信量はJS minified・Brotli・Wasm、必要に応じて保持 / peakを分ける。
2. 探索 → Red → Green → Refactoring。未知機能を黙って別の意味へ読み替えない。無効ビルドの拒否と未使用コード除去も確認する。
3. 局所検証後、変更に応じて以下のゲートを使う。共通のビルド先を書き換えるタスクは同時実行しない。
4. TODOと詳細仕様・計測を更新する。容量・速度の異なる測定条件を混ぜず、完了した部分と未公開の状態を分ける。

```sh
just build-graph-check
just size-check
LITESTREAM_BIN=/path/to/litestream just check
just differential-audit
just measure-crud-size
just measure-entrypoints
LITESTREAM_BIN=/path/to/litestream just pager-check
just bench-sqlite-pager
just idb-pager-check
just bench-idb-pager
# 現行ソースの性能・配信・メモリをまとめて再採取する場合
just p0-measure
```
