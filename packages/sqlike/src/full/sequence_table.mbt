///|
/// SQLite's `sqlite_sequence`: an ordinary table without declared types that
/// the first AUTOINCREMENT table creates right after itself, and that SQL can
/// read and write. A statement reads it when it starts (`autoincBegin`) and
/// writes it when it succeeds (`autoincEnd`); `Table.sequence` holds a table's
/// counter in between (SQLite's `memId`) and, outside a statement, the value
/// its row gives, which the saved formats carry.
let sequence_table_sql : String = "CREATE TABLE sqlite_sequence(name,seq)"

///|
/// A counter a statement read: its table, the row it read and that row's
/// value as an integer.
priv struct SequenceSlot {
  table : Table
  row : Int64?
  original : Int64
}

///|
fn is_sequence_table(table : Table) -> Bool {
  let name = table.name
  name.length() == 15 &&
  (name == "sqlite_sequence" || identifier(name) == "sqlite_sequence")
}

///|
/// A write of `sqlite_sequence`'s rows, after which `sequence_end` reads the
/// counters again.
fn sequence_written(store : Store, table : Table) -> Unit {
  if CAP_QUERY_AUTOINCREMENT && is_sequence_table(table) {
    store.triggers.sequence_written = true
  }
}

///|
fn sequence_table(store : Store) -> Table? {
  // Runtimes for catalogs without AUTOINCREMENT leave the table out
  // (`autoincrement`), and reject a catalog with one at load.
  guard CAP_QUERY_AUTOINCREMENT else { return None }
  for table in store.tables {
    if is_sequence_table(table) {
      return Some(table)
    }
  }
  None
}

///|
fn new_sequence_table() -> Table {
  // Built by hand, as the parser would build it from `sequence_table_sql`, so
  // that the runtimes without a parser can restore the table.
  let column = fn(name) -> ColumnDef {
    {
      name,
      declared: "",
      not_null: false,
      primary: 0,
      primary_desc: None,
      default_value: Literal(Null),
      default_source: Some(""),
      collation: "binary",
    }
  }
  {
    name: "sqlite_sequence",
    sql: sequence_table_sql,
    columns: [column("name"), column("seq")],
    unique_keys: [],
    checks: [],
    foreign_keys: [],
    without_rowid: false,
    strict: None,
    autoincrement: false,
    sequence: 0L,
    sequence_present: None,
    rows: row_pages([]),
  }
}

///|
/// The table an AUTOINCREMENT table's CREATE TABLE creates, if it is the first.
fn sequence_created(store : Store, table : Table) -> Unit {
  if CAP_QUERY_AUTOINCREMENT &&
    table.autoincrement &&
    sequence_table(store) is None {
    store.tables.push(new_sequence_table())
  }
}

///|
/// The row SQLite reads for `name`: the first in rowid order whose `name` is
/// the table's name (BINARY).
fn sequence_row(sequence : Table, name : String) -> StoredRow? {
  let mut found : StoredRow? = None
  for row in sequence.rows {
    if row.values.length() == 2 &&
      row.values[0] is Text(text) &&
      text == name &&
      (found is None || row.id < found.unwrap().id) {
      found = Some(row)
    }
  }
  found
}

///|
/// Each AUTOINCREMENT table's counter from its row, as the next statement
/// reads it (`OP_AddImm` makes the value an integer, as CAST does), for the
/// formats that save the counters.
fn sequence_sync(store : Store) -> Unit {
  guard sequence_table(store) is Some(sequence) else { return }
  let first : Map[String, StoredRow] = Map([])
  for row in sequence.rows {
    if row.values.length() == 2 && row.values[0] is Text(name) {
      match first.get(name) {
        Some(other) if other.id < row.id => ()
        _ => first[name] = row
      }
    }
  }
  for table in store.tables {
    guard table.autoincrement else { continue }
    match first.get(table.name) {
      Some(row) => {
        table.sequence = cast_integer(row.values[1])
        table.sequence_present = Some(true)
      }
      None => {
        table.sequence = 0L
        if table.sequence_present is Some(true) {
          table.sequence_present = Some(false)
        }
      }
    }
  }
}

///|
/// The rows older versions exported from the counters: a table that had
/// written a counter, in table order.
fn sequence_saved_rows(store : Store) -> Array[StoredRow] {
  let rows : Array[StoredRow] = []
  for table in store.tables {
    if table.autoincrement && table.sequence_present is Some(true) {
      rows.push({
        id: (rows.length() + 1).to_int64(),
        values: [Text(table.name), Integer(table.sequence)],
      })
    }
  }
  rows
}

///|
/// A state that has no `sqlite_sequence` (saved before SQLike kept it, or a
/// catalog that left the empty table out) gains it after its first
/// AUTOINCREMENT table, where CREATE TABLE puts it. A saved state's rows come
/// from its counters (`saved`), and an imported table that an older version
/// kept but did not write gains the counters it advanced since.
fn sequence_restore(store : Store, saved~ : Bool) -> Unit {
  guard CAP_QUERY_AUTOINCREMENT else { return }
  match sequence_table(store) {
    Some(sequence) =>
      if saved {
        let rows = sequence.rows.copy()
        let mut changed = false
        for table in store.tables {
          guard table.autoincrement && table.sequence_present is Some(true) else {
            continue
          }
          let value : Array[Value] = [Text(table.name), Integer(table.sequence)]
          match sequence_row(sequence, table.name) {
            None => {
              let mut id = 0L
              for row in rows {
                id = id.max(row.id)
              }
              rows.push({ id: id + 1L, values: value, })
              changed = true
            }
            Some(row) =>
              if table.sequence > cast_integer(row.values[1]) {
                if rows.search_by(r => r.id == row.id) is Some(i) {
                  rows[i] = { id: row.id, values: value, }
                  changed = true
                }
              }
          }
        }
        if changed {
          invalidate_table_indexes(store, sequence)
          sequence.rows = row_pages(rows)
        }
      }
    None => {
      guard store.tables.search_by(t => t.autoincrement) is Some(first) else {
        return
      }
      let sequence = new_sequence_table()
      if saved {
        sequence.rows = row_pages(sequence_saved_rows(store))
      }
      store.tables.insert(first + 1, sequence)
    }
  }
  sequence_sync(store)
}

///|
/// A saved state whose counters were written without `sqlite_sequence` (an
/// older delta or snapshot applied to a state that gained the table): its rows
/// are those counters again.
fn sequence_rebuild(store : Store) -> Unit {
  guard CAP_QUERY_AUTOINCREMENT else { return }
  if sequence_table(store) is Some(sequence) {
    invalidate_table_indexes(store, sequence)
    sequence.rows = row_pages(sequence_saved_rows(store))
  }
  sequence_sync(store)
}

///|
/// The counters a delta or snapshot carries, after they are applied: a state
/// written before `sqlite_sequence` gains its rows from them, and one whose
/// writer kept an imported table without writing it (0.3.0) gains the
/// counters it advanced since. A state SQLike wrote since is unchanged.
fn sequence_applied(store : Store, legacy : Bool) -> Unit {
  if legacy {
    sequence_rebuild(store)
  } else {
    sequence_restore(store, saved=true)
  }
}

///|
/// A saved `sqlite_sequence` has the columns CREATE TABLE gives it.
fn sequence_validate(table : Table) -> Unit raise SqlError {
  guard !CAP_QUERY_AUTOINCREMENT ||
    !is_sequence_table(table) ||
    table_definition(table) == table_definition(new_sequence_table()) else {
    fail("invalid sqlite_sequence definition")
  }
}

///|
/// A compiled program's identity (`programId`) is that of the program as it
/// was compiled, without the empty `sqlite_sequence` loading put back.
fn[T] sequence_unrestored(store : Store, added : Bool, f : () -> T) -> T {
  guard CAP_QUERY_AUTOINCREMENT &&
    added &&
    store.tables.search_by(t => t.autoincrement) is Some(first) &&
    first + 1 < store.tables.length() &&
    is_sequence_table(store.tables[first + 1]) else {
    return f()
  }
  let sequence = store.tables.remove(first + 1)
  let result = f()
  store.tables.insert(first + 1, sequence)
  result
}

///|
/// A compiled catalog leaves out an empty `sqlite_sequence` that follows its
/// first AUTOINCREMENT table, so its artifact and schemaId stay those of the
/// catalogs compiled before SQLike kept the table; loading puts it back.
fn sequence_strip(store : Store) -> Unit {
  guard CAP_QUERY_AUTOINCREMENT &&
    store.tables.search_by(t => t.autoincrement) is Some(first) &&
    first + 1 < store.tables.length() &&
    is_sequence_table(store.tables[first + 1]) &&
    store.tables[first + 1].rows.is_empty() else {
    return
  }
  ignore(store.tables.remove(first + 1))
}

///|
/// Formats that list a table's counters by position, from before
/// `sqlite_sequence`: the tables without it.
fn sequence_legacy_tables(store : Store, count : Int32) -> Array[Table]? {
  guard CAP_QUERY_AUTOINCREMENT &&
    count + 1 == store.tables.length() &&
    sequence_table(store) is Some(_) else {
    return None
  }
  Some(store.tables.filter(t => !is_sequence_table(t)))
}

///|
/// The AUTOINCREMENT tables a statement counts, in the order SQLite compiles
/// their INSERTs (`autoIncBegin`): the INSERT's own table, then the INSERTs of
/// the programs it can run, each trigger and foreign key action once. An
/// INSERT runs its BEFORE triggers, its upsert's UPDATE or REPLACE's DELETE,
/// then its AFTER triggers; an UPDATE or DELETE its triggers, the newest
/// first, then its foreign key actions. A trigger whose WHEN is false counts.
fn sequence_targets(store : Store, statement : DataStatement) -> Array[Table] {
  let targets : Array[Table] = []
  let seen : Array[String] = []
  match statement {
    PreparedInsert(insertion) =>
      sequence_insert_walk(
        store,
        insertion,
        insertion.conflict,
        insertion.conflict_override,
        targets,
        seen,
      )
    PreparedUpdate(name, setters, _, _) =>
      sequence_write_walk(
        store,
        name,
        "update",
        setters.map(p => p.0),
        None,
        targets,
        seen,
      )
    PreparedDelete(name, _, _) =>
      sequence_write_walk(store, name, "delete", [], None, targets, seen)
    _ => ()
  }
  targets
}

///|
fn sequence_lookup(store : Store, name : String) -> Table? {
  let key = identifier(name)
  for table in store.tables {
    if matches_identifier(table.name, key) {
      return Some(table)
    }
  }
  None
}

///|
fn sequence_insert_walk(
  store : Store,
  insertion : Insertion,
  conflict : String,
  conflict_override : String?,
  targets : Array[Table],
  seen : Array[String],
) -> Unit {
  guard sequence_lookup(store, insertion.table) is Some(table) else { return }
  if table.autoincrement && !targets.any(t => physical_equal(t, table)) {
    targets.push(table)
  }
  sequence_trigger_walk(
    store,
    table,
    "insert",
    [],
    Some("before"),
    conflict_override,
    targets,
    seen,
  )
  if conflict == "update" {
    sequence_write_walk(
      store,
      table.name,
      "update",
      insertion.updates.map(p => p.0),
      conflict_override,
      targets,
      seen,
    )
  }
  let replaces = conflict == "replace" &&
    (
      (FEATURE_FOREIGN_KEYS && store.foreign_keys) ||
      (FEATURE_TRIGGERS && store.triggers.recursive)
    ) &&
    (replaceable(store, table) catch { _ => false })
  if replaces {
    sequence_write_walk(
      store,
      table.name,
      "delete",
      [],
      conflict_override,
      targets,
      seen,
      triggers=store.triggers.recursive,
    )
  }
  sequence_trigger_walk(
    store,
    table,
    "insert",
    [],
    Some("after"),
    conflict_override,
    targets,
    seen,
  )
}

///|
fn sequence_write_walk(
  store : Store,
  name : String,
  event : String,
  columns : Array[String],
  conflict_override : String?,
  targets : Array[Table],
  seen : Array[String],
  triggers~ : Bool = true,
  drop~ : Bool = false,
) -> Unit {
  guard sequence_lookup(store, name) is Some(table) else { return }
  if triggers {
    sequence_trigger_walk(
      store,
      table,
      event,
      columns,
      None,
      conflict_override,
      targets,
      seen,
    )
  }
  guard FEATURE_FOREIGN_KEYS && store.foreign_keys else { return }
  let actions = try {
    let write = if event == "update" {
      update_write(store, table, columns)
    } else {
      DeleteRows
    }
    foreign_write_actions(store, table, write, drop~)
  } catch {
    _ => return
  }
  for action in actions {
    let (key, child, child_write, child_columns) = action
    guard !seen.contains(key) else { continue }
    seen.push(key)
    // SQLite codes an action once, with ABORT (`fkActionTrigger`): its
    // UPDATE fires the child's triggers under ABORT, its DELETE under their
    // own policies, whatever the statement's.
    let (child_event, child_conflict) = if child_write is DeleteRows {
      ("delete", None)
    } else {
      ("update", Some("abort"))
    }
    sequence_write_walk(
      store,
      child.name,
      child_event,
      child_columns,
      child_conflict,
      targets,
      seen,
    )
  }
}

///|
fn sequence_trigger_walk(
  store : Store,
  table : Table,
  event : String,
  columns : Array[String],
  timing : String?,
  conflict_override : String?,
  targets : Array[Table],
  seen : Array[String],
) -> Unit {
  guard FEATURE_TRIGGERS else { return }
  for object in store.objects.rev() {
    guard object.kind == "trigger" &&
      matches_identifier(object.table, identifier(table.name)) &&
      object.trigger is Some(t) &&
      (timing is None || timing == Some(t.timing)) &&
      trigger_applies(t, event, columns) else {
      continue
    }
    // SQLite codes a trigger once for each conflict policy that fires it
    // (`getRowTrigger`).
    let key = identifier(object.name) +
      "\u{0}" +
      conflict_override.unwrap_or("")
    guard !seen.contains(key) else { continue }
    seen.push(key)
    for statement in t.body {
      match statement {
        // The conflict policy of the outermost INSERT that gave one applies
        // to the INSERTs it fires, as in `insert_rows`.
        PreparedInsert(insertion) =>
          match conflict_override {
            Some(conflict) =>
              sequence_insert_walk(
                store, insertion, conflict, conflict_override, targets, seen,
              )
            None =>
              sequence_insert_walk(
                store,
                insertion,
                insertion.conflict,
                insertion.conflict_override,
                targets,
                seen,
              )
          }
        PreparedUpdate(name, setters, _, _) =>
          sequence_write_walk(
            store,
            name,
            "update",
            setters.map(p => p.0),
            conflict_override,
            targets,
            seen,
          )
        PreparedDelete(name, _, _) =>
          sequence_write_walk(
            store,
            name,
            "delete",
            [],
            conflict_override,
            targets,
            seen,
          )
        _ => ()
      }
    }
  }
}

///|
/// The counter of an AUTOINCREMENT table a statement counts, read once: the
/// integer value of its row, or 0 without one.
fn sequence_register(store : Store, table : Table) -> Unit {
  guard CAP_QUERY_AUTOINCREMENT &&
    table.autoincrement &&
    sequence_table(store) is Some(sequence) else {
    return
  }
  let slots = store.triggers.sequence_slots
  guard !slots.any(slot => physical_equal(slot.table, table)) else { return }
  let row = sequence_row(sequence, table.name)
  let original = match row {
    Some(row) => cast_integer(row.values[1])
    None => 0L
  }
  table.sequence = original
  slots.push({ table, row: row.map(r => r.id), original, })
}

///|
fn sequence_begin(store : Store, statement : DataStatement) -> Unit {
  store.triggers.sequence_slots = []
  store.triggers.sequence_written = false
  guard CAP_QUERY_AUTOINCREMENT && sequence_table(store) is Some(_) else {
    return
  }
  for table in sequence_targets(store, statement) {
    sequence_register(store, table)
  }
}

///|
/// DROP TABLE first deletes the table's rows with foreign keys on, as a
/// DELETE without the table's own triggers (`sqlite3FkDropTable`), which
/// counts the INSERTs of the actions it runs.
fn sequence_drop_begin(store : Store, table : Table) -> Unit {
  store.triggers.sequence_slots = []
  store.triggers.sequence_written = false
  guard CAP_QUERY_AUTOINCREMENT &&
    sequence_table(store) is Some(_) &&
    FEATURE_FOREIGN_KEYS &&
    store.foreign_keys else {
    return
  }
  let targets : Array[Table] = []
  sequence_write_walk(
    store,
    table.name,
    "delete",
    [],
    None,
    targets,
    [],
    triggers=false,
    drop=true,
  )
  for target in targets {
    sequence_register(store, target)
  }
}

///|
/// A statement that succeeded writes each counter it read, the last read
/// first: a new row (even of 0) for a table that had none, and the row it read
/// where the counter grew, with the table's name and an integer. The counters
/// then hold their rows' values again; only a statement whose SQL wrote the
/// table needs them read from its rows.
fn sequence_end(store : Store) -> Unit raise SqlError {
  let slots = store.triggers.sequence_slots
  store.triggers.sequence_slots = []
  let written = store.triggers.sequence_written
  guard CAP_QUERY_AUTOINCREMENT && sequence_table(store) is Some(sequence) else {
    return
  }
  for slot in slots.rev() {
    let table = slot.table
    let values : Array[Value] = [Text(table.name), Integer(table.sequence)]
    match slot.row {
      None => {
        // SQLite then tries random rowids, which SQLike does not choose.
        let maximum = maximum_rowid(store, sequence)
        guard maximum < 9223372036854775807L else {
          fail("rowid allocation limit")
        }
        append_table_row(store, sequence, { id: maximum + 1L, values, })
        table.sequence_present = Some(true)
      }
      Some(id) =>
        if table.sequence > slot.original {
          let row = { id, values, }
          match table_row_by_id(store, sequence, id) {
            Some(previous) => replace_table_row(store, sequence, previous, row)
            None => append_table_row(store, sequence, row)
          }
        }
    }
  }
  if written {
    sequence_sync(store)
  }
}

///|
/// DROP TABLE of an AUTOINCREMENT table deletes its rows (`DELETE FROM
/// sqlite_sequence WHERE name = …`).
fn sequence_dropped(store : Store, table : Table) -> Unit {
  guard CAP_QUERY_AUTOINCREMENT &&
    table.autoincrement &&
    sequence_table(store) is Some(sequence) else {
    return
  }
  let rows = sequence.rows.filter(row => {
    row.values.length() == 2 &&
    row.values[0] is Text(name) &&
    name == table.name
  })
  for row in rows {
    remove_table_row(store, sequence, row)
  }
  sequence_sync(store)
}

///|
/// ALTER TABLE RENAME renames the rows of the old name, AUTOINCREMENT or not
/// (`UPDATE sqlite_sequence SET name = new WHERE name = old`).
fn sequence_renamed(store : Store, from : String, to : String) -> Unit {
  guard CAP_QUERY_AUTOINCREMENT && sequence_table(store) is Some(sequence) else {
    return
  }
  let rows = sequence.rows.filter(row => {
    row.values.length() == 2 && row.values[0] is Text(name) && name == from
  })
  for row in rows {
    replace_table_row(store, sequence, row, {
      id: row.id,
      values: [Text(to), row.values[1]],
    })
  }
  sequence_sync(store)
}
