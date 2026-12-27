# JS / Wasmのサイズ予算

PRごとに代表的なエンジンをソースからビルドし、JS（minified）とWasm GCの未圧縮・Brotliのサイズを[`size-budget.json`](../../size-budget.json)の記録と比べる。許容幅を超えて大きく、または小さくなればCIの`size` jobが失敗する。サイズを変える変更は、同じPRで記録を更新して差分として示す。

```sh
just size-check    # 記録と比べる。許容幅を超えた増加・減少、未記録・消えた成果物で失敗
just size-update   # 現在のサイズを記録する（増加を受け入れる・減少を記録する）
```

## 計測する成果物

`scripts/check-size-budget.ts`が、アプリのビルドと同じ`buildSqlikeRuntime`で次のprofileをビルドする。各profileの`runtime.js`（OXCでminify）と`runtime.wasm`（release、追加のwasm-optなし）が対象。typed ABIはJSにだけlinkするので、`defined-crud-typed`はJSだけを測る。hostのadapter・catalog・HTMLは含まない。

| 成果物 | 内容 |
| --- | --- |
| `full` | 動的SQL、実装済みの全機能 |
| `baseline` | 動的SQL、既定entryの機能 |
| `defined` | binary catalog、全実行機能（`@mizchi/sqlike/defined`） |
| `aot` | portable AOT、SQLite pages以外の全機能 |
| `aot-crud` | portable AOT、4文のCRUD catalogに合わせて除去 |
| `defined-crud-typed` | 同じCRUD catalogのbinary定義を実行するだけのtyped JS entry（Viteの`catalogFormat: "binary"`）。JSのみ |
| `defined-crud` | 同じ実行専用のdefinedのCell JSONの5 export（JS / Wasm GC） |

`aot-crud`は、catalogが使わない機能を定数で除去した最小に近い構成で、全構成が共有する処理の増加が最も大きな割合で見える。新しいSQL機能を追加しても、`aot-crud`は原則として変わらないはずである。

## 判定

- 未圧縮とBrotliのそれぞれについて、記録からの増加が許容幅（記録の0.5%と512 Bの大きい方）を超えれば失敗する。
- 記録にない成果物、記録にあってビルドされない成果物も失敗する。
- 許容幅を超えて小さくなった場合も失敗し、`just size-update`で記録させる。記録が常にmainのサイズを指すので、一度減った分を後の増加が気づかれずに使い切ることはない。
- ビルドは決定的で、同じtoolchainなら同じソースから同じbyteになる。記録にはNodeとmoonc版を残し、異なるtoolchainでの比較では警告を出す。

結果の表は端末とGitHub Actionsのjob summaryに出し、`generated/size-budget/report.json`をartifactとして30日保存する。mainへのpushでも同じjobが走るため、各commitのサイズはActionsの実行記録で追える。記録の変遷は`git log -p size-budget.json`で見る。

## 更新の手順

1. 増加が意図したものか、表の差分で確かめる。`aot-crud`や機能を使わないprofileが増えた場合は、新しい処理が`CAP_*` / `FEATURE_*`の定数で除去されているかを先に確かめる。
2. `just size-update`を実行し、`size-budget.json`を同じPRでcommitする。
3. PRの説明に増加量と理由を書く。

例えば、subqueryの外側の集約（C02後続）を最初に実装したときは、subqueryを使わない`aot-crud`もWasmで4.3%増えていた。新しい名前解決の処理を`CAP_EXPRESSION_SUBQUERY`で除去すると、mainからの増加はWasmで0.55%（+2.3 KB）、JSで0.65%（+3.0 KB）に下がった。残りは`Evaluation`の新しいfieldである。

詳しい内訳の調査には、既存の[サイズ計測](runtime-size.md)と`just build-size`・`just bundle-size`・`just explore-aot-size`を使う。
