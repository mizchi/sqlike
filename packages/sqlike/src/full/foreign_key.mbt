///|
priv struct ForeignReference {
  parent : String
  targets : Array[String]
  delete_action : String
  update_action : String
  initially_deferred : Bool
}

///|
fn Parser::foreign_reference(p : Parser) -> ForeignReference raise SqlError {
  let parent = p.name()
  let targets = if p.peek() == "(" { p.names() } else { [] }
  let mut delete_action = "no action"
  let mut update_action = "no action"
  let mut initially_deferred = false
  while true {
    if p.take("on") {
      let update = p.take("update")
      if !update {
        p.expect("delete")
      }
      let action = if p.take("no") {
        p.expect("action")
        "no action"
      } else if p.take("set") {
        if p.take("null") {
          "set null"
        } else {
          p.expect("default")
          "set default"
        }
      } else if p.take("cascade") {
        "cascade"
      } else {
        p.expect("restrict")
        "restrict"
      }
      if update {
        update_action = action
      } else {
        delete_action = action
      }
    } else if p.take("deferrable") {
      if p.take("initially") {
        initially_deferred = p.take("deferred")
        if !initially_deferred {
          p.expect("immediate")
        }
      }
    } else if p.peek() == "not" &&
      p.position + 1 < p.tokens.length() &&
      p.tokens[p.position + 1].kind == 0 &&
      identifier(p.tokens[p.position + 1].word) == "deferrable" {
      p.position += 2
      if p.take("initially") {
        if !p.take("immediate") {
          p.expect("deferred")
        }
      }
    } else {
      break
    }
  }
  { parent, targets, delete_action, update_action, initially_deferred, }
}

///|
fn make_foreign_key(
  columns : Array[Int32],
  reference : ForeignReference,
) -> ForeignKey raise SqlError {
  guard !columns.is_empty() &&
    (
      reference.targets.is_empty() ||
      columns.length() == reference.targets.length()
    ) else {
    fail("foreign key column count mismatch")
  }
  {
    column: columns[0],
    parent: reference.parent,
    target: if reference.targets.is_empty() {
      ""
    } else {
      reference.targets[0]
    },
    cascade: reference.delete_action == "cascade",
    columns: if columns.length() > 1 {
      Some(columns)
    } else {
      None
    },
    targets: if reference.targets.length() > 1 {
      Some(reference.targets)
    } else {
      None
    },
    delete_action: if reference.delete_action == "no action" ||
      reference.delete_action == "cascade" {
      None
    } else {
      Some(reference.delete_action)
    },
    update_action: if reference.update_action == "no action" {
      None
    } else {
      Some(reference.update_action)
    },
    initially_deferred: if reference.initially_deferred {
      Some(true)
    } else {
      None
    },
  }
}

///|
#derive(ToJson)
priv struct LegacyForeignKey {
  column : Int32
  parent : String
  target : String
  cascade : Bool
}

///|
impl @json.ToJson for ForeignKey with fn to_json(self) {
  let old : LegacyForeignKey = {
    column: self.column,
    parent: self.parent,
    target: self.target,
    cascade: self.cascade,
  }
  let json = @json.to_json(old)
  if json is Object(fields) {
    if self.columns is Some(v) {
      fields["columns"] = @json.to_json(v)
    }
    if self.targets is Some(v) {
      fields["targets"] = @json.to_json(v)
    }
    if self.delete_action is Some(v) {
      fields["delete_action"] = @json.to_json(v)
    }
    if self.update_action is Some(v) {
      fields["update_action"] = @json.to_json(v)
    }
    if self.initially_deferred is Some(v) {
      fields["initially_deferred"] = @json.to_json(v)
    }
  }
  json
}

///|
fn foreign_columns(fk : ForeignKey) -> Array[Int32] {
  fk.columns.unwrap_or([fk.column])
}

///|
fn foreign_targets(
  parent : Table,
  fk : ForeignKey,
) -> Array[Int32] raise SqlError {
  let names = fk.targets.unwrap_or(
    if fk.target == "" {
      []
    } else {
      [fk.target]
    },
  )
  let targets = if names.is_empty() {
    primary_key(parent)
  } else {
    names.map(n => column_index(parent, n))
  }
  guard targets.length() == foreign_columns(fk).length() else {
    fail("foreign key mismatch")
  }
  targets
}

///|
fn foreign_action(fk : ForeignKey, update : Bool) -> String {
  if update {
    fk.update_action.unwrap_or("no action")
  } else {
    fk.delete_action.unwrap_or(if fk.cascade { "cascade" } else { "no action" })
  }
}

///|
/// Whether `child_row` of `child` matches `row` of `parent` in the WHERE of
/// the statement a foreign key action runs (`fkActionTrigger`): `old.key =
/// child`, where the old value takes the child column's affinity and the
/// parent column's collation compares them.
fn foreign_action_matches(
  store : Store,
  parent : Table,
  row : StoredRow,
  child : Table,
  child_row : StoredRow,
  fk : ForeignKey,
) -> Bool raise SqlError {
  let targets = foreign_targets(parent, fk)
  foreign_columns(fk)
  .mapi((i, c) => {
    !(child_row.values[c] is Null) &&
    compare_stored(
      store,
      apply_affinity(
        row.values[targets[i]],
        comparison_affinity(column_affinity(child, child.columns[c])),
      ),
      child_row.values[c],
      parent.columns[targets[i]].collation,
    ) ==
    0
  })
  .all(v => v)
}

///|
/// The affinity a comparison with one column operand applies to both: REAL and
/// INTEGER compare as NUMERIC, and BLOB converts nothing.
fn comparison_affinity(affinity : String) -> String {
  if ["integer", "numeric", "real"].contains(affinity) {
    "numeric"
  } else if affinity == "text" {
    "text"
  } else {
    ""
  }
}

///|
fn foreign_unchanged(
  store : Store,
  parent : Table,
  old : StoredRow,
  next : StoredRow?,
  fk : ForeignKey,
) -> Bool {
  if next is Some(next) {
    // An UPDATE cannot change a key the parent lacks: SQLite checks it only
    // when the UPDATE writes a column it names (`foreign_parent_changed`), and
    // the write then fails before any row with `foreign key mismatch`.
    let targets = try foreign_targets(parent, fk) catch {
      _ => return true
    }
    return targets.all(i => {
      compare_stored(
        store,
        old.values[i],
        next.values[i],
        parent.columns[i].collation,
      ) ==
      0
    })
  }
  false
}

///|
fn foreign_restrict(
  store : Store,
  table : Table,
  old : StoredRow,
  next : StoredRow?,
  drop~ : Bool = false,
) -> Unit raise SqlError {
  if !FEATURE_FOREIGN_KEYS {
    return
  }
  // `defer_foreign_keys` leaves RESTRICT to the counters (`fkActionTrigger`).
  if !store.foreign_keys || store.deferred {
    return
  }
  for child in store.tables {
    for fk in child.foreign_keys {
      if identifier(fk.parent) == identifier(table.name) &&
        foreign_action(fk, next is Some(_)) == "restrict" &&
        !foreign_unchanged(store, table, old, next, fk) &&
        (!drop || foreign_key_located(store, table, fk)) &&
        child.rows.any(r => {
          foreign_action_matches(store, table, old, child, r, fk)
        }) {
        fail("FOREIGN KEY constraint failed")
      }
    }
  }
}

///|
/// Whether a write to `table` can run a foreign key action. Its cascades and
/// the triggers they fire can change rows that the statement already matched.
fn foreign_actions_possible(
  store : Store,
  table : Table,
  update : Bool,
) -> Bool {
  FEATURE_FOREIGN_KEYS &&
  store.foreign_keys &&
  store.tables.any(child => {
    child.foreign_keys.any(fk => {
      identifier(fk.parent) == identifier(table.name) &&
      !["no action", "restrict"].contains(foreign_action(fk, update))
    })
  })
}

///|
/// The tables with a foreign key to `parent`, in the order SQLite runs their
/// actions: `sqlite3FkReferences` lists the keys with the last one parsed
/// first, so tables in reverse schema record order, and a table's keys in
/// `fkid` order (the caller reverses `foreign_keys`).
fn foreign_children(store : Store, parent : Table) -> Array[Table] {
  let tables = store.tables.filter(t => {
    t.foreign_keys.any(fk => identifier(fk.parent) == identifier(parent.name))
  })
  if tables.length() > 1 {
    let records = store_schema_hash(store).records
    let position = (table : Table) => {
      records
      .search_by(name => same_name(name, table.name))
      .unwrap_or(records.length())
    }
    tables.sort_by((a, b) => position(b).compare(position(a)))
  }
  tables
}

///|
fn foreign_actions(
  store : Store,
  table : Table,
  old : StoredRow,
  next : StoredRow?,
  depth : Int32,
  drop~ : Bool = false,
) -> Unit raise SqlError {
  if !FEATURE_FOREIGN_KEYS {
    return
  }
  if !store.foreign_keys {
    return
  }
  guard depth <= 32 else { fail("foreign key cascade depth limit") }
  let changes = store.changes
  defer {
    store.changes = changes
  }
  for child in foreign_children(store, table) {
    for fk in child.foreign_keys.rev() {
      if identifier(fk.parent) != identifier(table.name) ||
        foreign_unchanged(store, table, old, next, fk) ||
        (drop && !foreign_key_located(store, table, fk)) {
        continue
      }
      let action = foreign_action(fk, next is Some(_))
      if action == "no action" || action == "restrict" {
        continue
      }
      // The action is a statement on the child, which has a foreign key, so
      // SQLite collects the matching rows in scan order before the first write
      // and reads each again: a row an earlier action deleted is skipped.
      let matched : Array[StoredRow] = []
      for row in child.rows.copy() {
        if foreign_action_matches(store, table, old, child, row, fk) {
          matched.push(row)
        }
      }
      for candidate in scan_order(store, child, matched) {
        guard reread_target_row(store, child, candidate) is Some(row) else {
          continue
        }
        if action == "cascade" && next is None {
          ignore(delete_row(store, child, row, depth + 1, true))
          continue
        }
        let targets = foreign_targets(table, fk)
        let setters = foreign_columns(fk).mapi((i, c) => {
          (
            child.columns[c].name,
            if action == "set null" {
              Literal(Null)
            } else if action == "set default" {
              Literal(column_default(store, child, child.columns[c], []))
            } else {
              Literal(next.unwrap().values[targets[i]])
            },
          )
        })
        let updated = updated_row(store, child, row, setters, [], [])
        let columns = setters.map(s => s.0)
        prepare_trigger_event(store, child, "update", columns)
        if !run_triggers(
            store,
            child,
            "before",
            "update",
            columns,
            Some(row),
            Some(updated),
          ) {
          continue
        }
        ignore(check_updated_row(store, child, row, updated, []))
        foreign_restrict(store, child, row, Some(updated))
        let changed = match changed_columns(child, foreign_columns(fk).copy()) {
          UpdateColumns(changed) => changed
          _ => []
        }
        foreign_count(store, child, row, true, Some(changed), Some(row))
        foreign_count(store, child, updated, false, Some(changed), Some(row))
        replace_table_row(store, child, row, updated)
        foreign_actions(store, child, row, Some(updated), depth + 1)
        ignore(
          run_triggers(
            store,
            child,
            "after",
            "update",
            columns,
            Some(row),
            Some(updated),
          ),
        )
      }
    }
  }
}

///|
/// Checks the parents of every key of `table`, as a catalog that declares it
/// is loaded.
fn prepare_foreign_table(store : Store, table : Table) -> Unit raise SqlError {
  if !FEATURE_FOREIGN_KEYS || !store.foreign_keys {
    return
  }
  check_foreign_parents(store, table, None)
}

///|
/// How a write changes its table, for the foreign key checks SQLite compiles
/// into it.
priv enum ForeignWrite {
  /// INSERT. True when SQLite also looks up the keys that reference the table,
  /// which it skips for one row inserted outside a trigger (`insert_write`).
  InsertRows(Bool)
  /// UPDATE of these columns and the generated columns that read them.
  UpdateColumns(Array[Int32])
  DeleteRows
}

///|
fn update_write(
  store : Store,
  table : Table,
  names : Array[String],
) -> ForeignWrite raise SqlError {
  if !FEATURE_FOREIGN_KEYS || !store.foreign_keys {
    return UpdateColumns([])
  }
  changed_columns(table, names.map(n => writable_column(table, n)))
}

///|
/// An UPDATE of `changed` and, as `sqlite3Update` marks them, the generated
/// columns that read a changed column.
fn changed_columns(
  table : Table,
  changed : Array[Int32],
) -> ForeignWrite raise SqlError {
  let mut added = FEATURE_GENERATED_COLUMNS && has_generated_columns(table)
  while added {
    added = false
    for i, column in table.columns {
      if !changed.contains(i) &&
        column.default_value is Call("$generated-virtual", [expression]) &&
        generated_dependencies(table, expression).any(c => changed.contains(c)) {
        changed.push(i)
        added = true
      }
    }
  }
  UpdateColumns(changed)
}

///|
/// The INSERT of `insertion`. SQLite looks up the keys that reference the
/// table unless it writes one row outside a trigger: VALUES with several rows
/// or SELECT, INSERT triggers, RETURNING, REPLACE on a table with a key, and an
/// upsert whose UPDATE fires triggers or changes a key column make it several
/// writes.
fn insert_write(
  store : Store,
  table : Table,
  insertion : Insertion,
) -> ForeignWrite raise SqlError {
  InsertRows(
    !store.triggers.active.is_empty() ||
    insertion.values.length() > 1 ||
    insertion.selection is Some(_) ||
    !insertion.returning.is_empty() ||
    has_trigger(store, table, "insert", []) ||
    (insertion.conflict == "replace" && replaceable(store, table)) ||
    (
      CAP_QUERY_UPSERT &&
      insertion.conflict == "update" &&
      (
        has_trigger(store, table, "update", insertion.updates.map(p => p.0)) ||
        upsert_changes_keys(store, table, insertion)
      )
    ),
  )
}

///|
/// Whether the UPDATE of an upsert changes a foreign key column. An unknown
/// column fails the statement elsewhere, in SQLite's order.
fn upsert_changes_keys(
  store : Store,
  table : Table,
  insertion : Insertion,
) -> Bool {
  let changed = try {
    changed_columns(
      table,
      insertion.updates.map(p => writable_column(table, p.0)),
    )
  } catch {
    _ => return false
  }
  changed is UpdateColumns(columns) &&
  foreign_update_required(store, table, columns)
}

///|
/// Whether REPLACE can delete a row of `table`: it has an INTEGER PRIMARY KEY
/// or another key.
fn replaceable(store : Store, table : Table) -> Bool raise SqlError {
  integer_primary(table) >= 0 || !unique_keys(store, table).is_empty()
}

///|
/// Whether `parent` has the key `fk` names: its INTEGER PRIMARY KEY, or a
/// primary key or UNIQUE constraint on the same columns with their declared
/// collations, as `sqlite3FkLocateIndex` looks it up.
fn foreign_key_located(
  store : Store,
  parent : Table,
  fk : ForeignKey,
) -> Bool raise SqlError {
  let targets = try foreign_targets(parent, fk) catch { _ => return false }
  unique_keys(store, parent).any(k => {
    k.length() == targets.length() && targets.all(i => k.contains(i))
  })
}

///|
fn foreign_mismatch(child : String, parent : String) -> String {
  let quote = (name : String) => {
    "\"" + name.replace_all(old="\"", new="\"\"") + "\""
  }
  "foreign key mismatch - " + quote(child) + " referencing " + quote(parent)
}

///|
/// Fails when a key of `table` names a missing parent table (`no such table`,
/// as `sqlite3LocateTable` names it) or a parent without that key, the keys in
/// list order (the last one declared first). With `changed`, an UPDATE checks
/// only the keys whose columns it changes, and a key to the table itself.
fn check_foreign_parents(
  store : Store,
  table : Table,
  changed : Array[Int32]?,
) -> Unit raise SqlError {
  for fk in table.foreign_keys.rev() {
    if changed is Some(columns) &&
      !same_name(table.name, fk.parent) &&
      !foreign_columns(fk).any(c => columns.contains(c)) {
      continue
    }
    match store.tables.search_by(t => same_name(t.name, fk.parent)) {
      Some(i) =>
        if !foreign_key_located(store, store.tables[i], fk) {
          fail(foreign_mismatch(table.name, fk.parent))
        }
      // A view or the schema table has no key.
      None if has_name(["sqlite_master", "sqlite_schema"], fk.parent) ||
        store.objects.any(o => o.kind == "view" && same_name(o.name, fk.parent)) =>
        fail(foreign_mismatch(table.name, fk.parent))
      None => fail("no such table: main." + fk.parent)
    }
  }
}

///|
/// Whether an UPDATE of `changed` columns of `parent` changes the key `fk`
/// references (`fkParentIsModified`): a named column, or a primary key column
/// for a key that names none.
fn foreign_parent_changed(
  parent : Table,
  fk : ForeignKey,
  changed : Array[Int32],
) -> Bool {
  let names = fk.targets.unwrap_or([fk.target])
  changed.any(i => {
    let column = parent.columns[i]
    if fk.target == "" {
      column.primary > 0
    } else {
      names.any(n => matches_identifier(column.name, identifier(n)))
    }
  })
}

///|
/// Whether an UPDATE of `changed` columns of `table` has foreign key work
/// (`sqlite3FkRequired`): it changes a column of a key of the table, or a
/// column a key that references the table names.
fn foreign_update_required(
  store : Store,
  table : Table,
  changed : Array[Int32],
) -> Bool {
  table.foreign_keys.any(fk => {
    foreign_columns(fk).any(c => changed.contains(c))
  }) ||
  store.tables.any(child => {
    child.foreign_keys.any(fk => {
      same_name(fk.parent, table.name) &&
      foreign_parent_changed(table, fk, changed)
    })
  })
}

///|
/// The foreign key checks SQLite compiles into a write, which fail it however
/// many rows it reads (`sqlite3FkCheck`, `sqlite3FkOldmask`). INSERT and DELETE
/// check every key of the table. An UPDATE that changes no key column of the
/// table or of a key referencing it checks nothing, and otherwise the keys it
/// changes. DELETE, a key-changing UPDATE and an INSERT of several writes also
/// check every key that references the table, any INSERT its deferred ones,
/// and report the first in `foreign_children` order.
fn prepare_foreign_write(
  store : Store,
  table : Table,
  write : ForeignWrite,
) -> Unit raise SqlError {
  if !FEATURE_FOREIGN_KEYS || !store.foreign_keys {
    return
  }
  let (changed, every) = match write {
    InsertRows(every) => (None, every)
    DeleteRows => (None, true)
    UpdateColumns(changed) => {
      guard foreign_update_required(store, table, changed) else { return }
      (Some(changed), true)
    }
  }
  check_foreign_parents(store, table, changed)
  for child in foreign_children(store, table) {
    for fk in child.foreign_keys.rev() {
      if same_name(fk.parent, table.name) &&
        (every || store.deferred || fk.initially_deferred == Some(true)) &&
        !foreign_key_located(store, table, fk) {
        fail(foreign_mismatch(child.name, fk.parent))
      }
    }
  }
}

///|
/// The writes of the foreign key actions a write to `table` can run on the
/// tables that reference it (`fkActionTrigger`), each with a key naming it:
/// ON DELETE CASCADE deletes, SET NULL, SET DEFAULT and ON UPDATE CASCADE
/// update the key columns. RESTRICT and NO ACTION write nothing.
fn foreign_write_actions(
  store : Store,
  table : Table,
  write : ForeignWrite,
  drop~ : Bool = false,
) -> Array[(String, Table, ForeignWrite, Array[String])] raise SqlError {
  let actions = []
  let changed = match write {
    InsertRows(_) => return actions
    UpdateColumns(changed) => Some(changed)
    DeleteRows => None
  }
  // The newest key that references the table first, as the actions run.
  for child in foreign_children(store, table) {
    for i in 0..<child.foreign_keys.length() {
      let k = child.foreign_keys.length() - 1 - i
      let fk = child.foreign_keys[k]
      guard same_name(fk.parent, table.name) &&
        (changed is None || foreign_parent_changed(table, fk, changed.unwrap())) &&
        (!drop || foreign_key_located(store, table, fk)) else {
        continue
      }
      let action = foreign_action(fk, changed is Some(_))
      let key = "\u{0}\{child.name}\u{0}\{k}\{changed is None}"
      if action == "cascade" && changed is None {
        actions.push((key, child, DeleteRows, []))
      } else if action != "no action" && action != "restrict" {
        let columns = foreign_columns(fk)
        actions.push(
          (
            key,
            child,
            changed_columns(child, columns.copy()),
            columns.map(i => child.columns[i].name),
          ),
        )
      }
    }
  }
  actions
}

///|
/// Whether a DELETE from `table` counts foreign key violations: foreign keys
/// are on and the table has a key or a key references it.
fn foreign_keys_involved(store : Store, table : Table) -> Bool {
  FEATURE_FOREIGN_KEYS &&
  store.foreign_keys &&
  (
    !table.foreign_keys.is_empty() ||
    store.tables.any(child => {
      child.foreign_keys.any(fk => same_name(fk.parent, table.name))
    })
  )
}

///|
/// Adds `n` to the counter SQLite's `OP_FkCounter` adds to for `fk`: a
/// deferred key's, while `defer_foreign_keys` is on the one it defers, and
/// otherwise the statement's.
fn foreign_counter_add(store : Store, fk : ForeignKey, n : Int) -> Unit {
  let tx = store.transactions
  if fk.initially_deferred == Some(true) {
    tx.foreign_deferred += n
  } else if store.deferred {
    tx.foreign_deferred_immediate += n
  } else {
    tx.foreign_statement += n
  }
}

///|
/// Whether there is no violation for a write to resolve through `fk`
/// (`OP_FkIfZero`), when SQLite skips looking for one.
fn foreign_counter_zero(store : Store, fk : ForeignKey) -> Bool {
  let tx = store.transactions
  tx.foreign_deferred_immediate == 0 &&
  (
    if fk.initially_deferred == Some(true) {
      tx.foreign_deferred == 0
    } else {
      tx.foreign_statement == 0
    }
  )
}

///|
/// Whether `parent` has the row that a child row with `values` refers to
/// through `fk`, as `fkLookupParent` looks for it: by rowid for an INTEGER
/// PRIMARY KEY, with the value as an integer, and otherwise in the key's index,
/// with the parent columns' affinities and collations. `excluded` is a row
/// SQLite has already deleted.
fn foreign_parent_found(
  store : Store,
  parent : Table,
  fk : ForeignKey,
  values : Array[Value],
  excluded : Int64?,
) -> Bool raise SqlError {
  let columns = foreign_columns(fk)
  let targets = foreign_targets(parent, fk)
  if targets.length() == 1 && targets[0] == integer_primary(parent) {
    guard apply_affinity(values[columns[0]], "integer") is Integer(id) else {
      return false
    }
    return table_row_by_id(store, parent, id) is Some(row) &&
      excluded != Some(row.id)
  }
  let probe : Array[Value] = Array::make(parent.columns.length(), Value::Null)
  for i, target in targets {
    probe[target] = apply_affinity(
      values[columns[i]],
      column_affinity(parent, parent.columns[target]),
    )
  }
  find_index_conflict(
    store,
    parent,
    table_unique_index(parent, targets),
    probe,
    excluded,
  )
  is Some(_)
}

///|
/// Whether a new row of a table whose key `fk` refers to the table itself
/// refers to itself (`fkLookupParent`): its rowid is the value as an integer,
/// or each key column holds the same value as the column it names.
fn foreign_self_match(
  store : Store,
  table : Table,
  fk : ForeignKey,
  row : StoredRow,
) -> Bool raise SqlError {
  let columns = foreign_columns(fk)
  let targets = foreign_targets(table, fk)
  let ipk = integer_primary(table)
  if targets.length() == 1 && targets[0] == ipk {
    return apply_affinity(row.values[columns[0]], "integer") is Integer(id) &&
      id == row.id
  }
  targets
  .mapi((i, target) => {
    let parent = if target == ipk {
      Value::Integer(row.id)
    } else {
      row.values[target]
    }
    !(parent is Null) &&
    compare_stored(store, row.values[columns[i]], parent, "binary") == 0
  })
  .all(v => v)
}

///|
/// The rows of a child table counted by the value of one of its foreign keys,
/// as `fkScanChildren` finds the children of a parent row: `parent = child`
/// with the parent column's collation, both sides NUMERIC when either column
/// has a numeric affinity. A key whose parent is missing or has no such key
/// has no columns and no counts.
priv struct ForeignBuckets {
  columns : Array[Int32]
  targets : Array[Int32]
  affinities : Array[String]
  collations : Array[String]
  rowids : Array[Bool]
  counts : Map[String, Int]
}

///|
fn foreign_bucket_key(
  bucket : ForeignBuckets,
  values : Array[Value],
  rowid : Int64?,
) -> String? {
  let parts : Array[Json] = []
  for i in 0..<bucket.columns.length() {
    let value = match rowid {
      None => values[bucket.columns[i]]
      Some(id) =>
        if bucket.rowids[i] {
          Value::Integer(id)
        } else {
          values[bucket.targets[i]]
        }
    }
    guard primary_part_key(value, bucket.affinities[i], bucket.collations[i])
      is Some(part) else {
      return None
    }
    parts.push(part)
  }
  Some(Json::array(parts).stringify())
}

///|
fn foreign_bucket_add(
  bucket : ForeignBuckets,
  values : Array[Value],
  n : Int,
) -> Unit {
  if bucket.columns.is_empty() {
    return
  }
  guard foreign_bucket_key(bucket, values, None) is Some(key) else { return }
  let count = bucket.counts.get(key).unwrap_or(0) + n
  if count == 0 {
    bucket.counts.remove(key)
  } else {
    bucket.counts[key] = count
  }
}

///|
/// The counts of each key of `child`, built on first use and kept as rows are
/// written (`foreign_buckets_update`) until the schema changes or a statement
/// is rolled back. There is one entry per child table and none is evicted, so
/// a write that reaches many children never scans one of them twice.
fn foreign_buckets(
  store : Store,
  child : Table,
) -> Array[ForeignBuckets] raise SqlError {
  if store.triggers.foreign_buckets.get(child.name) is Some(buckets) {
    return buckets
  }
  let buckets = child.foreign_keys.map(fk => {
    let empty : ForeignBuckets = {
      columns: [],
      targets: [],
      affinities: [],
      collations: [],
      rowids: [],
      counts: {},
    }
    guard store.tables.search_by(t => same_name(t.name, fk.parent)) is Some(i) else {
      return empty
    }
    let parent = store.tables[i]
    guard foreign_key_located(store, parent, fk) else { return empty }
    let columns = foreign_columns(fk)
    let targets = foreign_targets(parent, fk)
    let ipk = integer_primary(parent)
    let numeric = ["integer", "numeric", "real"]
    {
      columns,
      targets,
      affinities: targets.mapi((i, target) => {
        let parent_affinity = if target == ipk {
          "integer"
        } else {
          column_affinity(parent, parent.columns[target])
        }
        if numeric.contains(parent_affinity) ||
          numeric.contains(
            column_affinity(child, child.columns[columns[i]]),
          ) {
          "numeric"
        } else {
          ""
        }
      }),
      collations: targets.map(target => {
        if target == ipk {
          "binary"
        } else {
          parent.columns[target].collation
        }
      }),
      rowids: targets.map(target => target == ipk),
      counts: {},
    }
  })
  for row in child.rows {
    for bucket in buckets {
      foreign_bucket_add(bucket, row.values, 1)
    }
  }
  store.triggers.foreign_buckets[child.name] = buckets
  buckets
}

///|
fn foreign_buckets_update(
  store : Store,
  table : Table,
  previous : StoredRow?,
  next : StoredRow?,
) -> Unit {
  guard store.triggers.foreign_buckets.get(table.name) is Some(buckets) else {
    return
  }
  for bucket in buckets {
    if previous is Some(row) {
      foreign_bucket_add(bucket, row.values, -1)
    }
    if next is Some(row) {
      foreign_bucket_add(bucket, row.values, 1)
    }
  }
}

///|
/// The rows of `child` that `row` of `parent` is the parent of through the key
/// at `index`, without `excluded` when the key refers to its own table: the
/// row itself, or one SQLite has already deleted.
fn foreign_child_count(
  store : Store,
  parent : Table,
  row : StoredRow,
  child : Table,
  index : Int,
  excluded : StoredRow?,
) -> Int raise SqlError {
  let bucket = foreign_buckets(store, child)[index]
  guard !bucket.columns.is_empty() &&
    foreign_bucket_key(bucket, row.values, Some(row.id)) is Some(key) &&
    bucket.counts.get(key) is Some(count) else {
    return 0
  }
  if excluded is Some(gone) &&
    same_name(child.name, parent.name) &&
    table_row_by_id(store, child, gone.id) is Some(stored) &&
    foreign_bucket_key(bucket, stored.values, None) == Some(key) {
    count - 1
  } else {
    count
  }
}

///|
/// Counts the foreign key violations that a write of one row of `table` adds
/// and resolves, as `sqlite3FkCheck` does: for the row as it was (`old`), before
/// it is deleted, and for the row as written, before it is stored. A violation
/// counts once for each row that has it, so one that a statement adds and
/// another that it resolves cancel, and one that was there before the
/// statement fails nothing. An UPDATE of `changed` counts only when it changes
/// a key column, and then the keys it changes and a key to the table itself.
/// `excluded` is the row SQLite has deleted when the new row is checked: the
/// old row of an UPDATE. `single` is one row inserted outside a trigger, which
/// SQLite fails at once instead and does not count for the keys that
/// reference the table. DROP TABLE (`drop`) counts a missing parent table as
/// empty and skips a key whose parent has no such key.
fn foreign_count(
  store : Store,
  table : Table,
  row : StoredRow,
  old : Bool,
  changed : Array[Int32]?,
  excluded : StoredRow?,
  single~ : Bool = false,
  drop~ : Bool = false,
) -> Unit raise SqlError {
  if !FEATURE_FOREIGN_KEYS || !store.foreign_keys {
    return
  }
  if changed is Some(columns) && !foreign_update_required(store, table, columns) {
    return
  }
  // The table's own keys, the last declared first.
  for fk in table.foreign_keys.rev() {
    let columns = foreign_columns(fk)
    if changed is Some(changes) &&
      !same_name(table.name, fk.parent) &&
      !columns.any(c => changes.contains(c)) {
      continue
    }
    guard store.tables.search_by(t => same_name(t.name, fk.parent)) is Some(i) else {
      // A view or the schema table has no key, which DROP skips.
      if drop &&
        !has_name(["sqlite_master", "sqlite_schema"], fk.parent) &&
        !store.objects.any(o => o.kind == "view" && same_name(o.name, fk.parent)) &&
        !columns.any(c => row.values[c] is Null) {
        foreign_counter_add(store, fk, -1)
      }
      continue
    }
    let parent = store.tables[i]
    if !foreign_key_located(store, parent, fk) ||
      columns.any(c => row.values[c] is Null) {
      continue
    }
    if old {
      if !foreign_counter_zero(store, fk) &&
        !foreign_parent_found(store, parent, fk, row.values, None) {
        foreign_counter_add(store, fk, -1)
      }
    } else {
      // The old row of an UPDATE is gone from its own table.
      let own = same_name(parent.name, table.name)
      if !(own && foreign_self_match(store, table, fk, row)) &&
        !foreign_parent_found(
          store,
          parent,
          fk,
          row.values,
          if own {
            excluded.map(r => r.id)
          } else {
            None
          },
        ) {
        foreign_counter_add(store, fk, 1)
      }
    }
  }
  // The keys that reference the table, as `sqlite3FkReferences` lists them.
  for child in foreign_children(store, table) {
    for i in 0..<child.foreign_keys.length() {
      let index = child.foreign_keys.length() - 1 - i
      let fk = child.foreign_keys[index]
      guard same_name(fk.parent, table.name) &&
        (
          changed is None ||
          foreign_parent_changed(table, fk, changed.unwrap())
        ) &&
        !(single && fk.initially_deferred != Some(true) && !store.deferred) &&
        foreign_key_located(store, table, fk) else {
        continue
      }
      if old {
        let count = foreign_child_count(
          store,
          table,
          row,
          child,
          index,
          Some(row),
        )
        if count != 0 {
          foreign_counter_add(store, fk, count)
        }
      } else if !foreign_counter_zero(store, fk) {
        let count = foreign_child_count(
          store, table, row, child, index, excluded,
        )
        if count != 0 {
          foreign_counter_add(store, fk, -count)
        }
      }
    }
  }
}

///|
/// The end of a statement outside a trigger: SQLite fails it while the
/// violations of its immediate keys do not sum to zero
/// (`sqlite3VdbeCheckFkImmediate`), and outside a transaction it commits, which
/// fails while the deferred ones do not, and either way clears them and
/// `defer_foreign_keys`.
fn foreign_statement_end(store : Store) -> Unit raise SqlError {
  if !FEATURE_FOREIGN_KEYS {
    return
  }
  let tx = store.transactions
  let violations = tx.foreign_statement
  tx.foreign_statement = 0
  if violations != 0 {
    fail("FOREIGN KEY constraint failed")
  }
  if tx.frames.is_empty() {
    let deferred = tx.foreign_deferred + tx.foreign_deferred_immediate
    foreign_reset_deferred(store)
    store.deferred = false
    if deferred != 0 {
      fail("FOREIGN KEY constraint failed")
    }
  }
}

///|
/// DROP TABLE of `table` deletes its rows first while foreign keys are on and
/// a key references it, or while a deferred violation is pending and the table
/// has a deferred key, or any key under `defer_foreign_keys`
/// (`sqlite3FkDropTable`): without the table's triggers,
/// with the actions of the keys that reference it, counting its own keys as
/// DROP does (`foreign_count`). It fails before the schema changes while the
/// immediate violations do not sum to zero.
fn foreign_drop_table(store : Store, table : Table) -> Unit raise SqlError {
  if !FEATURE_FOREIGN_KEYS || !store.foreign_keys {
    return
  }
  let referenced = store.tables.any(child => {
    child.foreign_keys.any(fk => same_name(fk.parent, table.name))
  })
  if !referenced {
    let tx = store.transactions
    // A key of the table's own, deferred or under `defer_foreign_keys`.
    if !table.foreign_keys.any(fk => {
        store.deferred || fk.initially_deferred == Some(true)
      }) {
      return
    }
    if tx.foreign_deferred == 0 && tx.foreign_deferred_immediate == 0 {
      return
    }
  }
  // The DELETE that DROP runs ignores the keys whose parent key is missing
  // (`disableTriggers` makes `sqlite3FkLocateIndex` report nothing), so their
  // actions, RESTRICT and counts are skipped. The writes of an action still
  // fail on one, as the action's program is compiled without the flag.
  prepare_write_program(store, table, DeleteRows, [], [], triggers=false, drop=true)
  store.changes = 0
  for candidate in scan_rows(store, table) {
    guard reread_target_row(store, table, candidate) is Some(row) else {
      continue
    }
    if remove_row(store, table, row, 0, false, drop=true) {
      store.changes += 1
    }
  }
  if !store.deferred && store.transactions.foreign_statement != 0 {
    fail("FOREIGN KEY constraint failed")
  }
}
