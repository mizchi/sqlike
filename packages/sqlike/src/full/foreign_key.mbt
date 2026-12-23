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
fn foreign_matches(
  store : Store,
  parent : Table,
  row : StoredRow,
  child : StoredRow,
  fk : ForeignKey,
) -> Bool raise SqlError {
  let targets = foreign_targets(parent, fk)
  foreign_columns(fk)
  .mapi((i, c) => {
    !(child.values[c] is Null) &&
    compare_stored(
      store,
      apply_affinity(
        child.values[c],
        column_affinity(parent, parent.columns[targets[i]]),
      ),
      row.values[targets[i]],
      parent.columns[targets[i]].collation,
    ) ==
    0
  })
  .all(v => v)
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
) -> Unit raise SqlError {
  if !FEATURE_FOREIGN_KEYS {
    return
  }
  if !store.foreign_keys {
    return
  }
  for child in store.tables {
    for fk in child.foreign_keys {
      if identifier(fk.parent) == identifier(table.name) &&
        foreign_action(fk, next is Some(_)) == "restrict" &&
        !foreign_unchanged(store, table, old, next, fk) &&
        child.rows.any(r => foreign_matches(store, table, old, r, fk)) {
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
        foreign_unchanged(store, table, old, next, fk) {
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
        if foreign_matches(store, table, old, row, fk) {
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
/// upsert whose UPDATE fires triggers make it several writes.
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
      insertion.conflict == "update" &&
      has_trigger(store, table, "update", insertion.updates.map(p => p.0))
    ),
  )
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
      guard table.foreign_keys.any(fk => {
          foreign_columns(fk).any(c => changed.contains(c))
        }) ||
        store.tables.any(child => {
          child.foreign_keys.any(fk => {
            same_name(fk.parent, table.name) &&
            foreign_parent_changed(table, fk, changed)
          })
        }) else {
        return
      }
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
        (changed is None || foreign_parent_changed(table, fk, changed.unwrap())) else {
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
