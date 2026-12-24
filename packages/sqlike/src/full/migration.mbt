///|
/// What ALTER TABLE names: a table, a view, or a system table.
priv enum AlterSubject {
  Ordinary(Table)
  View(String)
  System(String)
}

///|
/// The schema table, and `sqlite_sequence` once an AUTOINCREMENT table has
/// made it.
fn system_table_name(store : Store, key : String) -> String? {
  if key == "sqlite_master" || key == "sqlite_schema" {
    Some("sqlite_master")
  } else if key == "sqlite_sequence" && sequence_table(store) is Some(_) {
    Some("sqlite_sequence")
  } else {
    None
  }
}

///|
/// The temp schema's own table, which SQLike has no other part of: a bare
/// `sqlite_temp_master`, or under `temp` also `sqlite_master`.
fn temp_schema_table(key : String, temp : Bool) -> Bool {
  key == "sqlite_temp_master" ||
  key == "sqlite_temp_schema" ||
  (temp && (key == "sqlite_master" || key == "sqlite_schema"))
}

///|
/// `sqlite3LocateTableItem` for ALTER TABLE: no schema, `main`, or `temp`,
/// which holds only its schema table.
fn alter_locate(
  store : Store,
  target : AlterTarget,
) -> AlterSubject raise SqlError {
  let written = if target.schema == "" {
    target.name
  } else {
    target.schema + "." + target.name
  }
  let schema = identifier(target.schema)
  guard schema == "" || schema == "main" || schema == "temp" else {
    fail("no such table: " + written)
  }
  let key = identifier(target.name)
  if schema != "main" && temp_schema_table(key, schema == "temp") {
    return System("sqlite_temp_master")
  }
  guard schema != "temp" else { fail("no such table: " + written) }
  if system_table_name(store, key) is Some(name) {
    return System(name)
  }
  for table in store.tables {
    if identifier(table.name) == key {
      return Ordinary(table)
    }
  }
  for o in store.objects {
    if o.kind == "view" && identifier(o.name) == key {
      return View(o.name)
    }
  }
  fail("no such table: " + written)
}

///|
/// `isAlterableTable` and `isRealTable`.
fn alter_real_table(
  subject : AlterSubject,
  action : String,
) -> Table raise SqlError {
  match subject {
    Ordinary(table) => table
    System(name) => fail("table " + name + " may not be altered")
    View(name) => fail("cannot " + action + " view \"" + name + "\"")
  }
}

///|
/// The column an ALTER TABLE names; SQLite quotes the name as written.
fn alter_column(
  table : Table,
  written : String,
  name : String,
) -> Int32 raise SqlError {
  let key = identifier(name)
  match table.columns.search_by(c => identifier(c.name) == key) {
    Some(i) => i
    None => fail("no such column: \"" + written + "\"")
  }
}

///|
/// A schema object's error during ALTER TABLE, as `renameColumnParseError`
/// and `sqlite3InitCallback` word it. A view or trigger resolves its tables
/// in `main`.
fn alter_error(
  kind : String,
  name : String,
  when : String,
  message : String,
) -> String {
  let prefix = "no such table: "
  let cause = if message.has_prefix(prefix) &&
    !message.contains(".") &&
    (kind == "view" || kind == "trigger") {
    "no such table: main." +
    @utf8.decode_lossy(@utf8.encode(message)[prefix.length():].to_owned())
  } else {
    message
  }
  "error in " +
  kind +
  " " +
  name +
  (if when == "" { "" } else { " after " + when }) +
  ": " +
  cause
}

///|
fn[T] alter_guard(
  kind : String,
  name : String,
  when : String,
  f : () -> T raise SqlError,
) -> T raise SqlError {
  f() catch {
    SqlError(message) => fail(alter_error(kind, name, when, message))
    e => raise e
  }
}

///|
/// `renameResolveTrigger` resolves a body UPDATE against its table without
/// the alias, so a name qualified by the alias fails, SET before WHERE.
fn alter_update_aliases(o : SchemaObject) -> Unit raise SqlError {
  guard o.trigger is Some(t) else { return }
  fn check(e : Expr, named : String) -> Unit raise SqlError {
    match e {
      Column(q, n) if q != "" && identifier(q) == identifier(named) =>
        fail("no such column: " + q + "." + n)
      Unary(_, a) | Cast(a, _) | Collate(a, _) => check(a, named)
      Binary(_, a, b) => {
        check(a, named)
        check(b, named)
      }
      Call(_, args) =>
        for a in args {
          check(a, named)
        }
      Between(a, b, c) => {
        check(a, named)
        check(b, named)
        check(c, named)
      }
      Case(base, arms, other) => {
        if base is Some(b) {
          check(b, named)
        }
        for arm in arms {
          check(arm.0, named)
          check(arm.1, named)
        }
        check(other, named)
      }
      InSelect(a, _) => check(a, named)
      _ => ()
    }
  }

  for statement in t.body {
    if statement
      is PreparedUpdate(
        name,
        setters,
        Call("$update-from", [Literal(Text(named)), ScalarSelect(source)]),
        _,
      ) &&
      named != name {
      for pair in setters {
        check(pair.1, named)
      }
      check(source.predicate, named)
    }
  }
}

///|
/// `renameTestSchema`: every view and trigger must still resolve.
fn alter_test(store : Store, when : String) -> Unit raise SqlError {
  for o in store.objects {
    if o.kind == "view" {
      alter_guard("view", o.name, when, () => {
        let selection = match o.selection {
          Some(s) => s
          None =>
            match parse_statement(lex(o.sql)) {
              CreateObject({ selection: Some(s), .. }, _) => s
              _ => fail("invalid view definition")
            }
        }
        ignore(selection_template(selection, evaluation(store, [], [])))
      })
    } else if o.kind == "trigger" {
      alter_guard("trigger", o.name, when, () => {
        alter_update_aliases(o)
        prepare_trigger(store, get_table(store, o.table), o)
      })
    }
  }
}

///|
/// One FROM item, DML target, new/old or excluded, as ALTER TABLE resolves
/// names in it: its qualifier as parsed, the table it reads ("" for a view,
/// CTE or subquery) and its column names.
priv struct RenameSource {
  qualifier : String
  table : String
  columns : Array[String]
  // SQLite renames a qualifier only where it is the table's own name.
  aliased : Bool
  // new, old and excluded match only a qualified name.
  pseudo : Bool
  rowid : Bool
}

///|
/// The sources of one SELECT, the CTEs it sees, and the enclosing query.
priv struct RenameScope {
  sources : Array[RenameSource]
  ctes : Array[(String, Array[String])]
  outer : RenameScope?
}

///|
/// The tokens that name the altered table, or for RENAME COLUMN its column,
/// found as SQLite's rename walkers find them: by resolving each name.
priv struct Rename {
  store : Store
  table : String
  // "" for RENAME TO.
  column : String
  // The column is the INTEGER PRIMARY KEY, which a rowid name also reads.
  rowid : Bool
  hits : Array[Int32]
  mut depth : Int32
}

///|
fn Rename::hit(self : Rename, word : String) -> Unit {
  if trace_split(word) is Some((_, i)) && !self.hits.contains(i) {
    self.hits.push(i)
  }
}

///|
fn Rename::column_name(self : Rename, name : String) -> Unit {
  if self.column != "" && identifier(name) == self.column {
    self.hit(name)
  }
}

///|
fn rename_base(qualifier : String, table : Table) -> RenameSource {
  {
    qualifier,
    table: identifier(table.name),
    columns: table.columns.map(c => identifier(c.name)),
    aliased: false,
    pseudo: false,
    rowid: !table.without_rowid,
  }
}

///|
fn Rename::target(self : Rename, name : String) -> RenameSource {
  let key = identifier(name)
  match self.store.tables.search_by(t => identifier(t.name) == key) {
    Some(i) => rename_base(name, self.store.tables[i])
    None =>
      {
        qualifier: name,
        table: "",
        columns: [],
        aliased: false,
        pseudo: false,
        rowid: false,
      }
  }
}

///|
fn rename_rowid_name(name : String) -> Bool {
  name == "rowid" || name == "oid" || name == "_rowid_"
}

///|
/// `lookupName`, far enough to say which source a name reads: the innermost
/// query first, a column before a rowid name.
fn rename_lookup(
  scope : RenameScope,
  qualifier : String,
  name : String,
) -> (RenameSource, Bool)? {
  let q = identifier(qualifier)
  let mut level : RenameScope? = Some(scope)
  while level is Some(s) {
    let mut rowid : RenameSource? = None
    for source in s.sources {
      if q == "" && source.pseudo {
        continue
      }
      if q != "" && identifier(source.qualifier) != q {
        continue
      }
      if source.columns.contains(name) {
        return Some((source, false))
      }
      if rowid is None && source.rowid && rename_rowid_name(name) {
        rowid = Some(source)
      }
    }
    if rowid is Some(source) {
      return Some((source, true))
    }
    level = s.outer
  }
  None
}

///|
fn Rename::column_ref(
  self : Rename,
  scope : RenameScope,
  qualifier : String,
  name : String,
) -> Unit {
  guard rename_lookup(scope, qualifier, identifier(name))
    is Some((source, rowid)) &&
    source.table == self.table else {
    return
  }
  if self.column == "" {
    if qualifier != "" && !source.aliased {
      self.hit(qualifier)
    }
  } else if rowid {
    if self.rowid {
      self.hit(name)
    }
  } else if identifier(name) == self.column {
    self.hit(name)
  }
}

///|
fn Rename::star(self : Rename, scope : RenameScope, qualifier : String) -> Unit {
  guard self.column == "" && qualifier != "" else { return }
  let key = identifier(qualifier)
  let mut level : RenameScope? = Some(scope)
  while level is Some(s) {
    match s.sources.search_by(source => identifier(source.qualifier) == key) {
      Some(i) => {
        let source = s.sources[i]
        if source.table == self.table && !source.aliased {
          self.hit(qualifier)
        }
        return
      }
      None => level = s.outer
    }
  }
}

///|
fn Rename::expr(self : Rename, e : Expr, scope : RenameScope) -> Unit {
  match e {
    Column(q, n) => self.column_ref(scope, q, n)
    Star(q) => self.star(scope, q)
    Unary(_, a) | Cast(a, _) | Collate(a, _) => self.expr(a, scope)
    Binary(_, a, b) => {
      self.expr(a, scope)
      self.expr(b, scope)
    }
    Call(_, args) =>
      for a in args {
        self.expr(a, scope)
      }
    Between(a, b, c) => {
      self.expr(a, scope)
      self.expr(b, scope)
      self.expr(c, scope)
    }
    Case(base, arms, other) => {
      if base is Some(b) {
        self.expr(b, scope)
      }
      for arm in arms {
        self.expr(arm.0, scope)
        self.expr(arm.1, scope)
      }
      self.expr(other, scope)
    }
    RowNumber(orders) =>
      for o in orders {
        self.expr(o.expression, scope)
      }
    Window(_, args, parts, orders, _) => {
      for a in args {
        self.expr(a, scope)
      }
      for a in parts {
        self.expr(a, scope)
      }
      for o in orders {
        self.expr(o.expression, scope)
      }
    }
    InSelect(a, s) => {
      self.expr(a, scope)
      self.select(s, Some(scope))
    }
    ScalarSelect(s) | Exists(s) => self.select(s, Some(scope))
    _ => ()
  }
}

///|
fn rename_derived(name : String) -> Bool {
  name.has_prefix("\u{0}derived:")
}

///|
/// The columns a FROM item gives: a subquery's, a table-valued function's, a
/// CTE's, a view's or a table's.
fn Rename::source(
  self : Rename,
  s : Selection,
  source : Source,
  scope : RenameScope,
) -> RenameSource {
  let name = identifier(source.name)
  let aliased = source.qualifier != source.name
  let other = (columns : Array[String]) => {
    (
      {
        qualifier: source.qualifier,
        table: "",
        columns,
        aliased,
        pseudo: false,
        rowid: false,
      } : RenameSource)
  }
  if rename_derived(name) {
    match s.ctes.search_by(c => c.0 == source.name) {
      Some(i) =>
        other(
          self.columns(
            s.ctes[i].1,
            Some({ sources: [], ctes: scope.ctes, outer: scope.outer, }),
          ),
        )
      None => other([])
    }
  } else if name.has_prefix("\u{0}json:") {
    other([
      "key", "value", "type", "atom", "id", "parent", "fullkey", "path", "json",
      "root",
    ])
  } else if scope.ctes.search_by(c => c.0 == name) is Some(i) {
    other(scope.ctes[i].1)
  } else if self.store.objects.search_by(o => {
      o.kind == "view" && identifier(o.name) == name
    })
    is Some(i) {
    other(
      match self.store.objects[i].selection {
        Some(view) => self.columns(view, None)
        None => []
      },
    )
  } else if self.store.tables.search_by(t => identifier(t.name) == name)
    is Some(i) {
    { ..rename_base(source.qualifier, self.store.tables[i]), aliased, }
  } else {
    other([])
  }
}

///|
fn Rename::scope(
  self : Rename,
  s : Selection,
  outer : RenameScope?,
) -> RenameScope {
  let visible = match outer {
    Some(o) => o.ctes
    None => []
  }
  let ctes : Array[(String, Array[String])] = []
  let names = s.cte_names.unwrap_or([])
  for c in s.ctes {
    if rename_derived(c.0) {
      continue
    }
    let key = identifier(c.0)
    let columns = match names.search_by(n => identifier(n.0) == key) {
      Some(i) => names[i].1.map(identifier)
      None =>
        self.columns(c.1, Some({ sources: [], ctes: ctes + visible, outer, }))
    }
    ctes.push((key, columns))
  }
  ctes.append(visible)
  let level : RenameScope = { sources: [], ctes, outer, }
  for source in s.sources {
    level.sources.push(self.source(s, source, level))
  }
  level
}

///|
/// A query's result column names.
fn Rename::columns(
  self : Rename,
  s : Selection,
  outer : RenameScope?,
) -> Array[String] {
  guard self.depth < 64 else { return [] }
  self.depth += 1
  let scope = self.scope(s, outer)
  self.depth -= 1
  let out : Array[String] = []
  for p in s.projections {
    match p.expression {
      Star(q) =>
        for source in scope.sources {
          if q == "" || identifier(source.qualifier) == identifier(q) {
            out.append(source.columns)
          }
        }
      _ => out.push(identifier(p.label))
    }
  }
  out
}

///|
fn Rename::select(self : Rename, s : Selection, outer : RenameScope?) -> Unit {
  guard self.depth < 64 else { return }
  self.depth += 1
  let scope = self.scope(s, outer)
  // WITH and FROM subqueries, LIMIT and the arms of a compound see the
  // enclosing query, not this one's FROM.
  let enclosing : RenameScope = { sources: [], ctes: scope.ctes, outer, }
  for c in s.ctes {
    self.select(c.1, Some(enclosing))
  }
  for i, source in s.sources {
    if self.column == "" && scope.sources[i].table == self.table {
      self.hit(source.name)
    }
    self.expr(source.on, scope)
  }
  for p in s.projections {
    self.expr(p.expression, scope)
  }
  self.expr(s.predicate, scope)
  for g in s.groups {
    self.expr(g, scope)
  }
  self.expr(s.having, scope)
  // ORDER BY takes an AS name first, under any COLLATE. A compound's term
  // reads the first arm that has it in its result.
  let aliases = s.projections
    .filter(p => p.explicit_label)
    .map(p => identifier(p.label))
  let arms = match s.compound {
    Some(more) => [s] + more.map(arm => arm.1)
    None => [s]
  }
  for o in s.orders {
    let mut term = o.expression
    while term is Collate(inner, _) {
      term = inner
    }
    match term {
      Column("", n) if aliases.contains(identifier(n)) => ()
      Column(q, n) if arms.length() > 1 => {
        let key = identifier(n)
        for i, arm in arms {
          if arm.projections.any(p => {
              p.expression is Column(q2, n2) &&
              identifier(n2) == key &&
              (q == "" || identifier(q) == identifier(q2))
            }) {
            let at = if i == 0 {
              scope
            } else {
              self.scope(arm, Some(enclosing))
            }
            self.expr(o.expression, at)
            break
          }
        }
      }
      _ => self.expr(o.expression, scope)
    }
  }
  self.expr(s.limit, enclosing)
  self.expr(s.offset, enclosing)
  if s.compound is Some(more) {
    for arm in more {
      self.select(arm.1, Some(enclosing))
    }
  }
  self.depth -= 1
}

///|
/// A trigger body statement: its target, then what it reads.
fn Rename::data(
  self : Rename,
  statement : DataStatement,
  outer : RenameScope,
) -> Unit {
  match statement {
    PreparedSelect(s) => self.select(s, Some(outer))
    PreparedInsert(i) => {
      let target = self.target(i.table)
      let own = target.table == self.table
      if own && self.column == "" {
        self.hit(i.table)
      }
      for row in i.values {
        for e in row {
          self.expr(e, outer)
        }
      }
      if i.selection is Some(s) {
        self.select(s, Some(outer))
      }
      if own {
        for n in i.columns {
          self.column_name(n)
        }
        for n in i.target {
          self.column_name(n)
        }
        for pair in i.updates {
          self.column_name(pair.0)
        }
      }
      // SQLite resolves `excluded` to the target while it renames, so a
      // table rename rewrites that qualifier too.
      let upsert : RenameScope = {
        sources: [target, { ..target, qualifier: "excluded", pseudo: true, }],
        ctes: [],
        outer: Some(outer),
      }
      if i.target_predicate is Some(e) {
        self.expr(e, upsert)
      }
      for pair in i.updates {
        self.expr(pair.1, upsert)
      }
      self.expr(i.predicate, upsert)
      for p in i.returning {
        self.expr(p.expression, upsert)
      }
    }
    PreparedUpdate(name, setters, predicate, _) => {
      let (named, predicate) = match predicate {
        Call("$update-from", [Literal(Text(named)), ScalarSelect(source)]) =>
          (named, source.predicate)
        _ => (name, predicate)
      }
      let target = {
        ..self.target(name),
        qualifier: named,
        aliased: named != name,
      }
      if target.table == self.table {
        if self.column == "" {
          self.hit(name)
        }
        for pair in setters {
          self.column_name(pair.0)
        }
      }
      let scope : RenameScope = {
        sources: [target],
        ctes: [],
        outer: Some(outer),
      }
      for pair in setters {
        self.expr(pair.1, scope)
      }
      self.expr(predicate, scope)
    }
    PreparedDelete(name, predicate, _) => {
      let target = self.target(name)
      if target.table == self.table && self.column == "" {
        self.hit(name)
      }
      self.expr(predicate, { sources: [target], ctes: [], outer: Some(outer), })
    }
    _ => ()
  }
}

///|
/// CREATE TABLE: its own name and columns, REFERENCES to the altered table,
/// and its CHECK and generated expressions.
fn Rename::table(self : Rename, def : Table, listed : Array[String]) -> Unit {
  if identifier(def.name) == self.table {
    if self.column == "" {
      self.hit(def.name)
    }
    for c in def.columns {
      self.column_name(c.name)
    }
    for n in listed {
      self.column_name(n)
    }
    let scope : RenameScope = {
      sources: [rename_base(def.name, def)],
      ctes: [],
      outer: None,
    }
    for e in def.checks {
      self.expr(e, scope)
    }
    for c in def.columns {
      if generated_column(c) {
        self.expr(c.default_value, scope)
      }
    }
  }
  for fk in def.foreign_keys {
    if identifier(fk.parent) == self.table {
      if self.column == "" {
        self.hit(fk.parent)
      }
      for n in fk.targets.unwrap_or([fk.target]) {
        self.column_name(n)
      }
    }
  }
}

///|
/// An index on the altered table, a view or a trigger.
fn Rename::object(self : Rename, o : SchemaObject) -> Unit {
  if o.kind == "index" {
    let source = self.target(o.table)
    guard source.table == self.table else { return }
    if self.column == "" {
      self.hit(o.table)
    }
    for n in o.columns {
      self.column_name(n)
    }
    let scope : RenameScope = { sources: [source], ctes: [], outer: None, }
    for t in o.index_terms.unwrap_or([]) {
      self.expr(t.expression, scope)
    }
    if o.index_predicate is Some(e) {
      self.expr(e, scope)
    }
  } else if o.kind == "view" {
    if o.selection is Some(s) {
      self.select(s, None)
    }
  } else if o.kind == "trigger" && o.trigger is Some(t) {
    let source = self.target(o.table)
    if source.table == self.table {
      if self.column == "" {
        self.hit(o.table)
      }
      for n in t.columns {
        self.column_name(n)
      }
    }
    let pseudo : RenameScope = {
      sources: [
        { ..source, qualifier: "new", aliased: true, pseudo: true, },
        { ..source, qualifier: "old", aliased: true, pseudo: true, },
      ],
      ctes: [],
      outer: None,
    }
    self.expr(t.condition, pseudo)
    for statement in t.body {
      self.data(statement, pseudo)
    }
  }
}

///|
/// The schema text after ALTER TABLE, per table and per object.
priv struct AlterEdits {
  tables : Array[String]
  objects : Array[String]
}

///|
/// `sqlite_rename_table` and `sqlite_rename_column` over the schema: each
/// object whose text names `names` is parsed with those tokens marked, and
/// the tokens that resolve to the table or column become `next`.
fn alter_rewrite(
  r : Rename,
  names : Array[String],
  next : String,
  quote : Bool,
) -> AlterEdits raise SqlError {
  // As `renameTableFunc` is applied, to every table but SQLite's own.
  let tables = r.store.tables.map(t => {
    match trace_lex(t.sql, names) {
      None => t.sql
      Some(_) if identifier(t.name).has_prefix("sqlite_") => t.sql
      Some(p) =>
        alter_guard("table", t.name, "", () => {
          guard parse_statement(p) is CreateTable(def, _) else {
            fail("invalid table definition")
          }
          r.hits.clear()
          r.table(def, p.listed)
          rename_edit_sql(t.sql, p.tokens, r.hits, next, quote)
        })
    }
  })
  let objects = r.store.objects.map(o => {
    if o.kind == "index" && identifier(o.table) != r.table {
      o.sql
    } else {
      match trace_lex(o.sql, names) {
        None => o.sql
        Some(p) =>
          alter_guard(o.kind, o.name, "", () => {
            guard parse_statement(p) is CreateObject(def, _) else {
              fail("invalid schema object definition")
            }
            r.hits.clear()
            r.object(def)
            rename_edit_sql(o.sql, p.tokens, r.hits, next, quote)
          })
      }
    }
  })
  { tables, objects, }
}

///|
fn alter_rename(store : Store, table : Table, column : Int32) -> Rename {
  {
    store,
    table: identifier(table.name),
    column: if column < 0 {
      ""
    } else {
      identifier(table.columns[column].name)
    },
    rowid: column >= 0 && integer_primary(table) == column,
    hits: [],
    depth: 0,
  }
}

///|
/// The CHECK and DEFAULT expressions CREATE TABLE resolves.
fn alter_table_check(store : Store, table : Table) -> Unit raise SqlError {
  validate_table_features(table)
  validate_generated_table(store, table)
  let template = row_environment(
    table,
    { id: 0L, values: Array::make(table.columns.length(), Null), },
    table.name,
  )
  for e in table.checks {
    guard !has_parameter(e) && !has_subquery(e) else {
      fail("parameters prohibited in CHECK constraints")
    }
    prepare_expression(e, evaluation(store, [], template), false, false)
  }
  for c in table.columns {
    prepare_default(store, c)
  }
}

///|
/// How the altered table's rows change.
priv enum AlterRows {
  Kept
  Dropped(Int32)
  Added(Value)
}

///|
/// `renameReloadSchema`: each table whose text changed is parsed again,
/// keeping its rows, then the indexes of those tables. A failure from here
/// on leaves the schema reloaded.
fn alter_reload(
  store : Store,
  table : Table,
  edits : AlterEdits,
  when : String,
  rows : AlterRows,
  renamed? : String,
) -> Unit raise SqlError {
  schema_hash_rewritten(store)
  let rewritten = store.objects.mapi((i, o) => edits.objects[i] != o.sql)
  let changed : Array[String] = []
  let tables : Array[Table] = []
  for i, t in store.tables {
    let sql = edits.tables[i]
    let own = physical_equal(t, table)
    if sql == t.sql && !own {
      tables.push(t)
      continue
    }
    let name = match renamed {
      Some(next) if own => next
      _ => t.name
    }
    let next = alter_guard("table", name, when, () => {
      guard parse_statement(lex(sql)) is CreateTable(def, _) else {
        fail("invalid table definition")
      }
      alter_table_check(store, def)
      def
    })
    let values = if own {
      match rows {
        Kept => t.rows
        Dropped(index) =>
          row_pages(
            t.rows.map(row => {
              ..row,
              values: row.values
              .mapi((i, v) => (i, v))
              .filter(p => p.0 != index)
              .map(p => p.1),
            }),
          )
        Added(value) =>
          row_pages(t.rows.map(row => { ..row, values: row.values + [value], }))
      }
    } else {
      t.rows
    }
    changed.push(identifier(next.name))
    if own {
      changed.push(identifier(t.name))
    }
    tables.push({
      ..next,
      sequence: t.sequence,
      sequence_present: t.sequence_present,
      rows: values,
    })
  }
  let objects = store.objects.mapi((i, o) => {
    if edits.objects[i] == o.sql {
      o
    } else {
      alter_guard(o.kind, o.name, when, () => {
        guard parse_statement(lex(edits.objects[i])) is CreateObject(def, _) else {
          fail("invalid schema object definition")
        }
        def
      })
    }
  })
  store.tables.clear()
  store.tables.append(tables)
  store.objects.clear()
  store.objects.append(objects)
  schema_changed(store)
  for t in store.tables {
    if has_generated_columns(t) && changed.contains(identifier(t.name)) {
      t.rows = row_pages(t.rows.map(row => generated_row(store, t, row)))
    }
  }
  for i, o in store.objects {
    if o.kind == "index" &&
      (rewritten[i] || changed.contains(identifier(o.table))) {
      alter_guard("index", o.name, when, () => {
        validate_index_definition(store, get_table(store, o.table), o)
      })
    }
  }
}

///|
/// ALTER TABLE ... RENAME TO.
fn alter_rename_table(
  store : Store,
  target : AlterTarget,
  next : String,
) -> Unit raise SqlError {
  let subject = alter_locate(store, target)
  let key = identifier(next)
  // The name is looked up in the subject's schema.
  let taken = if subject is System("sqlite_temp_master") {
    temp_schema_table(key, true)
  } else {
    system_table_name(store, key) is Some(_) ||
    store.tables.any(t => identifier(t.name) == key) ||
    store.objects.any(o => o.kind != "trigger" && identifier(o.name) == key)
  }
  guard !taken else {
    fail("there is already another table or index with this name: " + next)
  }
  if subject is System(name) {
    fail("table " + name + " may not be altered")
  }
  guard !key.has_prefix("sqlite_") else {
    fail("object name reserved for internal use: " + next)
  }
  let table = match subject {
    Ordinary(table) => table
    View(name) | System(name) => fail("view " + name + " may not be altered")
  }
  alter_test(store, "")
  let rename = alter_rename(store, table, -1)
  let edits = alter_rewrite(rename, [rename.table, "excluded"], next, true)
  let previous = table.name
  alter_reload(store, table, edits, "rename", Kept, renamed=next)
  sequence_renamed(store, previous, next)
  alter_test(store, "rename")
}

///|
/// ALTER TABLE ... RENAME COLUMN.
fn alter_rename_column(
  store : Store,
  target : AlterTarget,
  written : String,
  old : String,
  next : String,
  quoted : Bool,
) -> Unit raise SqlError {
  let table = alter_real_table(alter_locate(store, target), "rename columns of")
  let index = alter_column(table, written, old)
  alter_test(store, "")
  let rename = alter_rename(store, table, index)
  let names = if rename.rowid {
    [rename.column, "rowid", "oid", "_rowid_"]
  } else {
    [rename.column]
  }
  let edits = alter_rewrite(rename, names, next, quoted)
  alter_reload(store, table, edits, "rename", Kept)
  alter_test(store, "rename")
}

///|
/// ALTER TABLE ... DROP COLUMN.
fn alter_drop_column(
  store : Store,
  target : AlterTarget,
  written : String,
  name : String,
) -> Unit raise SqlError {
  let table = alter_real_table(alter_locate(store, target), "drop column from")
  let index = alter_column(table, written, name)
  guard table.columns[index].primary == 0 else {
    fail("cannot drop PRIMARY KEY column: \"" + name + "\"")
  }
  guard !table_layout(table.sql).unique[index] else {
    fail("cannot drop UNIQUE column: \"" + name + "\"")
  }
  guard table.columns.length() > 1 else {
    fail("cannot drop column \"" + name + "\": no other columns exist")
  }
  alter_test(store, "")
  let sql = drop_column_sql(table.sql, index)
  let edits : AlterEdits = {
    tables: store.tables.map(t => {
      if physical_equal(t, table) {
        sql
      } else {
        t.sql
      }
    }),
    objects: store.objects.map(o => o.sql),
  }
  alter_reload(store, table, edits, "drop column", Dropped(index))
  alter_test(store, "drop column")
}

///|
/// `sqlite3ValueFromExpr`: a DEFAULT SQLite can read without running it.
fn alter_constant(e : Expr) -> Bool {
  match e {
    Literal(_) | TruthLiteral(_) => true
    Unary("+" | "-", a) | Cast(a, _) => alter_constant(a)
    _ => false
  }
}

///|
/// ALTER TABLE ... ADD COLUMN: `sqlite3AlterFinishAddColumn`.
fn alter_add_column(
  store : Store,
  target : AlterTarget,
  added : AddedColumn,
  params : Array[Value],
) -> Unit raise SqlError {
  let table = match alter_locate(store, target) {
    Ordinary(table) => table
    View(_) => fail("Cannot add a column to a view")
    System(name) => fail("table " + name + " may not be altered")
  }
  let col = added.column
  guard !table.columns.any(c => identifier(c.name) == identifier(col.name)) else {
    fail("duplicate column name: " + col.name)
  }
  guard col.primary == 0 else { fail("Cannot add a PRIMARY KEY column") }
  guard !added.unique else { fail("Cannot add a UNIQUE column") }
  let filled = !table.rows.is_empty()
  let generated = FEATURE_GENERATED_COLUMNS && generated_column(col)
  // These hold only for a table with rows.
  if generated {
    if added.stored {
      guard !filled else { fail("cannot add a STORED column") }
      fail("unsupported STORED generated column")
    }
  } else if filled {
    let default_value = !(col.default_value is Literal(Null))
    guard !(store.foreign_keys && added.foreign && default_value) else {
      fail("Cannot add a REFERENCES column with non-NULL default value")
    }
    guard !col.not_null || default_value else {
      fail("Cannot add a NOT NULL column with default value NULL")
    }
    guard !default_value || alter_constant(col.default_value) else {
      fail("Cannot add a column with non-constant default")
    }
  }
  let value : Value = if generated || !filled {
    Null
  } else {
    prepare_default(store, col)
    apply_affinity(
      evaluate(col.default_value, evaluation(store, params, [])),
      column_affinity(table, col),
    )
  }
  let sql = add_column_sql(table.sql, added.definition)
  let edits : AlterEdits = {
    tables: store.tables.map(t => {
      if physical_equal(t, table) {
        sql
      } else {
        t.sql
      }
    }),
    objects: store.objects.map(o => o.sql),
  }
  alter_reload(store, table, edits, "add column", Added(value))
  // A pragma_quick_check of the table, which SQLite runs only for these.
  guard added.checks ||
    (generated && col.not_null) ||
    table.strict == Some(true) else {
    return
  }
  let next = get_table(store, table.name)
  let strict = FEATURE_STRICT && next.strict == Some(true)
  for row in next.rows {
    for i, c in next.columns {
      if c.not_null && row.values[i] is Null {
        fail("NOT NULL constraint failed")
      }
      if strict && !strict_value(c, row.values[i]) {
        fail("type mismatch on DEFAULT")
      }
    }
    if !next.checks.is_empty() {
      let ctx = evaluation(
        store,
        [],
        row_environment(next, { id: row.id, values: row.values, }, next.name),
      )
      for check in next.checks {
        if !check_passes(check, ctx) {
          fail("CHECK constraint failed")
        }
      }
    }
  }
}

///|
/// ALTER TABLE as SQLite runs it: its checks in order, the schema text
/// rewritten, then the schema reloaded and tested, each failure naming the
/// schema object.
fn execute_alter(
  store : Store,
  stmt : ParsedStatement,
  params : Array[Value],
) -> Unit raise SqlError {
  match stmt {
    RenameTable(target, next) => alter_rename_table(store, target, next)
    RenameColumn(target, written, old, next, quoted) =>
      alter_rename_column(store, target, written, old, next, quoted)
    DropColumn(target, written, name) =>
      alter_drop_column(store, target, written, name)
    AddColumn(target, added) => alter_add_column(store, target, added, params)
    _ => fail("not an ALTER TABLE statement")
  }
}
