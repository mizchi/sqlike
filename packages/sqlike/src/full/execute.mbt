///|
/// Constraints and mutation operate on the row store, independently of parsing.
fn primary_key(table : Table) -> Array[Int32] {
  let keys : Array[(Int32, Int32)] = []
  for i, c in table.columns {
    if c.primary > 0 {
      keys.push((i, c.primary))
    }
  }
  if keys.length() > 1 {
    keys.sort_by((a, b) => a.1.compare(b.1))
  }
  keys.map(p => p.0)
}

///|
fn integer_primary(table : Table) -> Int32 {
  if table.without_rowid {
    return -1
  }
  let mut primary = -1
  for i, column in table.columns {
    if column.primary > 0 {
      if primary >= 0 {
        return -1
      }
      primary = i
    }
  }
  if primary >= 0 &&
    table.columns[primary].declared == "INTEGER" &&
    table.columns[primary].primary_desc != Some(true) {
    primary
  } else {
    -1
  }
}

///|
fn evaluation(
  store : Store,
  params : Array[Value],
  row : Environment,
) -> Evaluation {
  {
    store,
    params,
    row,
    group: None,
    position: 0,
    outer: if store.triggers.row.is_empty() {
      []
    } else {
      [store.triggers.row]
    },
    ctes: Map([]),
    window_values: Map([]),
    forbid_json_inputs: false,
    row_metadata: [],
    in_lists: [],
    in_selects: [],
    result_names: [],
    outer_scopes: [],
    depth: 0,
  }
}

///|
fn unique_keys(
  store : Store,
  table : Table,
) -> Array[Array[Int32]] raise SqlError {
  let keys = table.unique_keys.copy()
  for obj in store.objects {
    if obj.kind == "index" &&
      obj.unique &&
      identifier(obj.table) == identifier(table.name) {
      let fields = index_keys(table, obj)
      // A parent FK requires the table column's declared collation.
      if obj.index_predicate is None &&
        fields.all(f => {
          f.column >= 0 && f.collation == table.columns[f.column].collation
        }) {
        keys.push(fields.map(f => f.column))
      }
    }
  }
  keys
}

///|
fn table_unique_index(table : Table, key : Array[Int32]) -> UniqueIndex {
  let name = StringBuilder()
  name.write_string("\u{0}unique:")
  name.write_string(table.name)
  name.write_char(':')
  for i, column in key {
    if i > 0 {
      name.write_char(',')
    }
    name.write_string(column.to_string())
  }
  {
    name: name.to_string(),
    parts: key.map(column => {
      column,
      expression: Column("", table.columns[column].name),
      collation: table.columns[column].collation,
      descending: false,
    }),
    predicate: None,
  }
}

///|
/// A WITHOUT ROWID table's INTEGER PRIMARY KEY index is created after its
/// UNIQUE constraints, wherever the PRIMARY KEY appears.
fn primary_index_last(table : Table) -> Bool {
  let primary = primary_key(table)
  table.without_rowid &&
  primary.length() == 1 &&
  table.columns[primary[0]].declared == "INTEGER" &&
  table.columns[primary[0]].primary_desc != Some(true)
}

///|
/// Whether the PRIMARY KEY's place among the UNIQUE constraints is known
/// without reading the table SQL again.
fn unique_order_known(table : Table) -> Bool {
  let primary = primary_key(table)
  primary.is_empty() ||
  integer_primary(table) >= 0 ||
  primary_index_last(table) ||
  table.unique_keys.all(key => key == primary)
}

///|
/// -1 when the stored SQL cannot be read back; the guess is kept then.
fn table_primary_slot(table : Table) -> Int32 {
  // Count the UNIQUE constraints written before the first PRIMARY KEY at the
  // top level of the column list. This scans characters itself so that AOT
  // builds link neither the SQL lexer nor the parser. Quoted names, strings,
  // comments and parenthesized expressions are skipped. A column's own UNIQUE
  // before its PRIMARY KEY names the same key, so its place does not change
  // the deduplicated order. The parser keeps one key per definition however
  // many times UNIQUE is written in it, so each definition counts once.
  let cs = table.sql.to_array()
  let n = cs.length()
  let mut i = 0
  let mut depth = 0
  let mut uniques = 0
  let mut counted = false
  while i < n {
    let c = cs[i]
    if c == '\'' || c == '"' || c == '`' || c == '[' {
      let close = if c == '[' { ']' } else { c }
      i += 1
      while i < n && cs[i] != close {
        i += 1
      }
      i += 1
    } else if c == '-' && i + 1 < n && cs[i + 1] == '-' {
      while i < n && cs[i] != '\n' {
        i += 1
      }
    } else if c == '/' && i + 1 < n && cs[i + 1] == '*' {
      i += 2
      while i < n && !(cs[i] == '*' && i + 1 < n && cs[i + 1] == '/') {
        i += 1
      }
      i += 2
    } else if c == '(' {
      depth += 1
      i += 1
    } else if c == ')' {
      depth -= 1
      if depth <= 0 {
        break
      }
      i += 1
    } else if c == ',' {
      if depth == 1 {
        counted = false
      }
      i += 1
    } else if c.is_ascii_alphabetic() || c == '_' || c.to_int() >= 128 {
      let word = StringBuilder()
      while i < n &&
            (
              cs[i].is_ascii_alphabetic() ||
              cs[i].is_ascii_digit() ||
              cs[i] == '_' ||
              cs[i] == '$' ||
              cs[i].to_int() >= 128
            ) {
        word.write_char(cs[i])
        i += 1
      }
      if depth == 1 {
        match identifier(word.to_string()) {
          "unique" =>
            if !counted {
              uniques += 1
              counted = true
            }
          "primary" => return uniques
          _ => ()
        }
      }
    } else {
      i += 1
    }
  }
  -1
}

///|
/// The DESC of each PRIMARY KEY column, in key order, as SQLite's index for the
/// key has it. The parser keeps a column constraint's DESC in `primary_desc`
/// but drops a table constraint's (`PRIMARY KEY (a DESC, b)`), so that is read
/// back from the table SQL, scanning characters like `table_primary_slot`. A
/// repeated column keeps its first direction. A UNIQUE constraint on the same
/// columns, as declared, that is created first becomes the key's index, which
/// is ascending. A rowid alias has no index.
fn primary_directions(table : Table) -> Array[Bool] {
  let keys = primary_key(table)
  let directions = keys.map(i => table.columns[i].primary_desc == Some(true))
  // A catalog without `indexOrder` has no such key: each is a rowid alias.
  if CAP_QUERY_INDEX_ORDER &&
    !keys.is_empty() &&
    !directions.contains(true) &&
    integer_primary(table) < 0 {
    read_primary_directions(table, keys, directions)
  }
  guard CAP_QUERY_INDEX_ORDER && directions.contains(true) else {
    return directions
  }
  // The parser stores the PRIMARY KEY as declared after the UNIQUE constraints.
  let uniques = table.unique_keys.copy()
  guard uniques.pop() is Some(declared) else { return directions }
  // `PRIMARY KEY(a, a)` declares two terms, so its index is created in place.
  let first = if primary_index_last(table) && declared.length() == 1 {
    uniques.length()
  } else {
    table_primary_slot(table)
  }
  for i, key in uniques {
    if i < first && key == declared {
      return keys.map(_ => false)
    }
  }
  directions
}

///|
fn read_primary_directions(
  table : Table,
  keys : Array[Int32],
  directions : Array[Bool],
) -> Unit {
  let cs = table.sql.to_array()
  let n = cs.length()
  let seen = keys.map(_ => false)
  let mut i = 0
  let mut depth = 0
  // 0: before PRIMARY, 1: after PRIMARY, 2: after KEY, 3: at a key column,
  // 4: after a key column.
  let mut state = 0
  let mut column = -1
  let mut descending = false
  while i < n {
    let c = cs[i]
    let word = StringBuilder()
    let mut quoted = false
    if c == '\'' || c == '"' || c == '`' || c == '[' {
      let close = if c == '[' { ']' } else { c }
      i += 1
      while i < n {
        if cs[i] == close {
          // A doubled quote is one quote character of the name.
          guard close != ']' && i + 1 < n && cs[i + 1] == close else { break }
          i += 1
        }
        word.write_char(cs[i])
        i += 1
      }
      i += 1
      quoted = true
    } else if c == '-' && i + 1 < n && cs[i + 1] == '-' {
      while i < n && cs[i] != '\n' {
        i += 1
      }
      continue
    } else if c == '/' && i + 1 < n && cs[i + 1] == '*' {
      i += 2
      while i < n && !(cs[i] == '*' && i + 1 < n && cs[i + 1] == '/') {
        i += 1
      }
      i += 2
      continue
    } else if c == '(' || c == ')' || c == ',' {
      i += 1
      if state == 2 && c != '(' {
        return // A column constraint: its DESC is `primary_desc`.
      }
      if state == 4 && c != '(' && column >= 0 && !seen[column] {
        // A repeated column keeps its first direction.
        seen[column] = true
        directions[column] = descending
      }
      if c == '(' {
        depth += 1
        if state == 2 {
          state = 3
        }
      } else if state >= 3 {
        if c == ')' {
          return
        }
        state = 3
      } else if c == ')' {
        depth -= 1
        if depth <= 0 {
          return
        }
      }
      continue
    } else if c.is_ascii_alphabetic() || c == '_' || c.to_int() >= 128 {
      while i < n &&
            (
              cs[i].is_ascii_alphabetic() ||
              cs[i].is_ascii_digit() ||
              cs[i] == '_' ||
              cs[i] == '$' ||
              cs[i].to_int() >= 128
            ) {
        word.write_char(cs[i])
        i += 1
      }
    } else {
      i += 1
      continue
    }
    let name = identifier(word.to_string())
    match state {
      0 => if depth == 1 && !quoted && name == "primary" { state = 1 }
      1 => state = if !quoted && name == "key" { 2 } else { 0 }
      2 => return
      3 => {
        column = -1
        for k, key in keys {
          if identifier(table.columns[key].name) == name {
            column = k
          }
        }
        descending = false
        state = 4
      }
      _ =>
        if !quoted && (name == "desc" || name == "asc") {
          descending = name == "desc"
        }
    }
  }
}

///|
/// The fields of the PRIMARY KEY's index: a WITHOUT ROWID table's scan order.
fn primary_fields(table : Table) -> Array[IndexField] {
  let directions = primary_directions(table)
  primary_key(table).mapi((k, i) => {
    column: i,
    collation: table.columns[i].collation,
    descending: directions[k],
  })
}

///|
/// UNIQUE and PRIMARY KEY indexes in SQLite's check order: the INTEGER PRIMARY
/// KEY first, then each index newest first. A CREATE TABLE creates its
/// constraints in order of appearance, before any CREATE UNIQUE INDEX, and a
/// repeated key keeps its first place. The parser stores the PRIMARY KEY after
/// the UNIQUE constraints; `exact` reads its place back from the table SQL.
fn unique_indexes(
  store : Store,
  table : Table,
  exact~ : Bool = false,
) -> Array[UniqueIndex] raise SqlError {
  let keys = table.unique_keys.copy()
  let primary = primary_key(table)
  let mut rowid : Array[Int32]? = None
  if !primary.is_empty() && keys.last() == Some(primary) {
    ignore(keys.pop())
    if integer_primary(table) >= 0 {
      rowid = Some(primary)
    } else {
      let slot = if CAP_QUERY_INDEX_ORDER &&
        exact &&
        !primary_index_last(table) {
        table_primary_slot(table)
      } else {
        keys.length()
      }
      keys.insert(
        if slot < 0 || slot > keys.length() {
          keys.length()
        } else {
          slot
        },
        primary,
      )
    }
  }
  let declared : Array[Array[Int32]] = []
  for key in keys {
    if !declared.contains(key) && Some(key) != rowid {
      declared.push(key)
    }
  }
  let indexes = declared.map(key => table_unique_index(table, key))
  for obj in store.objects {
    if obj.kind == "index" &&
      obj.unique &&
      identifier(obj.table) == identifier(table.name) {
      indexes.push(object_index(obj, table))
    }
  }
  indexes.rev_in_place()
  if rowid is Some(key) {
    indexes.insert(0, table_unique_index(table, key))
  }
  indexes
}

///|
fn unique_conflict_in(
  store : Store,
  table : Table,
  indexes : Array[UniqueIndex],
  values : Array[Value],
  excluded : Int64?,
  skip : String?,
) -> (StoredRow, UniqueIndex)? raise SqlError {
  for index in indexes {
    if Some(index.name) != skip &&
      find_index_conflict(store, table, index, values, excluded) is Some(row) {
      return Some((row, index))
    }
  }
  None
}

///|
/// The first index, in SQLite's check order, whose key another row holds.
fn first_unique_conflict(
  store : Store,
  table : Table,
  values : Array[Value],
  excluded : Int64?,
  skip~ : String? = None,
) -> (StoredRow, UniqueIndex)? raise SqlError {
  let indexes = unique_indexes(store, table)
  guard unique_conflict_in(store, table, indexes, values, excluded, skip)
    is Some(found) else {
    return None
  }
  if unique_order_known(table) {
    Some(found)
  } else {
    unique_conflict_in(
      store,
      table,
      unique_indexes(store, table, exact=true),
      values,
      excluded,
      skip,
    )
  }
}

///|
/// Any row repeating a unique key, when which one does not matter.
fn conflict_row(
  store : Store,
  table : Table,
  values : Array[Value],
  excluded : Int64?,
) -> StoredRow? raise SqlError {
  unique_conflict_in(
    store,
    table,
    unique_indexes(store, table),
    values,
    excluded,
    None,
  ).map(found => found.0)
}

///|
/// A CHECK reads `row.id` as the rowid.
fn check_row(
  store : Store,
  table : Table,
  row : StoredRow,
  params : Array[Value],
) -> Unit raise SqlError {
  let values = row.values
  if FEATURE_STRICT && table.strict == Some(true) {
    check_strict_values(table, values)
  }
  for i, col in table.columns {
    if (
        col.not_null ||
        ((table.without_rowid || table.strict == Some(true)) && col.primary > 0)
      ) &&
      values[i] is Null {
      fail("NOT NULL constraint failed: " + table.name + "." + col.name)
    }
  }
  for obj in store.objects {
    if obj.kind == "index" &&
      matches_identifier(obj.table, identifier(table.name)) {
      ignore(index_values(store, table, object_index(obj, table), values))
    }
  }
  if CAP_QUERY_CHECK && !table.checks.is_empty() {
    let ctx = evaluation(store, params, row_environment(table, row, table.name))
    for i, check in table.checks {
      if !check_passes(check, ctx) {
        let name = check_constraint_name(table.sql, i).unwrap_or(table.name)
        fail("CHECK constraint failed: " + name)
      }
    }
  }
}

///|
/// Foreign key violations. For `PRAGMA foreign_key_check` (`check` is its
/// table, "" for every table) as `pragma.c` codes it: the tables of the schema
/// hash in order, each child row in scan order, and for a row its foreign keys
/// in list order (`fkid` 0, the last one declared, first). The parent is named
/// as REFERENCES wrote it, and a missing parent table fails every child key
/// without NULL. Without `check` only whether one exists matters: tables with
/// rows, and the deferred keys left out in a transaction when `immediate`.
/// The rows of `check`, or of every table for "", that `PRAGMA
/// foreign_key_check` reports: a key without NULL whose parent row is missing,
/// looked up as a write looks it up (`foreign_parent_found`).
fn foreign_key_errors(
  store : Store,
  check : String,
) -> Array[Environment] raise SqlError {
  if !FEATURE_FOREIGN_KEYS {
    return []
  }
  // Views and the schema table are in SQLite's table hash but have no key.
  let keyless = (name : String) => {
    has_name(["sqlite_master", "sqlite_schema"], name) ||
    store.objects.any(o => o.kind == "view" && same_name(o.name, name))
  }
  let tables = if check == "" {
    schema_hash_tables(store)
  } else if keyless(check) {
    []
  } else {
    [get_table(store, check)]
  }
  let errors : Array[Environment] = []
  for table in tables {
    let keys : Array[(Int64, ForeignKey, Array[Int32], Table?)] = []
    for k, fk in table.foreign_keys.rev() {
      let parent = match
        store.tables.search_by(t => same_name(t.name, fk.parent)) {
        Some(i) => Some(store.tables[i])
        // A view or schema table as parent.
        None if keyless(fk.parent) =>
          fail(foreign_mismatch(table.name, fk.parent))
        // A missing parent table fails the keys without NULL, as in SQLite,
        // whose writes to the child fail in `prepare_foreign_write` instead.
        None => None
      }
      if parent is Some(parent) {
        guard foreign_key_located(store, parent, fk) else {
          fail(foreign_mismatch(table.name, fk.parent))
        }
      }
      keys.push((k.to_int64(), fk, foreign_columns(fk), parent))
    }
    if keys.is_empty() {
      continue
    }
    for row in scan_rows(store, table) {
      for key in keys {
        let (fkid, fk, columns, parent) = key
        if columns.any(i => row.values[i] is Null) ||
          (
            parent is Some(p) &&
            foreign_parent_found(store, p, fk, row.values, None)
          ) {
          continue
        }
        errors.push([
          binding("table", Text(table.name)),
          binding(
            "rowid",
            if table.without_rowid {
              Null
            } else {
              Integer(row.id)
            },
          ),
          binding("parent", Text(fk.parent)),
          binding("fkid", Integer(fkid)),
        ])
      }
    }
  }
  errors
}

///|
/// A full scan in SQLite's order: rowid, or the PRIMARY KEY of a WITHOUT ROWID
/// table with its collations and DESC.
fn scan_rows(store : Store, table : Table) -> Array[StoredRow] {
  scan_order(store, table, table.rows.copy())
}

///|
/// Sorts `rows` of `table` into the order of a full scan (`scan_rows`), which
/// is the order SQLite writes the targets of UPDATE and DELETE in. Storage
/// keeps rows in insertion order, with a replaced row moved to the end.
fn scan_order(
  store : Store,
  table : Table,
  rows : Array[StoredRow],
) -> Array[StoredRow] {
  let compare = scan_compare(store, table)
  for i in 1..<rows.length() {
    if compare(rows[i - 1], rows[i]) > 0 {
      // Keys are unique, so an unstable sort gives the same order.
      rows.sort_by(compare)
      break
    }
  }
  rows
}

///|
fn scan_compare(
  store : Store,
  table : Table,
) -> (StoredRow, StoredRow) -> Int32 {
  if CAP_QUERY_INDEX_ORDER && table.without_rowid {
    let fields = primary_fields(table)
    (a, b) => compare_index_rows(store, fields, a, b)
  } else {
    (a, b) => a.id.compare(b.id)
  }
}

///|
/// Writes `rows` in their order. Rows out of scan order are written as stored,
/// which is faster than sorting them (reading and replacing rows out of storage
/// order costs more than the sort); the caller has made sure that nothing sees
/// the order and that no row's outcome depends on another's. Only the failure
/// is then left: SQLite reports the first row in scan order that fails, so when
/// a row fails, the rows not yet written that come before it in scan order are
/// written first. The statement is rolled back either way.
fn write_targets(
  store : Store,
  table : Table,
  rows : Array[StoredRow],
  write : (StoredRow) -> Unit raise SqlError,
) -> Unit raise SqlError {
  for i, row in rows {
    let failure : SqlError? = try {
      write(row)
      None
    } catch {
      error => Some(error)
    }
    guard failure is Some(error) else { continue }
    let compare = scan_compare(store, table)
    let before = rows[i + 1:].iter().filter(r => compare(r, row) < 0).to_array()
    for earlier in scan_order(store, table, before) {
      write(earlier)
    }
    raise error
  }
}

///|
fn updated_row(
  store : Store,
  table : Table,
  previous : StoredRow,
  setters : Array[(String, Expr)],
  extra : Environment,
  params : Array[Value],
  generated~ : Bool = true,
  in_lists~ : Array[InListFrame] = [],
  qualifier~ : String? = None,
) -> StoredRow raise SqlError {
  let values = previous.values.copy()
  let ctx = {
    ..evaluation(
      store,
      params,
      row_environment(table, previous, qualifier.unwrap_or(table.name)) + extra,
    ),
    in_lists,
  }
  let resolved = setters.map(p => (writable_column(table, p.0), p.1))
  for setter in surviving_setters(resolved, p => p.0) {
    let (i, expression) = setter
    values[i] = apply_affinity(
      evaluate(expression, ctx),
      column_affinity(table, table.columns[i]),
    )
  }
  let next = finish_updated_row(previous, values, integer_primary(table))
  if generated {
    generated_row(store, table, next)
  } else {
    next
  }
}

///|
/// The expressions of the assignments SQLite evaluates (`surviving_setters`),
/// which are the ones statement-once planning sees.
fn evaluated_setter_expressions(
  table : Table,
  setters : Array[(String, Expr)],
) -> Array[Expr] raise SqlError {
  surviving_setters(setters.map(p => (writable_column(table, p.0), p.1)), p => {
    p.0
  }).map(p => p.1)
}

///|
/// The assignments SQLite evaluates: a later assignment to the same column
/// replaces an earlier one, which is validated but never evaluated.
fn[T] surviving_setters(setters : Array[T], column : (T) -> Int32) -> Array[T] {
  let result = []
  for i, setter in setters {
    let target = column(setter)
    let mut replaced = false
    for j in (i + 1)..<setters.length() {
      if column(setters[j]) == target {
        replaced = true
        break
      }
    }
    if !replaced {
      result.push(setter)
    }
  }
  result
}

///|
fn finish_updated_row(
  previous : StoredRow,
  values : Array[Value],
  ipk : Int32,
) -> StoredRow raise SqlError {
  let id = if ipk >= 0 {
    guard values[ipk] is Integer(id) else {
      fail("datatype mismatch")
    }
    id
  } else {
    previous.id
  }
  { id, values, }
}

///|
fn check_updated_row(
  store : Store,
  table : Table,
  previous : StoredRow,
  next : StoredRow,
  params : Array[Value],
  policy~ : String? = None,
) -> Bool raise SqlError {
  let values = next.values
  check_row(store, table, next, params) catch {
    SqlError(message) =>
      if policy == Some("ignore") && ignorable_row_constraint(message) {
        return false
      } else {
        fail(message)
      }
    error => raise error
  }
  // SQLite checks the changed indexes in its order; REPLACE deletes in it too.
  let mut indexes = unique_indexes(store, table)
  // Whether `indexes` is in SQLite's order, read on the first conflict.
  let mut exact : Bool? = None
  let mut replaced = false
  let mut i = 0
  while i < indexes.length() {
    let index = indexes[i]
    let key = index.parts.map(f => f.column)
    if (
        index.predicate is Some(_) ||
        key.any(i => i < 0) ||
        key_changed(key, previous.values, values)
      ) &&
      find_index_conflict(store, table, index, values, Some(previous.id))
      is Some(duplicate) {
      if !exact.unwrap_or_else(() => unique_order_known(table)) {
        indexes = unique_indexes(store, table, exact=true)
        exact = Some(true)
        i = 0
        continue
      }
      exact = Some(true)
      if policy == Some("ignore") {
        return false
      }
      guard policy == Some("replace") &&
        delete_row(store, table, duplicate, 0, store.triggers.recursive) else {
        fail(unique_failure(table, index))
      }
      replaced = true
    }
    i += 1
  }
  // SQLite's recheck after REPLACE: a row that a trigger or foreign key
  // action wrote back fails the statement instead of being replaced again.
  if replaced {
    for index in indexes {
      if find_index_conflict(store, table, index, values, Some(previous.id))
        is Some(_) {
        fail(unique_failure(table, index))
      }
    }
  }
  true
}

///|
/// Unmodified keys cannot introduce a duplicate in a previously valid table.
fn key_changed(
  key : Array[Int32],
  before : Array[Value],
  after : Array[Value],
) -> Bool {
  key.any(i => before[i] != after[i])
}

///|
fn delete_row(
  store : Store,
  table : Table,
  row : StoredRow,
  depth : Int32,
  fire_events : Bool,
) -> Bool raise SqlError {
  guard remove_row(store, table, row, depth, fire_events) else { return false }
  after_delete_triggers(store, table, row, fire_events)
  true
}

///|
/// BEFORE triggers, the delete and its foreign key actions. False when a
/// BEFORE trigger skipped the row.
fn remove_row(
  store : Store,
  table : Table,
  row : StoredRow,
  depth : Int32,
  fire_events : Bool,
  drop~ : Bool = false,
) -> Bool raise SqlError {
  if FEATURE_FOREIGN_KEYS {
    guard depth <= 32 else { fail("foreign key cascade depth limit") }
  }
  if fire_events {
    prepare_trigger_event(store, table, "delete", [])
    if !run_triggers(store, table, "before", "delete", [], Some(row), None) {
      return false
    }
  }
  foreign_restrict(store, table, row, None, drop~)
  foreign_count(store, table, row, true, None, Some(row), drop~)
  remove_table_row(store, table, row)
  if store.foreign_keys {
    foreign_actions(store, table, row, None, depth, drop~)
  }
  true
}

///|
fn after_delete_triggers(
  store : Store,
  table : Table,
  row : StoredRow,
  fire_events : Bool,
) -> Unit raise SqlError {
  if fire_events {
    ignore(run_triggers(store, table, "after", "delete", [], Some(row), None))
  }
}

///|
/// SQLite's check that INSERT supplies one value for each target column.
fn insert_value_count(
  stmt : Insertion,
  columns : Int32,
  values : Int32,
) -> Unit raise SqlError {
  guard values == columns else {
    fail(
      if stmt.columns.is_empty() {
        "table \{stmt.table} has \{columns} columns but \{values} values were supplied"
      } else {
        "\{values} values for \{columns} columns"
      },
    )
  }
}

///|
/// A partial index is an UPSERT target only when the target's WHERE is the
/// index's WHERE (sqlite3ExprCompare in sqlite3UpsertAnalyzeTarget): column
/// names compare without case, the table's own qualifier is ignored, and the
/// two spellings of `=` and of `<>` are one operator.
fn upsert_target_key(e : Expr, table : Table) -> String {
  fn normalize(j : Json) -> Json {
    match j {
      Array([String("Column"), String(q), String(n)]) =>
        Json::array([
          Json::string("Column"),
          Json::string(
            if q == "" || matches_identifier(table.name, identifier(q)) {
              ""
            } else {
              identifier(q)
            },
          ),
          Json::string(identifier(n)),
        ])
      // SQLite reads `==` as `=` and `!=` as `<>`.
      Array([String("Binary"), String(op), left, right]) =>
        Json::array([
          Json::string("Binary"),
          Json::string(
            match op {
              "==" => "="
              "!=" => "<>"
              _ => op
            },
          ),
          normalize(left),
          normalize(right),
        ])
      Array(items) => Json::array(items.map(normalize))
      Object(fields) => {
        let out : Map[String, Json] = Map([])
        for k, v in fields {
          out[k] = normalize(v)
        }
        Json::object(out)
      }
      _ => j
    }
  }

  normalize(@json.to_json(e)).stringify()
}

///|
fn insert_rows(
  store : Store,
  stmt : Insertion,
  params : Array[Value],
) -> Array[Environment] raise SqlError {
  let prior_override = store.triggers.conflict_override
  let stmt = if prior_override is Some(conflict) {
    { ..stmt, conflict, }
  } else {
    stmt
  }
  if prior_override is None {
    store.triggers.conflict_override = stmt.conflict_override
  }
  defer {
    store.triggers.conflict_override = prior_override
  }
  guard stmt.values.all(row => row.length() == stmt.values[0].length()) else {
    fail("all VALUES must have the same number of terms")
  }
  let table = dml_table(store, stmt.table)
  // A table the statement's programs did not name reads its counter here.
  sequence_register(store, table)
  let columns = if stmt.columns.is_empty() {
    insert_columns(table)
  } else {
    stmt.columns.map(n => insertion_column(table, n, written=stmt.table))
  }
  guard columns.length() ==
    columns.filter(i => columns.filter(j => i == j).length() == 1).length() else {
    fail("duplicate INSERT column")
  }
  // SQLite takes the first matching index in its check order.
  let mut target : UniqueIndex? = None
  if CAP_QUERY_UPSERT && !stmt.target.is_empty() {
    let key = stmt.target.map(n => column_index(table, n))
    for index in unique_indexes(store, table) {
      if index.parts.map(f => f.column) == key &&
        (
          index.predicate is None ||
          (
            index.predicate is Some(required) &&
            stmt.target_predicate is Some(predicate) &&
            upsert_target_key(required, table) ==
            upsert_target_key(predicate, table)
          )
        ) {
        target = Some(index)
        break
      }
    }
    guard target is Some(_) else {
      fail(
        "ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint",
      )
    }
  }
  let result : Array[Environment] = []
  let empty_row = { id: 0L, values: Array::make(table.columns.length(), Null), }
  let template = row_environment(table, empty_row, table.name)
  let excluded = row_environment(table, empty_row, "excluded")
  for (name, e) in stmt.updates {
    ignore(writable_column(table, name))
    prepare_expression(
      e,
      evaluation(store, params, template + excluded),
      false,
      false,
    )
  }
  prepare_expression(
    stmt.predicate,
    evaluation(store, params, template + excluded),
    false,
    false,
  )
  prepare_returning(stmt.returning, evaluation(store, params, template))
  for expressions in stmt.values {
    if !expressions.is_empty() {
      insert_value_count(stmt, columns.length(), expressions.length())
    }
    for e in expressions {
      prepare_expression(e, evaluation(store, params, []), false, false)
    }
  }
  if CAP_QUERY_INSERT_SELECT && stmt.selection is Some(select) {
    insert_value_count(
      stmt,
      columns.length(),
      selection_template(select, evaluation(store, params, []))
      .filter(b => !b.hidden)
      .length(),
    )
  }
  // After the names and the number of values, as SQLite compiles the foreign
  // key checks and triggers.
  prepare_insert_checks(store, table, stmt)
  prepare_program_once(
    store,
    "i\u{0}\{table.name}\u{0}\{stmt.conflict}\u{0}" +
    stmt.updates.map(p => p.0).join("\u{0}"),
    () => prepare_insert_program(store, table, stmt, []),
  )
  let streamed = match stmt.selection {
    Some(select) if CAP_QUERY_INSERT_SELECT =>
      insert_select_streams(store, table, stmt, select)
    _ => false
  }
  // The SELECT runs after the statement is prepared, as in SQLite.
  let stmt = if CAP_QUERY_INSERT_SELECT &&
    stmt.selection is Some(select) &&
    !streamed {
    let rows = select_rows(store, select, params, 0)
    {
      ..stmt,
      selection: None,
      values: rows.map(row => {
        row.filter(b => !b.hidden).map(b => Literal(b.value))
      }),
    }
  } else {
    stmt
  }
  // SQLite fills a temporary table from VALUES before the first row is written
  // when INSERT triggers or RETURNING exist or a value reads the target table;
  // otherwise each row's values see the rows written before it.
  let mut staged : Array[Array[Value]]? = None
  if stmt.values.length() > 1 &&
    (
      !stmt.returning.is_empty() ||
      (
        FEATURE_TRIGGERS &&
        store.objects.any(o => {
          o.kind == "trigger" &&
          matches_identifier(o.table, identifier(table.name)) &&
          o.trigger is Some(t) &&
          t.event == "insert"
        })
      ) ||
      (
        CAP_EXPRESSION_SUBQUERY &&
        ({
          let memo = []
          stmt.values.any(row => {
            row.any(e => {
              expression_reads_table(store, e, Some(table.name), [], 0, memo)
            })
          })
        })
      )
    ) {
    let rows : Array[Array[Value]] = []
    for row in stmt.values {
      let values : Array[Value] = []
      for e in row {
        values.push(evaluate(e, evaluation(store, params, [])))
      }
      rows.push(values)
    }
    staged = Some(rows)
  }
  if CAP_EXPRESSION_SUBQUERY {
    store.triggers.frames = data_statement_frames(
      store,
      params,
      template + excluded,
      evaluated_setter_expressions(table, stmt.updates) + [stmt.predicate],
      stmt.returning.map(p => p.expression),
      table.name,
      in_cache_budget(),
    )
  }
  let ipk = integer_primary(table)
  let before_generated = FEATURE_TRIGGERS &&
    has_generated_columns(table) &&
    store.objects.any(o => {
      matches_identifier(o.table, identifier(table.name)) &&
      o.trigger is Some(t) &&
      t.timing == "before" &&
      t.event == "insert"
    })
  let supplied = Array::make(table.columns.length(), false)
  if streamed || (!stmt.values.is_empty() && !stmt.values[0].is_empty()) {
    for column in columns {
      if column >= 0 {
        supplied[column] = true
      } else if ipk >= 0 {
        supplied[ipk] = true
      }
    }
  }
  let defaults = table.columns.mapi((i, _) => i).filter(i => !supplied[i])
  // Each row is computed, checked and written before the next one.
  let staged = staged
  let target = target
  let single = FEATURE_FOREIGN_KEYS &&
    store.foreign_keys &&
    insert_write(store, table, stmt) is InsertRows(false)
  fn insert_one(r : Int32, expressions : Array[Expr]) -> Unit raise SqlError {
    let mut values : Array[Value] = Array::make(table.columns.length(), Null)
    for i in defaults {
      values[i] = column_default(store, table, table.columns[i], params)
    }
    let mut explicit_id : Value = Null
    for i, e in expressions {
      let value = match staged {
        Some(rows) => rows[r][i]
        None => evaluate(e, evaluation(store, params, []))
      }
      if columns[i] < 0 {
        explicit_id = value
        if ipk >= 0 {
          values[ipk] = explicit_id
        }
        continue
      }
      values[columns[i]] = apply_affinity(
        value,
        column_affinity(table, table.columns[columns[i]]),
      )
    }
    if ipk >= 0 {
      explicit_id = values[ipk]
    }
    let id = if !(explicit_id is Null) {
      let explicit_id = apply_affinity(explicit_id, "integer")
      guard explicit_id is Integer(n) else { fail("datatype mismatch") }
      n
    } else if ipk >= 0 && !(values[ipk] is Null) {
      guard values[ipk] is Integer(n) else {
        fail("datatype mismatch")
      }
      n
    } else {
      let maximum = maximum_rowid(store, table)
      guard maximum < 9223372036854775807L else {
        fail(
          if table.autoincrement {
            "database or disk is full"
          } else {
            "rowid allocation limit"
          },
        )
      }
      maximum + 1L
    }
    if ipk >= 0 {
      values[ipk] = Integer(id)
    }
    let proposed = generated_row(store, table, { id, values, })
    values = proposed.values
    let trigger_row = if before_generated &&
      explicit_id is Null &&
      !table.without_rowid {
      let before_values = values.copy()
      if ipk >= 0 {
        before_values[ipk] = Integer(-1L)
      }
      generated_row(store, table, { id: -1L, values: before_values, })
    } else {
      proposed
    }
    if !run_triggers(
        store,
        table,
        "before",
        "insert",
        [],
        None,
        Some(trigger_row),
      ) {
      return
    }
    let mut event = "insert"
    let mut before : StoredRow? = None
    let mut after = proposed
    table.sequence = table.sequence.max(id)
    if table.autoincrement {
      table.sequence_present = Some(true)
    }
    if stmt.conflict == "replace" {
      for i, c in table.columns {
        if c.not_null && values[i] is Null {
          values[i] = column_default(store, table, c, params)
        }
      }
      after = generated_row(store, table, { id, values, })
      values = after.values
    }
    check_row(store, table, { id, values, }, params) catch {
      SqlError(message) =>
        if stmt.conflict == "ignore" && ignorable_row_constraint(message) {
          return
        } else {
          fail(message)
        }
      error => raise error
    }
    // SQLite checks an ON CONFLICT target first, then the rowid, then the
    // other UNIQUE indexes in its order (an INTEGER PRIMARY KEY is the rowid).
    let upsert = CAP_QUERY_UPSERT &&
      (stmt.conflict == "nothing" || stmt.conflict == "update")
    let target_duplicate = if upsert && target is Some(index) {
      find_index_conflict(store, table, index, values, None)
    } else {
      None
    }
    let rowid_duplicate = if !table.without_rowid &&
      ipk < 0 &&
      !(explicit_id is Null) {
      candidate_rows(store, table, Some(id)).iter().next()
    } else {
      None
    }
    let duplicate : (StoredRow, String)? = if target_duplicate is Some(row) {
      Some((row, ""))
    } else if rowid_duplicate is Some(row) {
      Some((row, "UNIQUE constraint failed: " + table.name + ".rowid"))
    } else {
      first_unique_conflict(
        store,
        table,
        values,
        None,
        skip=if upsert { target.map(index => index.name) } else { None },
      ).map(found => (found.0, unique_failure(table, found.1)))
    }
    if duplicate is Some((previous, failure)) {
      if stmt.conflict == "ignore" {
        return
      }
      if upsert {
        guard target is None || target_duplicate is Some(_) else {
          fail(failure)
        }
        if stmt.conflict == "nothing" {
          return
        }
        let excluded = row_environment(table, { id, values, }, "excluded")
        if truth(
            evaluate(
              stmt.predicate,
              evaluation(
                store,
                params,
                row_environment(table, previous, table.name) + excluded,
              ),
            ),
          ) !=
          1 {
          return
        }
        let next = updated_row(
          store,
          table,
          previous,
          stmt.updates,
          excluded,
          params,
        )
        if !run_triggers(
            store,
            table,
            "before",
            "update",
            stmt.updates.map(p => p.0),
            Some(previous),
            Some(next),
          ) {
          return
        }
        if !check_updated_row(store, table, previous, next, params) {
          return
        }
        event = "update"
        before = Some(previous)
        after = next
        foreign_restrict(store, table, previous, Some(next))
        if store.foreign_keys &&
          update_write(store, table, stmt.updates.map(p => p.0))
          is UpdateColumns(changed) {
          foreign_count(store, table, previous, true, Some(changed), Some(previous))
          foreign_count(store, table, next, false, Some(changed), Some(previous))
        }
        replace_table_row(store, table, previous, next)
        foreign_actions(store, table, previous, Some(next), 0)
        if !stmt.returning.is_empty() {
          result.push(
            project(
              stmt.returning,
              evaluation(
                store,
                params,
                row_environment(table, next, table.name),
              ),
            ),
          )
        }
      } else if stmt.conflict == "replace" {
        // One REPLACE pass in check order, then SQLite's recheck: a delete
        // that a BEFORE trigger skipped, or a row that a trigger wrote back,
        // fails the statement instead of being replaced again.
        if rowid_duplicate is Some(row) {
          guard delete_row(store, table, row, 0, store.triggers.recursive) else {
            fail("UNIQUE constraint failed: " + table.name + ".rowid")
          }
        }
        if first_unique_conflict(store, table, values, None) is Some(_) {
          let order = unique_indexes(
            store,
            table,
            exact=!unique_order_known(table),
          )
          for index in order {
            if find_index_conflict(store, table, index, values, None)
              is Some(row) {
              guard delete_row(store, table, row, 0, store.triggers.recursive) else {
                fail(unique_failure(table, index))
              }
            }
          }
        }
        if !table.without_rowid &&
          ipk < 0 &&
          !(explicit_id is Null) &&
          candidate_rows(store, table, Some(id)).iter().next() is Some(_) {
          fail("UNIQUE constraint failed: " + table.name + ".rowid")
        }
        if first_unique_conflict(store, table, values, None) is Some((_, index)) {
          fail(unique_failure(table, index))
        }
        foreign_count(store, table, { id, values, }, false, None, None)
        append_table_row(store, table, { id, values, })
        store.last_rowid = id
        if !stmt.returning.is_empty() {
          result.push(
            project(
              stmt.returning,
              evaluation(
                store,
                params,
                row_environment(table, { id, values, }, table.name),
              ),
            ),
          )
        }
      } else {
        fail(failure)
      }
    } else {
      foreign_count(store, table, { id, values, }, false, None, None, single~)
      append_table_row(store, table, { id, values, })
      store.last_rowid = id
      if !stmt.returning.is_empty() {
        result.push(
          project(
            stmt.returning,
            evaluation(
              store,
              params,
              row_environment(table, { id, values, }, table.name),
            ),
          ),
        )
      }
    }
    store.changes += 1
    ignore(
      run_triggers(
        store,
        table,
        "after",
        event,
        stmt.updates.map(p => p.0),
        before,
        Some(after),
      ),
    )
    guard table.rows.length() <= 100000 else {
      fail("SQL table resource limit")
    }
  }

  store.changes = 0
  match stmt.selection {
    Some(select) if CAP_QUERY_INSERT_SELECT && streamed => {
      if CAP_FUNCTION_RANDOM && selection_random(store, select, 0) {
        check_random_selection(store, select, [], 0)
      }
      if CAP_EXPRESSION_SUBQUERY {
        let frames = store.triggers.frames
        store.triggers.frames = {
          ..frames,
          onces: frames.onces +
          insert_select_frames(store, params, select, table.name),
        }
      }
      ignore(
        select_relation_in(
          select,
          { ..evaluation(store, params, []), depth: 0, },
          false,
          each=Some(
            select_stream(row => {
              let values = row.filter(b => !b.hidden).map(b => Literal(b.value))
              insert_value_count(stmt, columns.length(), values.length())
              insert_one(-1, values)
            }),
          ),
        ),
      )
    }
    _ =>
      for r, expressions in stmt.values {
        insert_one(r, expressions)
      }
  }
  result
}

///|
/// `sqlite3Atoi`: the value of `sqlite3GetInt32`, 0 where it fails. An
/// optional sign and decimal digits, leading zeros skipped and anything after
/// them ignored, or unsigned hex of at most 8 digits below 0x80000000.
fn pragma_int32(text : String) -> Int32 {
  let z = @utf8.encode(text)
  let n = z.length()
  fn hex(i : Int32) -> Int32 {
    if i >= n {
      return -1
    }
    let c = z[i].to_int()
    if c >= 48 && c <= 57 {
      c - 48
    } else if c >= 97 && c <= 102 {
      c - 87
    } else if c >= 65 && c <= 70 {
      c - 55
    } else {
      -1
    }
  }

  let mut i = 0
  let mut negative = false
  if n > 0 && z[0] == b'-' {
    negative = true
    i = 1
  } else if n > 0 && z[0] == b'+' {
    i = 1
  } else if n > 2 &&
    z[0] == b'0' &&
    (z[1] == b'x' || z[1] == b'X') &&
    hex(2) >= 0 {
    i = 2
    while i < n && z[i] == b'0' {
      i += 1
    }
    let mut u = 0U
    let mut k = 0
    while k < 8 && hex(i + k) >= 0 {
      u = u * 16U + hex(i + k).reinterpret_as_uint()
      k += 1
    }
    return if (u & 0x80000000U) == 0U && hex(i + k) < 0 {
      u.reinterpret_as_int()
    } else {
      0
    }
  }
  guard i < n && z[i] >= b'0' && z[i] <= b'9' else { return 0 }
  while i < n && z[i] == b'0' {
    i += 1
  }
  let mut v = 0L
  let mut k = 0
  while k < 11 && i + k < n && z[i + k] >= b'0' && z[i + k] <= b'9' {
    v = v * 10L + (z[i + k].to_int() - 48).to_int64()
    k += 1
  }
  if k > 10 || v - (if negative { 1L } else { 0L }) > 2147483647L {
    return 0
  }
  (if negative { -v } else { v }).to_int()
}

///|
/// `sqlite3GetBoolean(z, 0)`: a leading digit gives the low byte of
/// `sqlite3Atoi`; otherwise on / yes / true, case-insensitively. Anything
/// else, FULL and EXTRA included, is off.
fn pragma_boolean(text : String) -> Bool {
  let z = @utf8.encode(text)
  if z.length() > 0 && z[0] >= b'0' && z[0] <= b'9' {
    return (pragma_int32(text) & 0xff) != 0
  }
  ["on", "yes", "true"].contains(identifier(text))
}

///|
fn execute_pragma(
  store : Store,
  name : String,
  table : String,
  value : Expr?,
  _params : Array[Value],
) -> Array[Environment] raise SqlError {
  validate_pragma_features(name)
  if FEATURE_SCHEMA_METADATA && pragma_features(name) != 0U {
    guard value is None else { fail("unsupported metadata PRAGMA assignment") }
    return index_metadata(store, name, table)
  }
  // The parser keeps the text of the value, which pragma.c reads.
  let value = match value {
    Some(Literal(Text(text))) => Some(text)
    Some(_) => fail("invalid PRAGMA value")
    None => None
  }
  if name == "recursive_triggers" {
    if value is Some(text) {
      store.triggers.recursive = pragma_boolean(text)
      return []
    }
    return [[binding(name, boolean(store.triggers.recursive))]]
  }
  if name == "user_version" {
    if value is Some(text) {
      store.user_version = pragma_int32(text)
      return []
    }
    return [[binding(name, Integer(store.user_version.to_int64()))]]
  }
  if name == "journal_mode" {
    // The journal of an in-memory database stays MEMORY whatever mode is
    // asked for, and the PRAGMA reports it (pager.c).
    return [[binding(name, Text("memory"))]]
  }
  if name == "encoding" {
    if value is Some(raw) {
      if store.cookie == 0 && store.tables.is_empty() {
        let normalized = identifier(raw).replace_all(old="-", new="")
        store.encoding = Some(
          match normalized {
            "utf8" => 1
            "utf16" | "utf16le" => 2
            "utf16be" => 3
            _ => fail("unsupported encoding: " + raw)
          },
        )
      }
      return []
    }
    return [
      [
        binding(
          name,
          Text(
            match store.encoding.unwrap_or(1) {
              1 => "UTF-8"
              2 => "UTF-16le"
              _ => "UTF-16be"
            },
          ),
        ),
      ],
    ]
  }
  if name == "table_info" || name == "table_xinfo" {
    let found = store.tables.filter(t => identifier(t.name) == identifier(table))
    if found.is_empty() {
      guard !["json_each", "json_tree"].contains(identifier(table)) else {
        fail("unsupported JSON table PRAGMA metadata")
      }
      return []
    }
    let infos = found[0].columns.mapi((i, col) => {
      let output = [
        binding("cid", Integer(i.to_int64())),
        binding("name", Text(col.name)),
        binding("type", Text(col.declared)),
        binding(
          "notnull",
          boolean(
            col.not_null ||
            (
              (
                found[0].without_rowid ||
                (
                  found[0].strict == Some(true) &&
                  integer_primary(found[0]) != i
                )
              ) &&
              col.primary > 0
            ),
          ),
        ),
        binding(
          "dflt_value",
          match col.default_source {
            Some("") => Null
            Some(source) => Text(source)
            None =>
              match store.declaration_sources.get(found[0].sql) {
                Some(sources) =>
                  if sources[i] == "" {
                    Null
                  } else {
                    Text(sources[i])
                  }
                None =>
                  fail(
                    "unsupported SQL: declaration metadata requires catalog rebuild",
                  )
              }
          },
        ),
        binding("pk", Integer(col.primary.to_int64())),
      ]
      if name == "table_xinfo" {
        output.push(
          binding(
            "hidden",
            Integer(
              if FEATURE_GENERATED_COLUMNS && generated_column(col) {
                2L
              } else {
                0L
              },
            ),
          ),
        )
      }
      output
    })
    return if name == "table_info" && has_generated_columns(found[0]) {
      infos
      .filter(row => {
        guard row[0].value is Integer(i) else { return false }
        !generated_column(found[0].columns[i.to_int()])
      })
      .mapi((i, row) => {
        row.mapi((j, b) => {
          if j == 0 {
            { ..b, value: Integer(i.to_int64()), }
          } else {
            b
          }
        })
      })
    } else {
      infos
    }
  }
  if name == "foreign_key_list" {
    let found = store.tables.filter(t => identifier(t.name) == identifier(table))
    if found.is_empty() {
      return []
    }
    let t = found[0]
    let rows : Array[Environment] = []
    for i = t.foreign_keys.length() - 1; i >= 0; i = i - 1 {
      let fk = t.foreign_keys[i]
      let columns = foreign_columns(fk)
      let targets = fk.targets.unwrap_or(
        if fk.target == "" {
          []
        } else {
          [fk.target]
        },
      )
      for seq, column in columns {
        rows.push([
          binding("id", Integer((t.foreign_keys.length() - 1 - i).to_int64())),
          binding("seq", Integer(seq.to_int64())),
          binding("table", Text(fk.parent)),
          binding("from", Text(t.columns[column].name)),
          binding(
            "to",
            if targets.is_empty() {
              Null
            } else {
              Text(targets[seq])
            },
          ),
          binding("on_update", Text(foreign_action(fk, true).to_upper())),
          binding("on_delete", Text(foreign_action(fk, false).to_upper())),
          binding("match", Text("NONE")),
        ])
      }
    }
    return rows
  }
  if name == "foreign_key_check" {
    return foreign_key_errors(store, table)
  }
  if name == "schema_version" {
    guard value is None else { fail("schema_version is read only") }
    return [[binding(name, Integer(store.cookie.to_int64()))]]
  }
  if name == "quick_check" || name == "integrity_check" {
    fail(
      "unsupported PRAGMA: " + name + " requires a complete integrity checker",
    )
  }
  if name == "foreign_keys" || name == "defer_foreign_keys" {
    if value is Some(text) {
      let on = pragma_boolean(text)
      if name == "foreign_keys" {
        if store.transactions.frames.is_empty() {
          store.foreign_keys = on
        }
      } else {
        store.deferred = on
        // Turning it off forgets the violations it deferred and those of the
        // deferred keys (`sqlite3Pragma`).
        if !on {
          foreign_reset_deferred(store)
        }
      }
      return []
    }
    return [
      [
        binding(
          name,
          boolean(
            if name == "foreign_keys" {
              store.foreign_keys
            } else {
              store.deferred
            },
          ),
        ),
      ],
    ]
  }
  fail("unsupported PRAGMA: " + name)
}

///|
fn schema_name_available(
  store : Store,
  kind : String,
  name : String,
  optional : Bool,
  sql~ : String = "",
) -> Bool raise SqlError {
  guard !identifier(name).has_prefix("sqlite_") else {
    fail("object name reserved for internal use: " + name)
  }
  let key = schema_name_key(kind, name)
  let mut existing = ""
  if kind != "trigger" &&
    store.tables.any(t => identifier(t.name) == identifier(name)) {
    existing = "table"
  }
  for object in store.objects {
    if schema_name_key(object.kind, object.name) == key {
      existing = object.kind
      break
    }
  }
  if existing == "" {
    return true
  }
  let same_kind = existing == kind ||
    (["table", "view"].contains(kind) && ["table", "view"].contains(existing))
  guard optional && same_kind else {
    fail(schema_exists_message(kind, existing, name, sql))
  }
  false
}

///|
fn execute_statement(
  store : Store,
  stmt : ParsedStatement,
  params : Array[Value],
) -> Array[Environment] raise SqlError {
  let schema = stmt
    is (CreateTable(_, _)
    | CreateTableAs(_, _, _)
    | CreateObject(_, _)
    | Drop(_, _, _)
    | AddColumn(_, _)
    | RenameColumn(_, _, _, _, _)
    | RenameTable(_, _)
    | DropColumn(_, _, _))
  if FEATURE_FOREIGN_KEYS && schema {
    // The hash as it was before this statement changed the schema.
    ignore(store_schema_hash(store))
  }
  let objects = store.tables.length() + store.objects.length()
  let result : Array[Environment] = match stmt {
    Transaction(op, name) => return execute_transaction(store, op, name)
    Select(select) => return select_rows(store, select, params, 0)
    Pragma(name, table, value) =>
      return execute_pragma(store, name, table, value, params)
    CreateTableAs(name, select, optional) => {
      if schema_name_available(store, "table", name, optional) {
        store.tables.push(create_table_as(store, name, select, params))
        schema_changed(store)
      }
      []
    }
    RefusedTable(name, optional, sql, message) => {
      if schema_name_available(store, "table", name, optional, sql~) {
        fail(message)
      }
      []
    }
    CreateTable(table, optional) => {
      if schema_name_available(
          store,
          "table",
          table.name,
          optional,
          sql=table.sql,
        ) {
        validate_table_features(table)
        validate_generated_table(store, table)
        // Resolve every constraint expression before installing the table.
        let template = row_environment(
          table,
          { id: 0L, values: Array::make(table.columns.length(), Null), },
          table.name,
        )
        for e in table.checks {
          guard !has_parameter(e) && !has_subquery(e) else {
            fail("parameters prohibited in CHECK constraints")
          }
          prepare_expression(
            e,
            evaluation(store, params, template),
            false,
            false,
          )
        }
        for c in table.columns {
          prepare_default(store, c)
        }
        store.tables.push(table)
        sequence_created(store, table)
        schema_changed(store)
      }
      []
    }
    CreateObject(object, optional) => {
      // SQLite refuses an index on a system table before it checks the name,
      // and a trigger on one after.
      let system = match sequence_lookup(store, object.table) {
        Some(t) if identifier(t.name).has_prefix("sqlite_") => Some(t.name)
        _ => None
      }
      // `sqlite3SrcListLookup` of the target, fixed to the main schema.
      let view = store.objects.any(o => {
        o.kind == "view" && identifier(o.name) == identifier(object.table)
      })
      if object.kind == "index" || object.kind == "trigger" {
        guard view || sequence_lookup(store, object.table) is Some(_) else {
          fail("no such table: main." + object.table)
        }
      }
      if object.kind == "index" && system is Some(name) {
        fail("table \{name} may not be indexed")
      }
      if object.kind == "index" && view {
        fail("views may not be indexed")
      }
      if schema_name_available(
          store,
          object.kind,
          object.name,
          optional,
          sql=object.sql,
        ) {
        if object.kind == "index" {
          let table = get_table(store, object.table)
          validate_index_definition(store, table, object)
          for row in table.rows {
            ignore(
              index_values(
                store,
                table,
                object_index(object, table),
                row.values,
              ),
            )
          }
          store.objects.push(object)
          if object.unique {
            // Only the new index can be violated; SQLite names it.
            let index = object_index(object, table)
            for row in table.rows {
              guard find_index_conflict(
                  store,
                  table,
                  index,
                  row.values,
                  Some(row.id),
                )
                is None else {
                fail(unique_failure(table, index))
              }
            }
          }
        } else if object.kind == "trigger" {
          guard system is None else {
            fail("cannot create trigger on system table")
          }
          // `sqlite3BeginTrigger`: INSTEAD OF only, and only, on a view.
          let timing = match object.trigger {
            Some(t) => t.timing
            None => ""
          }
          if view && timing != "instead" {
            fail(
              "cannot create \{timing.to_upper()} trigger on view: " +
              object.table,
            )
          }
          guard view || timing != "instead" else {
            fail("cannot create INSTEAD OF trigger on table: " + object.table)
          }
          guard !view else { fail("unsupported INSTEAD OF trigger") }
          let table = get_table(store, object.table)
          validate_trigger_metadata(table, object)
          store.objects.push(object)
        } else {
          store.objects.push(object)
        }
        schema_changed(store)
      }
      []
    }
    Drop(kind, name, optional) => {
      if ["table", "view"].contains(kind) &&
        sequence_lookup(store, name) is Some(table) &&
        is_sequence_table(table) {
        fail("table \{table.name} may not be dropped")
      }
      // `sqlite3DropTable` names the object as the schema stores it.
      if kind == "table" {
        for o in store.objects {
          if o.kind == "view" && identifier(o.name) == identifier(name) {
            fail("use DROP VIEW to delete view " + o.name)
          }
        }
      } else if kind == "view" {
        for t in store.tables {
          if identifier(t.name) == identifier(name) {
            fail("use DROP TABLE to delete table " + t.name)
          }
        }
      }
      if kind == "table" {
        let tables = store.tables.filter(t => {
          identifier(t.name) == identifier(name)
        })
        guard !tables.is_empty() || optional else {
          fail("no such table: " + name)
        }
        if !tables.is_empty() {
          store.transactions.foreign_statement = 0
          sequence_drop_begin(store, tables[0])
          foreign_drop_table(store, tables[0])
          sequence_end(store)
          sequence_dropped(store, tables[0])
          let remaining = store.tables.filter(t => {
            identifier(t.name) != identifier(name)
          })
          store.tables.clear()
          for t in remaining {
            store.tables.push(t)
          }
          let objects = store.objects.filter(o => {
            identifier(o.table) != identifier(name) || o.kind == "view"
          })
          store.objects.clear()
          for o in objects {
            store.objects.push(o)
          }
          schema_changed(store)
          foreign_statement_end(store)
        }
      } else {
        let objects = store.objects.filter(o => {
          !(identifier(o.name) == identifier(name) && o.kind == kind)
        })
        guard objects.length() != store.objects.length() || optional else {
          fail("no such " + kind + ": " + name)
        }
        if objects.length() != store.objects.length() {
          store.objects.clear()
          for o in objects {
            store.objects.push(o)
          }
          schema_changed(store)
        }
      }
      []
    }
    Insert(insertion) =>
      return execute_data_statement(store, PreparedInsert(insertion), params)
    Update(name, setters, predicate, returning) =>
      return execute_data_statement(
        store,
        PreparedUpdate(name, setters, predicate, returning),
        params,
      )
    Delete(name, predicate, returning) =>
      return execute_data_statement(
        store,
        PreparedDelete(name, predicate, returning),
        params,
      )
    AddColumn(_, _)
    | RenameColumn(_, _, _, _, _)
    | RenameTable(_, _)
    | DropColumn(_, _, _) => {
      execute_alter(store, stmt, params)
      []
    }
  }
  let reload = stmt
    is (AddColumn(_, _)
    | RenameColumn(_, _, _, _, _)
    | RenameTable(_, _)
    | DropColumn(_, _, _))
  // CREATE ... IF NOT EXISTS and DROP ... IF EXISTS may change nothing, which
  // leaves `DBFLAG_SchemaChange` unset in a transaction.
  if schema &&
    (reload || objects != store.tables.length() + store.objects.length()) {
    schema_hash_update(
      store,
      reload~,
      renamed=if stmt is RenameTable(from, to) {
        Some((from.name, to))
      } else {
        None
      },
    )
  }
  result
}

///|
/// Every statement is atomic, including failures halfway through a multi-row write.
fn database_exec_inner(
  db : Database,
  sql : String,
  bindings : String,
  read_only : Bool,
  positional : Bool,
  prepared~ : SqlPrepared? = None,
) -> String {
  let mut backup : Store? = None
  let mut tracks_changes = false
  try {
    let (stmt, count) = match prepared {
      Some(query) => {
        if query.error is Some(message) {
          fail(message)
        }
        guard query.statement is Some(statement) else {
          fail("invalid SQL plan")
        }
        (statement, query.parameters)
      }
      None => {
        let parser = lex(sql)
        parser.deferring = true
        let statement = parse_statement(parser)
        (statement, parser.parameter)
      }
    }
    tracks_changes = stmt is Insert(_) ||
      stmt is Update(_, _, _, _) ||
      stmt is Delete(_, _, _)
    let params_json : Array[Json] = @json.from_json(@json.parse(bindings))
    let params = params_json.map(json_value) catch {
      _ => fail("invalid SQL bindings")
    }
    // SQLite refuses the definition while it prepares.
    guard count == params.length() || stmt is RefusedTable(_, _, _, _) else {
      fail("SQL binding count mismatch")
    }
    let read = match stmt {
      Select(_) | Pragma(_, _, None) => true
      _ => false
    }
    guard !read_only || read else {
      fail("query() accepts read-only statements")
    }
    if !read {
      backup = Some(copy_store(db.store))
    }
    let cookie = db.store.cookie
    let rows = match prepared {
      Some(query) => prepared_sql_rows(query, params)
      None => execute_statement(db.store, stmt, params)
    }
    if !read {
      db.serial += 1
      if db.store.cookie != cookie {
        db.schema_epoch += 1L
      }
    }
    if positional {
      positional_result_json(rows, read)
    } else {
      ({ "rows": result_json(rows), "readonly": read } : Json).stringify()
    }
  } catch {
    e => {
      if backup is Some(previous) {
        if tracks_changes {
          previous.last_rowid = db.store.last_rowid
        }
        schema_hash_failed(previous, db.store)
        db.store = previous
        if tracks_changes {
          db.store.triggers.failed_statement = true
        }
      }
      public_error_json(e).stringify()
    }
  }
}

///|
pub fn database_exec(
  db : Database,
  sql : String,
  bindings : String,
  read_only : Bool,
) -> String {
  database_exec_inner(db, sql, bindings, read_only, false)
}

///|
/// SQL result columns retain ordinal position even when names are duplicated.
pub fn database_query_values(
  db : Database,
  sql : String,
  bindings : String,
) -> String {
  database_exec_inner(db, sql, bindings, true, true)
}

///|
/// Mutable execution with ordinal result columns, including DML RETURNING.
pub fn database_exec_values(
  db : Database,
  sql : String,
  bindings : String,
) -> String {
  database_exec_inner(db, sql, bindings, false, true)
}

///|
/// SQLite OR IGNORE covers row constraints, but never datatype violations or
/// evaluation errors (including an index expression or an explicit RAISE).
fn ignorable_row_constraint(message : String) -> Bool {
  message.has_prefix("NOT NULL constraint failed") ||
  message.has_prefix("CHECK constraint failed") ||
  message.has_prefix("UNIQUE constraint failed")
}
