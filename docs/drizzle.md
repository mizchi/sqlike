# Drizzleを使う

[SQLikeを導入](../README.md#インストール)した後、動的SQLの接続をDrizzleの同期SQLite driverとして使えます。対応するバージョンは`drizzle-orm@0.45.4`です。

```sh
pnpm add drizzle-orm@0.45.4
```

```ts
import { openDatabase } from '@mizchi/sqlike';
import { drizzle } from '@mizchi/sqlike/drizzle';
import { integer, text, sqliteTable } from 'drizzle-orm/sqlite-core';

const task = sqliteTable('task', {
  id: integer().primaryKey({ autoIncrement: true }),
  title: text().notNull(),
});
const client = openDatabase();
client.run('CREATE TABLE task(id INTEGER PRIMARY KEY AUTOINCREMENT,title TEXT NOT NULL)');
const db = drizzle(client);

const row = db.insert(task).values({ title: 'hello' }).returning().get();
const rows = db.select().from(task).all();
```

接続はインメモリです。保存・再開には接続の`dump()`と`openDatabase(image)`を使います。IndexedDBを使う固定schema APIは[別の実行方法](prepared.md)です。

## Migration

Node.jsではDrizzle Kitで生成したディレクトリを読み込めます。

```ts
import { migrate } from '@mizchi/sqlike/drizzle/node';
await migrate(db, { migrationsFolder: './drizzle' });
```

ブラウザ等では、ビルド時に読んだ`MigrationMeta[]`を渡します。

```ts
import { migrate } from '@mizchi/sqlike/drizzle';
import { migrations } from './migrations.generated.js';
await migrate(db, migrations);
```

migrationのhashと既存履歴を検査し、履歴の不一致を拒否します。SQLikeが対応しないSQLを含むmigrationもエラーになります。

## 型とtransaction

標準のinteger / boolean / Date列、JSON text、REAL、TEXTを扱えます。安全な`number`へ変換できない整数は拒否します。大きなINTEGERには`sqliteInt64()`、BLOBには`sqliteBytes()`を使います。

```ts
import { sqliteInt64, sqliteBytes } from '@mizchi/sqlike/drizzle';
```

transactionのcallbackは同期関数です。入れ子transactionはsavepointとして扱い、例外やRETURNINGのdecode失敗はその範囲をrollbackします。

## DDLとの差の検査

`compareDrizzleSchema(ddl, schema, options)`（Node専用entryの`@mizchi/sqlike/drizzle/compiler`）は、Drizzleのtable定義がDDLの許す値を表しているかを調べます。各tableを`SELECT *`で、各列を1列のINSERTで[`describeCatalog`](describe-types.md)に型付けさせるので、名前はSQLikeと同じ規則（ASCIIの大文字小文字を区別しない）で解決されます。差がなければ配列は空です。

```ts
import { compareDrizzleSchema } from '@mizchi/sqlike/drizzle/compiler';
import * as schema from './schema.js';

// ddlStatements: the CREATE statements of the database, as strings
const differences = compareDrizzleSchema(ddlStatements, schema, { casing: 'snake_case' });
for (const d of differences) console.error(d.message);
```

| `kind` | 意味 |
| --- | --- |
| `missingTable` | DDLにその名前のtable / viewがない |
| `missingColumn` | Drizzleの列がDDLのtableにない |
| `extraColumn` | DDLの列をDrizzleが定義していない |
| `type` | DDLの列が、Drizzleの列が読まない記憶クラスの値を持ちうる |
| `nullable` | DDLの列はNULLを持ちうるが、Drizzleでは`notNull()` |
| `notNull` | DDLの列はNOT NULLだが、DrizzleはNULLを書きうる |

各差には`table`、`column`、DDL側の`ddl`（`types` / `nullable` / `declared`）、Drizzle側の`drizzle`（`columnType` / `types` / `notNull`）と`message`が入ります。Drizzleの列が読む記憶クラスは、その列が書き、その列の型へ戻せるものです。

| Drizzleの列 | 読む記憶クラス |
| --- | --- |
| `integer()`、`integer({ mode: 'timestamp' \| 'timestamp_ms' })`、`real()`、`numeric({ mode: 'number' })` | INTEGER、REAL |
| `integer({ mode: 'boolean' })`、`numeric({ mode: 'bigint' })`、`sqliteInt64()` | INTEGER |
| `text()`、`text({ mode: 'json' })` | TEXT |
| `numeric()` | INTEGER、REAL、TEXT |
| `blob()`の各mode、`sqliteBytes()` | BLOB |

`schema`はtableを含むobjectか配列で、relationsなどtable以外の値は無視します。`drizzle(client, { casing })`を使う場合は同じ`casing`を渡してください。

- `types: 'declared'`（既定）は宣言された型を信じます。`'sound'`はSQLiteが強制すること（STRICT、NOT NULL、INTEGER PRIMARY KEY、affinityの変換、`typeof()`を調べるCHECK制約）だけを仮定するため、STRICTでないtableでCHECKが型を固定していないTEXT列はBLOBを、INTEGER列はTEXTを持ちうるとして差になります。
- 独自の`customType`の列は、型の差を検査しません（`drizzle.types`は`null`）。
- `text({ enum })`や`$type<T>()`で狭めた型はDrizzleの宣言として信じ、検査しません。
- 安全な`number`にならない整数、JSONとして読めない文字列の読み込みは、型の差がなくてもエラーになります。
- Drizzleの`sqliteView`は検査しません。viewを`sqliteTable`で定義した場合は、viewを読んで比べます。
- SQLikeが読めないDDLは`SQL describe: …`のエラーになります。

## Relational query

`drizzle(client, { schema })`にtableとrelationsを渡すと、`db.query.*`の`findMany` / `findFirst`を使えます。Drizzleは関連行をSQLのJSON関数で組み立てるため、接続には全機能版の`@mizchi/sqlike/full`を使います。既定の`@mizchi/sqlike`では`catalog capability disabled: function json_group_array`で拒否されます。

```ts
import { relations } from 'drizzle-orm';
import { openDatabase } from '@mizchi/sqlike/full';

const note = sqliteTable('note', {
  id: integer().primaryKey(),
  task: integer().notNull(),
  body: text(),
});
const schema = {
  task,
  note,
  taskRelations: relations(task, ({ many }) => ({ notes: many(note) })),
  noteRelations: relations(note, ({ one }) => ({
    task: one(task, { fields: [note.task], references: [task.id] }),
  })),
};
const client = openDatabase();
// CREATE TABLE task / note ...
const db = drizzle(client, { schema });
const tasks = db.query.task.findMany({ with: { notes: true } }).sync();
const notes = db.query.note.findMany({ with: { task: { columns: { title: true } } } }).sync();
```

関連行も、トップレベルと同じ列の型で変換します。`sqliteInt64()`は入れ子でも全桁を保持し、安全な`number`へ変換できない整数は拒否します。関連行にBLOBを含めると、本家SQLiteと同じくエラーになります。BLOB列は`columns`で除外してください。

`with`の中にさらに`with`を書く形（関連の関連）は、SQLiteの版によって生成SQLの結果が変わるため、SQLikeでは`unsupported JSON subtype propagation`で拒否されます。必要な場合は、関連ごとにクエリを分けてください。

CRUD、RETURNING、JOIN、relational query、prepared placeholder、migrationに対応します。Drizzleの全機能・全生成SQLへの対応ではありません。
