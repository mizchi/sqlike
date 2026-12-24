# 索引で読む1つの表の行の順

2026-12-23、未リリース。本家は1つの表を読むSELECTで、WHERE・ORDER BY・GROUP BY・DISTINCTを満たす索引を選び、行をその索引の順に読む。ORDER BYを索引で満たせば並べ替えを省き、同点は索引の順（逆に読めば逆順）に、GROUP BYのgroupとDISTINCTの行も索引の順に出る。SQLikeはrowid（WITHOUT ROWIDは主キーの索引）の順に読んでから並べていたので、同点の並び・groupの順・LIMITが残す行・`group_concat()`の連結の順・INSERT SELECTのrowidが本家と違った（[#23](https://github.com/mizchi/sqlike/issues/23)の3）。SQLikeは本家の`where.c`の索引の選択を1つの表について移植し、同じ索引を同じ向きに読む。実装は[scan_plan.mbt](../../packages/sqlike/src/full/scan_plan.mbt)と`scan_plan_*.mbt`、適用は[query.mbt](../../packages/sqlike/src/full/query.mbt)の`select_relation_in`。

```sql
CREATE TABLE w(a, b, PRIMARY KEY(a DESC, b)) WITHOUT ROWID;
INSERT INTO w VALUES(1,'x'),(1,'y'),(2,'z');
SELECT * FROM w ORDER BY a;
-- 本家・現在: (1,'y') (1,'x') (2,'z')（主キーの索引を逆に読む）
-- 以前:       (1,'x') (1,'y') (2,'z')
SELECT a, count(*) FROM w GROUP BY a;
-- 本家・現在: (2,1) (1,2)（groupは索引の順）
-- 以前:       (1,2) (2,1)
DELETE FROM w WHERE b IN (SELECT b FROM w ORDER BY a LIMIT 1);
-- 本家・現在: 'y'を消す

CREATE TABLE t(id INTEGER PRIMARY KEY, a, b);
CREATE INDEX t_a ON t(a);
INSERT INTO t VALUES(1,2,'p'),(2,1,'q'),(3,2,'r');
SELECT id FROM t WHERE a > 0;
-- 本家・現在: 2 / 1 / 3（t_aの範囲をaの順に読む）
-- 以前:       1 / 2 / 3
SELECT a FROM t;
-- 本家・現在: 1 / 2 / 2（t_aだけで答えられ、表より小さいt_aを読む）
```

## SQLiteの規則

本家Node（3.53.4）と公式SQLite WASM（3.54.1）で計画と行の順が同じになることを、下の全ての例で確かめた。どちらも`sqlite_stat1`のない既定の見積もりを使う。

- **WHEREの項**（`whereexpr.c`）: WHEREをANDで項に分け、列と定数・外側の列の比較、IN（値の並びとsubquery）、IS / IS NULL、BETWEENを2つの比較に、`x = y`を両方の列の同値類にする。HAVINGからWHEREへ移る項（`havingToWhere`）、定数の伝播（`propagateConstants`）、`NOT NULL`の列のIS NULLの畳み込みも先に行う。
- **loopの候補**（`whereLoopAddBtree` / `whereLoopAddBtreeIndex`）: rowid（または主キーの索引）、各索引、covering indexの全体の走査について、先頭から等号・IN・範囲で使える項を伸ばし、見積もりの行数（`LogEst`）と費用を付ける。項がその索引の列に使えるかは、比較のaffinity（`sqlite3IndexAffinityOk`）とcollationで決まる。同値類の別の列の項も使える（`whereScanNext`、11列まで）。
- **経路の選択**（`wherePathSolver`）: 候補のうち、ORDER BY・GROUP BY・DISTINCTを満たす分（`wherePathSatisfiesOrderBy`）の並べ替えの費用を加えて最も安いものを選ぶ。満たした項の数だけ並べ替えを省き、逆に読む方が満たすなら索引を逆に読む。LIMITがあれば並べ替えを省く経路を優遇し（`WHERE_USE_LIMIT`）、min() / max()だけの集約は索引の最初の行を読む（`minMaxQuery`、INがあれば値ごとに最初の行）。結果が1行に決まる等号は全て省く（`whereShortCut`）。
- **DISTINCTとGROUP BY**: 索引が一意に決めるDISTINCTは省き（`isDistinctRedundant`）、残るDISTINCTは結果列の順を求めて索引で満たせば一時表を使わない。ORDER BYが結果列と全く同じDISTINCTはGROUP BYに変わる。GROUP BYを索引で満たせばgroupが索引の順に出る（`SORTBYGROUP`）。
- **window**: 最も内側の段のPARTITION BYとORDER BYを求める順として表を読む（`sqlite3WindowRewrite`のsubquery）。

## SQLikeの対応

- **計画**: `plan_select_scan`が上の規則を1つの表について移植した計画を作り、選んだ索引・向き・満たした項の数・GROUP BYを満たすか・min() / max()の最初の行だけを読むかを返す。項の分析は`scan_plan_terms.mbt`、索引の定義は`scan_plan_index.mbt`、候補は`scan_plan_loops.mbt`、選択は`scan_plan_solver.mbt`、見積もりの計算は`scan_plan_cost.mbt`。本家と同じ`LogEst`の整数で計算し、同じ費用の候補は本家と同じ順に比べる。
- **行の順**: 計画があれば、表の行を選んだ索引の順（`IndexRows`のblockを逆にも読む）に読み、WHEREで絞ってから以前と同じ安定な並べ替えをする。索引が満たしたORDER BYの項は同じ順なので、並べ替えは残りの項の同点を本家と同じ順に保つ。GROUP BYを満たす計画ではgroupを並べない。min() / max()の最初の行だけを読む計画では、IN の値ごとの最初の行だけを残す。rowidのINは値ごとに1行なので、seekがrowidに届く計画は全ての行を読む。bare columnはその残した行から取るので、極値の同点も本家と同じ行の値になる。
- **速い経路との関係**: 1つの表の単純な走査（`simple_relation`）と索引の範囲（`secondary_range`）は、計画と同じ索引・向きを読むときだけ使う。rowidの順に読む計画と、索引の全ての列を等号で決める計画（その行はrowidの順に並ぶ）ではrowidの順の経路を使う。
- **再利用**: 相関するsubqueryは外側の行ごとに実行されるので、同じ文の同じSELECTの計画を`Store.scan_plans`に64件まで保持する。schemaの変更とtransactionの取消で捨てる。
- **計画しないSELECT**: 結合、compoundのarm、EXISTS、FROMのsubquery・view・CTEの本体（本家が平坦化しうる）、rowid以外の索引を持たないrowid表は以前と同じrowidの順に読む。移植していない形（下の残る差）では計画をやめ、以前と同じ順に読む。計画は失敗せず、成功した値・型・列名とエラーは変えない。
- **能力**（`indexOrder`）: rowid以外の索引（`CREATE INDEX`、UNIQUE制約、INTEGER PRIMARY KEY以外の主キー、WITHOUT ROWIDの表）を持つcatalogだけが計画を使う。それ以外のcatalogからbuildしたruntimeは`CAP_QUERY_INDEX_ORDER`で計画を除去し、索引を持つcatalogを`catalog capability disabled: query indexOrder`で拒否する。動的SQLのruntimeは常に含む。

## 測定

**サイズ**（[記録](size-budget.md)）: 計画は約2,900行のMoonBitで、mainからfull JS +71.7 KB（6.48%）・Brotli +13.9 KB（6.91%）、Wasm +61.7 KB（6.29%）・Brotli +19.1 KB（6.41%）。baseline・defined・aotも同じくJS約71 KB（7.4〜8.8%）、Wasm 62〜71 KB（7.4〜9.8%）増える。索引を持たない`aot-crud`は計画を除去してJS +0.7 KB（0.15%）、Wasm +0.4 KB（0.08%、Brotli +0.5 KB）。行あたりの大きさはengineの他の部分と同じ（約24 B / 行）で、特に大きく展開される関数はなかった。計画を除去しない形では`aot-crud`もJS +71.6 KB（14.7%）だった。

**速さ**: 300行・2つの索引を持つ表で、JSの1文あたりの時間（ms）。

| 文 | main | 現在 |
| --- | ---: | ---: |
| `SELECT x, (SELECT group_concat(id) FROM t WHERE a = x) FROM o`（300行） | 234 | 232 |
| `SELECT x, (SELECT id FROM t WHERE b = x ORDER BY c LIMIT 1) FROM o`（300行） | 231 | 195 |
| `SELECT * FROM t WHERE b > 2 ORDER BY c` | 1.72 | 1.65 |
| `SELECT a, count(*) FROM t GROUP BY a` | 1.29 | 1.25 |
| `SELECT * FROM t WHERE a = 3` | 0.59 | 0.69 |
| `SELECT * FROM t ORDER BY a LIMIT 10` | 0.17 | 0.21 |

索引を持つ表を読むSELECTは、文ごとに計画を作る約0.04 msが加わる。相関するsubqueryは計画を再利用し、索引の順に読んで並べ替えが減る分だけ速くなることがある。rowid以外の索引を持たない表は計画しないので変わらない。

## 検証

[テスト](../../tests/sqlike-index-order.test.ts)で本家と比べる。

- 6経路（SQLike JS / Wasm、AOT JS / Wasm、defined JS / Wasm）の66文: 逆に読む走査の同点、DESCの列を持つ索引の範囲・等号、NOCASEの索引、UNIQUE制約の索引、INの値の順、covering index、索引で満たすDISTINCT・GROUP BY（DESCの主キーを含む）とgroupの行の連結の順、`count(DISTINCT …)`・`group_concat(DISTINCT …)`、min() / max()（rowidのIN、極値の同点のbare column）、window、同値類、相関するsubquery、IN subqueryのLIMIT、INSERT SELECTのrowid、#23の例のDELETE。この変更の前のmainでは33文が違う。
- 両版の一致: 上の全ての文で本家Node（3.53.4）と公式SQLite WASM（3.54.1）が同じ結果になること。
- 能力: 索引の種類ごとの`indexOrder`の推論、索引のないcatalogのruntimeに計画がないことと索引を持つcatalogの拒否、索引を持つcatalogのruntimeの結果（AOT / defined、JS / Wasm）。
- 乱択の比較: 4列の表（rowid、INTEGER PRIMARY KEY、DESCを含むWITHOUT ROWIDの主キー、UNIQUE・NOCASE・DESCの索引）と、比較・IN・BETWEEN・IS NULL・LIKE・列どうしの比較・IN subquery・OR・集約・GROUP BY・DISTINCT・window・相関するsubquery・LIMIT / OFFSETを組み合わせた文を、4つの種で計約14,000文、本家と比べた。mainで一致した文が違った例は0、mainで違って一致するようになった文は種ごとに約180〜290だった。残る違い（種ごとに約10文）は全てORの項。INSERT SELECT・IN subqueryのLIMITを持つDELETE・相関するsubqueryのUPDATEの約3,000文でも、mainで一致した文が違った例は0だった。

## 残る差

本家が以下の形で索引を使うと、SQLikeは以前と同じrowidの順に読む。

- **結合**: 2つ以上の表を読むSELECTの結合の順と各表の索引。
- **ORの項**: 複数の索引を合わせる`MULTI-INDEX OR`、ORを1つの列のINにする変換（`exprAnalyzeOrTerm`）。同値類とORを両方持つWHEREも計画しない。

  ```sql
  CREATE TABLE t(a, b);
  CREATE INDEX ta ON t(a);
  CREATE INDEX tb ON t(b);
  INSERT INTO t VALUES(2, 1), (1, 2);
  SELECT group_concat(a) FROM t WHERE a = 1 OR b = 1;
  -- 本家: 1,2（taの範囲の後にtbの範囲）
  -- SQLike: 2,1
  ```

- **LIKE / GLOBの範囲**: TEXTの列の索引でLIKEの先頭の文字列を範囲にする`LIKE`の最適化。
- **部分索引・式の索引・生成列を持つ表・同じ列を2回持つ索引・63列以上の表**。
- **FROMのsubquery・view・CTE**: 本家が平坦化して外側と一緒に計画する形。compoundのarm（INSERT SELECTのarmを含む）と再帰CTEも。
- **EXISTS**: WHEREのEXISTSを結合に変える形（`existsToJoin`）とEXISTSのsubquery自体。
- **window**: 集約の結果のwindow、subqueryを持つwindow。
- **subqueryの外側の集約**: subqueryの中から外側の集約を読むSELECT。
- **min() / max()の同点**: 最初の行だけを読む計画のない同点は、以前と同じく拒否する（`unsupported ambiguous aggregate representative`）。NULLを持ちうる列のmin()（`BIGNULL`）、NULLS FIRST / LASTを索引で満たす走査、自動索引も計画しない。
- **UPDATE / DELETEの対象の順**: 書く順は以前と同じ走査の順（[残る差](write-order.md#残る差)）。SETの相関するsubqueryが前の行の書いた値を読むとき、本家の索引の順と違う値になる。
- **集約の順**: 索引を持つ表の単純な集約（`simple_aggregate`）は以前と同じくrowidの順に読むので、浮動小数点の和の丸めと`integer overflow`になる行が違いうる。
- **本家の版**: 見積もりと費用は3.53.4 / 3.54.1のもの。本家が費用を変えれば計画が変わりうる。
