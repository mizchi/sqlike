///|
/// Whether INSERT SELECT inserts each row as the SELECT produces it.
///
/// SQLite fills a temporary table from the SELECT before the first write when
/// the target has INSERT triggers or RETURNING, or the SELECT reads the target;
/// otherwise it inserts each row as the SELECT produces it. A later row's
/// failure rolls back the earlier rows' writes under the default ABORT, but
/// leaves the `last_insert_rowid()` they set. SQLike
/// then runs a SELECT of one arm without grouping, aggregates, windows or ORDER
/// BY row by row, and a UNION ALL chain without ORDER BY arm by arm, each arm
/// row by row or, for other shapes, computed in full first. Other shapes are
/// computed in full first; one of them that reads `last_insert_rowid()` is
/// refused unless SQLite also computes it in full first, and so is a SELECT
/// that reads a table a REPLACE or DO UPDATE may change.
fn insert_select_streams(
  store : Store,
  table : Table,
  stmt : Insertion,
  select : Selection,
) -> Bool raise SqlError {
  let insert_triggers = FEATURE_TRIGGERS &&
    store.objects.any(o => {
      o.kind == "trigger" &&
      matches_identifier(o.table, identifier(table.name)) &&
      o.trigger is Some(t) &&
      t.event == "insert"
    })
  guard stmt.returning.is_empty() &&
    !insert_triggers &&
    !selection_reads_table(store, select, Some(table.name), [], 0, []) else {
    return false
  }
  if select.compound is None && insert_select_computed_first(select) {
    return false
  }
  if (stmt.conflict == "replace" || stmt.conflict == "update") &&
    insert_select_reads_changes(store, table, stmt, select) {
    fail(
      "unsupported INSERT SELECT: the SELECT reads a table that " +
      (if stmt.conflict == "update" { "DO UPDATE" } else { "REPLACE" }) +
      " may change while rows are inserted",
    )
  }
  let refused = () => {
    fail(
      "unsupported INSERT SELECT: last_insert_rowid() is read while rows are inserted",
    )
  }
  let arms = select.compound.unwrap_or([])
  // UNION, INTERSECT and EXCEPT, and a compound ORDER BY, may run as a merge
  // of arms read in index order, so when their rows are computed depends on
  // the plan.
  guard arms.all(arm => arm.0 == "union all") &&
    (arms.is_empty() || select.orders.is_empty()) else {
    let found : LastRowidUse = { any: false, in_item: false, }
    last_rowid_selection(store, select, false, found, 0)
    if found.any {
      refused()
    }
    return false
  }
  let found : LastRowidUse = { any: false, in_item: false, }
  let visible = select.ctes.map(c => identifier(c.0))
  for c in select.ctes {
    last_rowid_selection(store, c.1, true, found, 1, visible~)
  }
  last_rowid_expression(store, select.limit, false, found, 0, visible~)
  last_rowid_expression(store, select.offset, false, found, 0, visible~)
  let cores = if arms.is_empty() {
    [
      {
        ..select,
        ctes: [],
        limit: Literal(Integer(-1L)),
        offset: Literal(Integer(0L)),
      },
    ]
  } else {
    [compound_core(select)] + arms.map(arm => arm.1)
  }
  for core in cores {
    let used : LastRowidUse = { any: false, in_item: false, }
    last_rowid_selection(store, core, false, used, 0, visible~)
    if used.in_item ||
      (
        used.any &&
        !insert_select_streamable(core) &&
        !insert_select_computed_first(core)
      ) {
      refused()
    }
  }
  if found.in_item {
    refused()
  }
  !arms.is_empty() || insert_select_streamable(select)
}

///|
/// One arm of `select`: its own clauses, without the CTEs, compound ORDER BY,
/// LIMIT and OFFSET that belong to the whole compound.
fn compound_core(select : Selection) -> Selection {
  {
    ..select,
    ctes: [],
    compound: None,
    orders: [],
    limit: Literal(Integer(-1L)),
    offset: Literal(Integer(0L)),
  }
}

///|
/// Where `last_insert_rowid()` appears in a SELECT: anywhere, and inside a
/// FROM item (a CTE, FROM subquery or view body, or an ON clause), whose rows
/// SQLite may compute at a point SQLike does not follow.
priv struct LastRowidUse {
  mut any : Bool
  mut in_item : Bool
}

///|
/// `visible` holds the CTE names in scope, which hide a view of that name.
fn last_rowid_selection(
  store : Store,
  select : Selection,
  item : Bool,
  found : LastRowidUse,
  depth : Int32,
  visible~ : Array[String] = [],
) -> Unit {
  guard depth <= 32 else {
    found.any = true
    found.in_item = true
    return
  }
  let visible = visible + select.ctes.map(c => identifier(c.0))
  for c in select.ctes {
    last_rowid_selection(store, c.1, true, found, depth + 1, visible~)
  }
  for source in select.sources {
    last_rowid_expression(store, source.on, true, found, depth, visible~)
    guard !visible.contains(identifier(source.name)) else { continue }
    for object in store.objects {
      if object.kind == "view" &&
        matches_identifier(object.name, identifier(source.name)) &&
        object.selection is Some(view) {
        last_rowid_selection(store, view, true, found, depth + 1)
      }
    }
  }
  for
    e in select.projections.map(p => p.expression) +
    [select.predicate, select.having, select.limit, select.offset] +
    select.groups +
    select.orders.map(o => o.expression) {
    last_rowid_expression(store, e, item, found, depth, visible~)
  }
  for arm in select.compound.unwrap_or([]) {
    last_rowid_selection(store, arm.1, item, found, depth + 1, visible~)
  }
}

///|
fn last_rowid_expression(
  store : Store,
  e : Expr,
  item : Bool,
  found : LastRowidUse,
  depth : Int32,
  visible~ : Array[String] = [],
) -> Unit {
  fn visit(x : Expr) {
    last_rowid_expression(store, x, item, found, depth, visible~)
  }

  match e {
    Call(name, args) => {
      if name == "last_insert_rowid" {
        found.any = true
        if item {
          found.in_item = true
        }
      }
      for x in args {
        visit(x)
      }
    }
    InSelect(left, select) => {
      visit(left)
      last_rowid_selection(store, select, item, found, depth + 1, visible~)
    }
    ScalarSelect(select) | Exists(select) =>
      last_rowid_selection(store, select, item, found, depth + 1, visible~)
    Unary(_, a) | Cast(a, _) | Collate(a, _) => visit(a)
    Binary(_, a, b) => {
      visit(a)
      visit(b)
    }
    Between(a, b, c) => {
      visit(a)
      visit(b)
      visit(c)
    }
    Case(base, arms, other) => {
      if base is Some(x) {
        visit(x)
      }
      for arm in arms {
        visit(arm.0)
        visit(arm.1)
      }
      visit(other)
    }
    Window(_, args, partitions, orders, _) => {
      for x in args + partitions {
        visit(x)
      }
      for o in orders {
        visit(o.expression)
      }
    }
    RowNumber(orders) =>
      for o in orders {
        visit(o.expression)
      }
    _ => ()
  }
}

///|
/// An arm SQLite computes in full before it yields a row: an aggregate without
/// GROUP BY, which yields its one row after reading every input row.
fn insert_select_computed_first(select : Selection) -> Bool {
  select.compound is None &&
  select.groups.is_empty() &&
  !insert_select_windows(select) &&
  (
    select.projections.any(p => aggregate(p.expression)) ||
    !(select.having is Literal(Integer(1L)))
  )
}

///|
/// A SELECT that SQLite runs as one loop: each row is tested, computed and
/// inserted before the next one is read. DISTINCT keeps the rows yielded.
fn insert_select_streamable(select : Selection) -> Bool {
  select.compound is None &&
  select.groups.is_empty() &&
  select.having is Literal(Integer(1L)) &&
  select.orders.is_empty() &&
  !select.projections.any(p => aggregate(p.expression)) &&
  !insert_select_windows(select)
}

///|
fn insert_select_windows(select : Selection) -> Bool {
  if !FEATURE_WINDOWS {
    return false
  }
  let windows : Array[Expr] = []
  for p in select.projections {
    collect_windows(p.expression, windows)
  }
  !windows.is_empty() ||
  select.projections.any(p => p.expression is RowNumber(_))
}

///|
/// Whether `select` reads a table, besides the target, that a conflicting
/// row's REPLACE delete or DO UPDATE may change. The changes follow the
/// target's DELETE triggers (with recursive triggers) or UPDATE triggers,
/// foreign key actions, and the triggers those changes fire, through the
/// tables their INSERT, UPDATE and DELETE statements write. An update action
/// and an UPDATE OF trigger count only when the update may set a column of
/// their parent key or column list. A statement in a trigger may also delete
/// rows by REPLACE, and one that writes a view may change any table.
fn insert_select_reads_changes(
  store : Store,
  table : Table,
  stmt : Insertion,
  select : Selection,
) -> Bool {
  let update = stmt.conflict == "update"
  let every = Ref::new(false)
  let changed : Array[String] = []
  // A change is a table, its event, and for an update the columns it may set:
  // None for any, -1 for a column that is not known.
  let work : Array[(Table, String, Array[Int32]?, Bool)] = []
  let seen : Array[(String, String, Array[Int32]?, Bool)] = []
  let position = (t : Table, name : String) => {
    t.columns
    .search_by(c => identifier(c.name) == identifier(name))
    .unwrap_or(-1)
  }
  let push = (name : String, event : String, columns : Array[String]?) => {
    match
      store.tables.search_by(t => matches_identifier(t.name, identifier(name))) {
      Some(i) => {
        let t = store.tables[i]
        work.push(
          (t, event, columns.map(names => names.map(n => position(t, n))), true),
        )
      }
      None => every.val = true
    }
  }
  work.push(
    (
      table,
      if update {
        "update"
      } else {
        "delete"
      },
      if update {
        Some(stmt.updates.map(p => position(table, p.0)))
      } else {
        None
      },
      update || store.triggers.recursive,
    ),
  )
  while !every.val && work.pop() is Some((t, event, columns, triggers)) {
    let key = (identifier(t.name), event, columns, triggers)
    if seen.any(s => s == key) {
      continue
    }
    seen.push(key)
    if !changed.any(n => identifier(n) == identifier(t.name)) {
      changed.push(t.name)
    }
    let sets = (listed : Array[Int32]) => {
      match columns {
        None => true
        Some(cols) =>
          cols.contains(-1) ||
          listed.contains(-1) ||
          listed.any(c => cols.contains(c))
      }
    }
    if FEATURE_TRIGGERS && triggers {
      for o in store.objects {
        guard o.kind == "trigger" &&
          matches_identifier(o.table, identifier(t.name)) &&
          o.trigger is Some(def) &&
          def.event == event &&
          (
            event != "update" ||
            def.columns.is_empty() ||
            sets(def.columns.map(c => position(t, c)))
          ) else {
          continue
        }
        for statement in def.body {
          match statement {
            PreparedInsert(ins) => {
              push(ins.table, "insert", None)
              push(ins.table, "delete", None)
              if ins.conflict == "update" {
                push(ins.table, "update", Some(ins.updates.map(p => p.0)))
              }
            }
            PreparedUpdate(name, setters, _, _) => {
              push(name, "update", Some(setters.map(p => p.0)))
              push(name, "delete", None)
            }
            PreparedDelete(name, _, _) => push(name, "delete", None)
            _ => ()
          }
        }
      }
    }
    if FEATURE_FOREIGN_KEYS && store.foreign_keys && event != "insert" {
      for child in store.tables {
        for fk in child.foreign_keys {
          guard identifier(fk.parent) == identifier(t.name) else { continue }
          if event == "update" &&
            !sets(foreign_targets(t, fk) catch { _ => [-1] }) {
            continue
          }
          let action = foreign_action(fk, event == "update")
          guard !["no action", "restrict"].contains(action) else { continue }
          // CASCADE on delete deletes child rows; other actions update their
          // foreign key columns.
          if action == "cascade" && event == "delete" {
            work.push((child, "delete", None, true))
          } else {
            work.push((child, "update", Some(foreign_columns(fk)), true))
          }
        }
      }
    }
  }
  let names = if every.val { store.tables.map(t => t.name) } else { changed }
  names.any(name => {
    !matches_identifier(name, identifier(table.name)) &&
    selection_reads_table(store, select, Some(name), [], 0, [])
  })
}

///|
/// The receiver of a streamed INSERT SELECT's rows. A UNION ALL chain sets
/// its LIMIT and OFFSET once and counts them across its arms.
priv struct SelectStream {
  emit : (Environment) -> Unit raise SqlError
  mut limited : Bool
  mut skip : Int64
  /// Rows still to yield; negative for no limit.
  mut remaining : Int64
}

///|
fn select_stream(emit : (Environment) -> Unit raise SqlError) -> SelectStream {
  { emit, limited: false, skip: 0L, remaining: -1L, }
}

///|
fn SelectStream::limit(
  self : SelectStream,
  select : Selection,
  base : Evaluation,
) -> Unit raise SqlError {
  if self.limited {
    return
  }
  let (count, start) = if CAP_QUERY_LIMIT_OFFSET {
    query_limit(select, base)
  } else {
    (-1L, 0L)
  }
  self.limited = true
  self.skip = start.max(0L)
  self.remaining = if count < 0L { -1L } else { count }
}

///|
/// Give `row` to the receiver unless OFFSET skips it; false once LIMIT is met.
fn SelectStream::offer(
  self : SelectStream,
  row : Environment,
) -> Bool raise SqlError {
  if self.remaining == 0L {
    return false
  }
  if self.skip > 0L {
    self.skip -= 1L
    return true
  }
  (self.emit)(row)
  if self.remaining > 0L {
    self.remaining -= 1L
  }
  self.remaining != 0L
}

///|
/// Run a streamable INSERT SELECT's rows: after its FROM items are joined,
/// each row is tested, computed and given to the receiver before the next
/// one, as SQLite does. LIMIT and OFFSET are computed first; OFFSET skips rows
/// before they are computed unless DISTINCT needs them.
fn stream_selection_rows(
  select : Selection,
  base : Evaluation,
  input : Array[Environment],
  stream : SelectStream,
) -> Unit raise SqlError {
  stream.limit(select, base)
  if stream.remaining == 0L {
    return
  }
  // The WHERE is tested as a SELECT's is.
  let filter = where_plan(
    select.predicate,
    base,
    scanned_table(select, base),
    propagate=true,
  )
  if !filter.constants_hold(base) {
    return
  }
  let distinct = CAP_QUERY_DISTINCT && select.distinct
  let yielded : Array[Environment] = []
  let mut position = 0
  for row in input {
    if !filter.row_holds({ ..base, row, }) {
      continue
    }
    if !distinct && stream.skip > 0L {
      stream.skip -= 1L
      position += 1
      continue
    }
    let ctx = {
      ..base,
      row,
      group: Some([row]),
      position,
      window_values: Map([]),
    }
    position += 1
    let projected = project(select.projections, ctx)
    if distinct {
      if yielded.any(previous => {
          previous.length() == projected.length() &&
          previous
          .mapi((i, b) => {
            compare_stored(base.store, b.value, projected[i].value, b.collation) ==
            0
          })
          .all(b => b)
        }) {
        continue
      }
      yielded.push(projected)
    }
    if !stream.offer(projected) {
      return
    }
  }
}

///|
/// Run a streamed UNION ALL chain: each arm in turn, a streamable arm row by
/// row and another computed in full first, as SQLite does, under the chain's
/// LIMIT and OFFSET.
fn stream_compound_rows(
  select : Selection,
  context : Evaluation,
  stream : SelectStream,
) -> Unit raise SqlError {
  ignore(selection_template(select, context))
  let ctes : Map[String, Relation] = Map(context.ctes.to_array())
  if CAP_QUERY_CTE {
    bind_select_ctes(
      select,
      ctes,
      context,
      select_judge(select, !select.orders.is_empty(), false, false),
    )
  }
  let ctx = { ..context, ctes, }
  stream.limit(select, ctx)
  for
    arm in [compound_core(select)] + select.compound.unwrap_or([]).map(a => a.1) {
    if stream.remaining == 0L {
      return
    }
    if insert_select_streamable(arm) {
      ignore(select_relation_in(arm, ctx, false, each=Some(stream), arm=true))
    } else {
      for row in select_relation_in(arm, ctx, false, arm=true).rows {
        if !stream.offer(row) {
          return
        }
      }
    }
  }
}

///|
/// Statement-once frames for the subqueries of a streamed INSERT SELECT: one
/// that does not depend on the SELECT's row runs once, at first use.
fn insert_select_frames(
  store : Store,
  params : Array[Value],
  select : Selection,
  target : String,
) -> Array[OnceFrame] {
  let plan : OncePlan = {
    output: [],
    shared: [],
    target,
    every_table: false,
    checked: false,
    rejection: None,
  }
  register_once_body(
    select,
    once_scope(store, params, []),
    plan,
    None,
    [],
    [],
    [],
  )
  plan.output
}
