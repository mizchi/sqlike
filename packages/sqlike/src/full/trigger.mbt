///|
#derive(ToJson)
priv struct TriggerDefinition {
  timing : String
  event : String
  columns : Array[String]
  condition : Expr
  body : Array[DataStatement]
}

///|
/// Connection-local execution frames, never serialized or shared with a clone.
priv struct TriggerRuntime {
  mut clock : Int64?
  mut row : Environment
  active : Array[String]
  mut recursive : Bool
  mut prior_changes : Int32
  mut data_depth : Int32
  mut failed_statement : Bool
  mut conflict_override : String?
  mut frames : StatementFrames
  // The write programs prepared since the schema last changed
  // (`prepare_program_once`).
  programs : Map[String, Bool]
  // The rows of each child table per key of a foreign key, for counting the
  // children of a parent row (`foreign_child_count`); kept as rows change.
  foreign_buckets : Map[String, Array[ForeignBuckets]]
  // The AUTOINCREMENT counters the running statement read (`sequence_begin`).
  mut sequence_slots : Array[SequenceSlot]
  /// SQL wrote `sqlite_sequence` in the running statement, whose counters
  /// `sequence_end` then reads again.
  mut sequence_written : Bool
}

///|
fn trigger_runtime() -> TriggerRuntime {
  {
    clock: None,
    row: [],
    active: [],
    recursive: false,
    prior_changes: 0,
    data_depth: 0,
    failed_statement: false,
    conflict_override: None,
    frames: no_statement_frames(),
    programs: {},
    foreign_buckets: {},
    sequence_slots: [],
    sequence_written: false,
  }
}

///|
fn connection_changes(store : Store) -> Int32 {
  if store.triggers.failed_statement {
    0
  } else {
    store.changes
  }
}

///|
fn trigger_raise_action(args : Array[Expr]) -> String raise SqlError {
  guard !args.is_empty() && args[0] is Column("", name) else {
    fail("unsupported RAISE() action")
  }
  let name = identifier(name)
  guard (name == "ignore" && args.length() == 1) ||
    (name == "abort" && args.length() == 2) else {
    fail("unsupported RAISE() action")
  }
  name
}

///|
fn trigger_environment(
  table : Table,
  event : String,
  before : StoredRow?,
  after : StoredRow?,
) -> Environment {
  let mut env : Environment = []
  if event != "insert" && before is Some(row) {
    env = env + row_environment(table, row, "old", pseudo=true)
  }
  if event != "delete" && after is Some(row) {
    env = env + row_environment(table, row, "new", pseudo=true)
  }
  env
}

///|
fn trigger_applies(
  trigger : TriggerDefinition,
  event : String,
  columns : Array[String],
) -> Bool {
  trigger.event == event &&
  (
    trigger.columns.is_empty() ||
    trigger.columns.any(c => columns.any(n => identifier(c) == identifier(n)))
  )
}

///|
fn validate_trigger_metadata(
  table : Table,
  object : SchemaObject,
) -> Unit raise SqlError {
  guard FEATURE_TRIGGERS else { fail("feature disabled: triggers") }
  validate_optional_features(object)
  guard object.trigger is Some(t) &&
    ["before", "after"].contains(t.timing) &&
    ["insert", "update", "delete"].contains(t.event) &&
    !t.body.is_empty() &&
    t.body.length() <= 1000 &&
    (t.event == "update" || t.columns.is_empty()) &&
    (t.timing != "before" || t.body.all(data_readonly)) &&
    identifier(object.table) == identifier(table.name) else {
    fail("invalid or unsupported trigger definition")
  }
}

///|
fn prepare_trigger(
  store : Store,
  table : Table,
  object : SchemaObject,
  each? : (DataStatement) -> Unit raise SqlError,
) -> Unit raise SqlError {
  guard FEATURE_TRIGGERS else { fail("feature disabled: triggers") }
  validate_trigger_metadata(table, object)
  guard object.trigger is Some(t) else { fail("missing trigger definition") }
  let row = { id: 0L, values: Array::make(table.columns.length(), Null), }
  let old = store.triggers.row
  store.triggers.row = trigger_environment(table, t.event, Some(row), Some(row))
  store.triggers.active.push(identifier(object.name))
  defer {
    store.triggers.row = old
    ignore(store.triggers.active.pop())
  }
  prepare_expression(t.condition, evaluation(store, [], []), false, false)
  for statement in t.body {
    ignore(prepared_names(store, statement, 0))
    if each is Some(prepare) {
      prepare(statement)
    }
  }
}

///|
fn prepare_trigger_event(
  store : Store,
  table : Table,
  event : String,
  columns : Array[String],
) -> Unit raise SqlError {
  if !FEATURE_TRIGGERS {
    return
  }
  for object in store.objects {
    if object.kind == "trigger" &&
      matches_identifier(object.table, identifier(table.name)) &&
      object.trigger is Some(t) &&
      trigger_applies(t, event, columns) {
      prepare_trigger(store, table, object)
    }
  }
}

///|
fn has_trigger(
  store : Store,
  table : Table,
  event : String,
  columns : Array[String],
) -> Bool {
  FEATURE_TRIGGERS &&
  store.objects.any(o => {
    o.kind == "trigger" &&
    matches_identifier(o.table, identifier(table.name)) &&
    o.trigger is Some(t) &&
    trigger_applies(t, event, columns)
  })
}

///|
/// Prepares what a write can run, as SQLite compiles it before reading a row:
/// the foreign key actions it can take and the triggers it can fire (UPDATE OF
/// `columns`), with the writes of their bodies, each action and trigger once
/// (`seen`). A write run inside a trigger prepares only the triggers it fires:
/// the statement that fired the trigger has prepared the rest (`nested` marks
/// the writes of a body this walk prepares).
fn prepare_write_program(
  store : Store,
  table : Table,
  write : ForeignWrite,
  columns : Array[String],
  seen : Array[String],
  triggers~ : Bool = true,
  nested~ : Bool = false,
  drop~ : Bool = false,
) -> Unit raise SqlError {
  if !FEATURE_TRIGGERS && !FEATURE_FOREIGN_KEYS {
    return
  }
  let event = match write {
    InsertRows(_) => "insert"
    UpdateColumns(_) => "update"
    DeleteRows => "delete"
  }
  if !nested && !store.triggers.active.is_empty() {
    if triggers {
      prepare_trigger_event(store, table, event, columns)
    }
    return
  }
  // SQLite compiles the triggers first, the newest first (an INSERT its
  // BEFORE triggers, then its AFTER triggers), then the actions, and reports
  // the first that fails.
  let passes = if event == "insert" { 2 } else { 1 }
  for pass in 0..<passes {
    guard FEATURE_TRIGGERS && triggers else { break }
    for object in store.objects.rev() {
      guard object.kind == "trigger" &&
        matches_identifier(object.table, identifier(table.name)) &&
        object.trigger is Some(t) &&
        (passes == 1 || (t.timing == "after") == (pass == 1)) &&
        trigger_applies(t, event, columns) &&
        !seen.contains(identifier(object.name)) else {
        continue
      }
      seen.push(identifier(object.name))
      // The body checks the names and foreign keys of each write
      // (`prepared_names`), and SQLite compiles the write's own program before
      // the next one.
      prepare_trigger(store, table, object, each=statement => match statement {
        PreparedInsert(insertion) => {
          // The conflict policy of the outermost INSERT that gave one applies
          // to the INSERTs it fires, as in `insert_rows`.
          let prior = store.triggers.conflict_override
          let insertion = if prior is Some(conflict) {
            { ..insertion, conflict, }
          } else {
            store.triggers.conflict_override = insertion.conflict_override
            insertion
          }
          defer {
            store.triggers.conflict_override = prior
          }
          prepare_insert_program(
            store,
            dml_table(store, insertion.table),
            insertion,
            seen,
            nested=true,
          )
        }
        PreparedUpdate(name, setters, _, _) => {
          let target = dml_table(store, name)
          let names = setters.map(p => p.0)
          prepare_write_program(
            store,
            target,
            update_write(store, target, names),
            names,
            seen,
            nested=true,
          )
        }
        PreparedDelete(name, _, _) =>
          prepare_write_program(
            store,
            dml_table(store, name),
            DeleteRows,
            [],
            seen,
            nested=true,
          )
        _ => ()
      })
    }
  }
  if FEATURE_FOREIGN_KEYS && store.foreign_keys {
    for action in foreign_write_actions(store, table, write, drop~) {
      let (key, child, child_write, child_columns) = action
      guard !seen.contains(key) else { continue }
      seen.push(key)
      prepare_foreign_write(store, child, child_write)
      prepare_write_program(
        store,
        child,
        child_write,
        child_columns,
        seen,
        nested~,
      )
    }
  }
}

///|
/// Runs `prepare`, a write's `prepare_foreign_write` and `prepare_write_program`,
/// once for each `key` while the schema and the settings that change the
/// program stay the same, as SQLite keeps a prepared statement's program.
/// Inside a trigger it runs every time. `schema_changed` and ROLLBACK forget
/// the programs; one that failed is prepared again.
fn prepare_program_once(
  store : Store,
  key : String,
  prepare : () -> Unit raise SqlError,
) -> Unit raise SqlError {
  if !FEATURE_TRIGGERS && !FEATURE_FOREIGN_KEYS {
    return
  }
  if !store.triggers.active.is_empty() {
    prepare()
    return
  }
  let flags = (if store.foreign_keys { 1 } else { 0 }) +
    (if store.deferred { 2 } else { 0 }) +
    (if store.triggers.recursive { 4 } else { 0 })
  let key = "\{key}\u{0}\{flags}" +
    store.triggers.conflict_override.unwrap_or("")
  let programs = store.triggers.programs
  guard !programs.contains(key) else { return }
  prepare()
  if programs.length() >= 64 {
    programs.clear()
  }
  programs[key] = true
}

///|
/// The foreign key checks of an INSERT and of its upsert's UPDATE.
fn prepare_insert_checks(
  store : Store,
  table : Table,
  insertion : Insertion,
) -> Unit raise SqlError {
  if !FEATURE_FOREIGN_KEYS || !store.foreign_keys {
    return
  }
  prepare_foreign_write(store, table, insert_write(store, table, insertion))
  if CAP_QUERY_UPSERT && insertion.conflict == "update" {
    prepare_foreign_write(
      store,
      table,
      update_write(store, table, insertion.updates.map(p => p.0)),
    )
  }
}

///|
/// `prepare_write_program` for an INSERT, its upsert's UPDATE and the DELETE
/// of the rows REPLACE removes, whose DELETE triggers fire only with
/// recursive triggers.
fn prepare_insert_program(
  store : Store,
  table : Table,
  insertion : Insertion,
  seen : Array[String],
  nested~ : Bool = false,
) -> Unit raise SqlError {
  prepare_write_program(store, table, InsertRows(true), [], seen, nested~)
  if CAP_QUERY_UPSERT && insertion.conflict == "update" {
    let names = insertion.updates.map(p => p.0)
    prepare_write_program(
      store,
      table,
      update_write(store, table, names),
      names,
      seen,
      nested~,
    )
  }
  if ((FEATURE_FOREIGN_KEYS && store.foreign_keys) ||
    (FEATURE_TRIGGERS && store.triggers.recursive)) &&
    insertion.conflict == "replace" &&
    replaceable(store, table) {
    prepare_write_program(
      store,
      table,
      DeleteRows,
      [],
      seen,
      triggers=store.triggers.recursive,
      nested~,
    )
  }
}

///|
fn fire_trigger(
  store : Store,
  table : Table,
  object : SchemaObject,
  before : StoredRow?,
  after : StoredRow?,
) -> Bool raise SqlError {
  guard object.trigger is Some(t) else { fail("missing trigger definition") }
  guard store.triggers.active.length() < 32 else {
    fail("too many levels of trigger recursion")
  }
  let env = store.triggers.row
  let changes = store.changes
  let rowid = store.last_rowid
  store.triggers.row = trigger_environment(table, t.event, before, after)
  store.triggers.active.push(identifier(object.name))
  store.changes = store.triggers.prior_changes
  defer {
    store.triggers.row = env
    ignore(store.triggers.active.pop())
    store.changes = changes
    store.last_rowid = rowid
  }
  try {
    if !holds(t.condition, evaluation(store, [], [])) {
      return true
    }
    for statement in t.body {
      ignore(execute_data_statement(store, statement, []))
    }
    true
  } catch {
    TriggerIgnore => false
    TriggerAbort(message) => raise TriggerAbort(message)
    SqlError(message) => fail(message)
  }
}

///|
#derive(ToJson)
priv struct LegacyInsertion {
  table : String
  columns : Array[String]
  values : Array[Array[Expr]]
  conflict : String
  target : Array[String]
  updates : Array[(String, Expr)]
  predicate : Expr
  returning : Array[Projection]
}

///|
impl @json.ToJson for Insertion with fn to_json(self) {
  let json = @json.to_json(
    (
      {
        table: self.table,
        columns: self.columns,
        values: self.values,
        conflict: self.conflict,
        target: self.target,
        updates: self.updates,
        predicate: self.predicate,
        returning: self.returning,
      } : LegacyInsertion),
  )
  if json is Object(fields) {
    if self.conflict_override is Some(value) {
      fields["conflict_override"] = @json.to_json(value)
    }
    if self.selection is Some(value) {
      fields["selection"] = @json.to_json(value)
    }
    if self.target_predicate is Some(value) {
      fields["target_predicate"] = @json.to_json(value)
    }
  }
  json
}

///|
fn run_triggers(
  store : Store,
  table : Table,
  timing : String,
  event : String,
  columns : Array[String],
  before : StoredRow?,
  after : StoredRow?,
) -> Bool raise SqlError {
  if !FEATURE_TRIGGERS {
    return true
  }
  let triggers = store.objects.filter(o => {
    o.kind == "trigger" && matches_identifier(o.table, identifier(table.name))
  })
  for i in 0..<triggers.length() {
    let object = triggers[triggers.length() - 1 - i]
    if object.trigger is Some(t) &&
      t.timing == timing &&
      trigger_applies(t, event, columns) &&
      (
        store.triggers.recursive ||
        !store.triggers.active.contains(identifier(object.name))
      ) {
      if !fire_trigger(store, table, object, before, after) {
        return false
      }
    }
  }
  true
}
