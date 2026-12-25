///|
/// A subquery that names no column outside itself runs once per statement
/// execution in SQLite (OP_Once): its first use materializes it, and later rows
/// reuse that result even after the statement or its triggers change the tables
/// it reads. Frames live only for one data statement and never enter a Program.
priv struct OnceFrame {
  expression : Expr
  mut relation : Relation?
  /// Registered in the statement's own scope, where IN lookup metadata is
  /// planned; one inside a correlated SELECT keeps the generic comparison.
  top : Bool
  /// The view references, outermost first, that the expression is reached
  /// through. SQLite expands a view at each reference, so each has its result.
  views : Array[Source]
  /// For a CTE that SQLite materializes once (see `cte_materialized`), its
  /// body; `expression` is then a placeholder that matches no expression.
  cte : Selection?
}

///|
priv struct StatementFrames {
  onces : Array[OnceFrame]
  in_selects : Array[InSelectFrame]
  /// The view references being evaluated now, outermost first.
  views : Array[Source]
}

///|
fn no_statement_frames() -> StatementFrames {
  { onces: [], in_selects: [], views: [], }
}

///|
fn unreadable_row(row : Environment) -> Environment {
  row.map(b => { ..b, readable: false, })
}

///|
/// The scope with every row readable, to resolve names (never to read rows)
/// of a source or CTE that may read the target row.
fn readable_scope(scope : Evaluation) -> Evaluation {
  fn readable(row : Environment) {
    row.map(b => { ..b, readable: true, })
  }

  { ..scope, row: readable(scope.row), outer: scope.outer.map(readable), }
}

///|
/// What reading a CTE name visible to a subquery means: `Follow` walks its
/// body (recursive or not), `Stop` reads nothing more (a recursive working
/// table, or a CTE independent of the target row), and `Poison` marks a CTE
/// whose rows depend on the target row.
priv enum CteRead {
  Follow(Selection, Bool)
  Stop
  Poison
}

///|
/// The subquery is validated with every enclosing row present but unreadable:
/// a name that would resolve outside the subquery fails, so success proves it
/// is not correlated. NEW/OLD stay readable; they are fixed for one trigger run.
/// A TRUE/FALSE literal that resolves to such a column fails the same way.
fn independent_subquery(select : Selection, scope : Evaluation) -> Bool {
  guard CAP_EXPRESSION_SUBQUERY else { return false }
  let template = Some(selection_template(select, scope.nested())) catch {
    _ => None
  }
  template is Some(_)
}

///|
/// Whether `select` reads a visible CTE computed from the target row.
fn reads_dependent_cte(
  store : Store,
  select : Selection,
  visible : Array[(String, CteRead)],
) -> Bool {
  CAP_QUERY_CTE &&
  visible.any(c => c.1 is Poison) &&
  selection_reads_table(store, select, None, visible, 0, [])
}

///|
/// SQLite 3.53/3.54 mark a RETURNING subquery correlated when the SELECT that
/// the expression holds (a compound's final arm) names the target in its FROM.
fn final_arm_reads(select : Selection, target : String) -> Bool {
  let arm = match select.compound {
    Some(arms) if CAP_QUERY_COMPOUND && !arms.is_empty() =>
      arms[arms.length() - 1].1
    _ => select
  }
  let shadowed = (select.ctes + arm.ctes).map(c => identifier(c.0))
  arm.sources.any(s => {
    let name = identifier(s.name)
    name == identifier(target) &&
    !shadowed.contains(name) &&
    !(FEATURE_JSON_TABLE && json_table_source(s))
  })
}

///|
fn selection_expressions(select : Selection) -> Array[Expr] {
  select.projections.map(p => p.expression) +
  select.sources.map(s => s.on) +
  [select.predicate] +
  select.groups +
  [select.having, select.limit, select.offset]
}

///|
/// How SQLite evaluates a FROM name inside a SELECT that runs per row: whether
/// its body is kept whole instead of being flattened into the SELECT, and
/// whether it is computed once wherever it cannot run as a co-routine while
/// it may read a table the statement changes.
priv struct CtePosition {
  name : String
  kept : Bool
  single : Bool
}

///|
/// A SELECT that is given a statement CTE, and whether each of its evaluations
/// fills the CTE's materialization. An arm under a compound LIMIT may not run.
priv struct CteReceiver {
  select : Selection
  locked : Bool
  mut fills : Bool
}

///|
/// A CTE of an UPDATE's leading WITH, decided over the whole statement: SQLite
/// counts its expansions in every clause and in the bodies of the others.
priv struct SharedCte {
  name : String
  body : Selection
  kept : Bool
  /// Expanded at least twice, or reached from RETURNING (resolved twice).
  multiple : Bool
  /// Reached from an expression that runs between writes.
  per_row : Bool
  /// May read a table the statement changes.
  unstable : Bool
  receivers : Array[CteReceiver]
  mut independent : Bool
}

///|
/// What frame registration collects for one data statement.
priv struct OncePlan {
  output : Array[OnceFrame]
  shared : Array[SharedCte]
  target : String
  /// Triggers or foreign key actions may change any table.
  every_table : Bool
  /// The expressions being registered run between the statement's writes.
  mut checked : Bool
  mut rejection : String?
}

///|
fn OncePlan::reject(self : OncePlan, name : String) -> Unit {
  if self.rejection is None {
    self.rejection = Some(
      "unsupported subquery: " +
      name +
      " may read a changed table and be computed once",
    )
  }
}

///|
/// Whether reading `read` may see a table the statement changes. Enclosing
/// CTEs are counted as changing.
fn OncePlan::reads_changing(
  self : OncePlan,
  store : Store,
  read : Selection,
  enclosing : Array[(String, CteRead)],
) -> Bool {
  let outer = enclosing.map(c => (c.0, Poison))
  if self.every_table {
    store.tables.any(t => {
      selection_reads_table(store, read, Some(t.name), outer, 0, [])
    })
  } else {
    selection_reads_table(store, read, Some(self.target), outer, 0, [])
  }
}

///|
/// Record, with the scope `select` is resolved in, whether it fills the
/// statement CTEs it is given whenever it runs.
fn OncePlan::mark_receiver(
  self : OncePlan,
  select : Selection,
  scope : Evaluation,
) -> Unit {
  for entry in self.shared {
    for receiver in entry.receivers {
      if physical_equal(receiver.select, select) &&
        !receiver.locked &&
        !receiver.fills {
        receiver.fills = cte_fills_at_start(select, entry.name, Some(scope))
      }
    }
  }
}

///|
fn OncePlan::shared_cte(self : OncePlan, body : Selection) -> SharedCte? {
  for entry in self.shared {
    if physical_equal(entry.body, body) {
      return Some(entry)
    }
  }
  None
}

///|
/// Register the statement's once-evaluated subqueries. A correlated subquery
/// (or a per-row RETURNING one) still runs its own independent subqueries once.
/// `visible` are the CTEs of enclosing correlated SELECTs, innermost last, and
/// `positions` how SQLite evaluates them.
fn register_once_subqueries(
  e : Expr,
  scope : Evaluation,
  plan : OncePlan,
  returning_target~ : String? = None,
  top~ : Bool = true,
  views~ : Array[Source] = [],
  visible~ : Array[(String, CteRead)] = [],
  positions~ : Array[CtePosition] = [],
) -> Unit {
  guard CAP_EXPRESSION_SUBQUERY else { return }
  fn visit(x : Expr) {
    register_once_subqueries(
      x,
      scope,
      plan,
      returning_target~,
      top~,
      views~,
      visible~,
      positions~,
    )
  }
  fn selection(select : Selection) {
    register_once_selection(
      e, select, scope, plan, returning_target, top, views, visible, positions,
    )
  }

  match e {
    InSelect(left, select) => {
      visit(left)
      selection(select)
    }
    ScalarSelect(select) | Exists(select) => selection(select)
    Unary(_, a) | Cast(a, _) | Collate(a, _) => visit(a)
    Binary(_, a, b) => {
      visit(a)
      visit(b)
    }
    Call(_, args) =>
      for x in args {
        visit(x)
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
fn register_once_selection(
  e : Expr,
  select : Selection,
  scope : Evaluation,
  plan : OncePlan,
  returning_target : String?,
  top : Bool,
  views : Array[Source],
  visible : Array[(String, CteRead)],
  positions : Array[CtePosition],
) -> Unit {
  let per_row = returning_target is Some(target) &&
    final_arm_reads(select, target)
  if !per_row &&
    independent_subquery(select, scope) &&
    !reads_dependent_cte(scope.store, select, visible) {
    plan.output.push({ expression: e, relation: None, top, views, cte: None, })
    // Its statement CTEs are filled within its single evaluation.
    for arm in [select] + select.compound.unwrap_or([]).map(a => a.1) {
      plan.mark_receiver(arm, scope)
    }
    return
  }
  register_once_body(
    select, scope, plan, returning_target, views, visible, positions,
  )
}

///|
/// The independent subqueries inside a SELECT that itself runs per row: its
/// CTEs and FROM subqueries (each seeing the CTEs before it), its clauses, its
/// ORDER BY (where result aliases come first), and the views it reads. A CTE
/// computed from the target row is resolved but marks what reads it per row.
/// A CTE that SQLite computes once for the statement gets a frame when SQLike
/// can tell that it is filled at the same evaluation; otherwise, if it may
/// read a table the statement changes between rows, the statement is refused.
fn register_once_body(
  select : Selection,
  scope : Evaluation,
  plan : OncePlan,
  returning_target : String?,
  views : Array[Source],
  visible : Array[(String, CteRead)],
  positions : Array[CtePosition],
) -> Unit {
  guard scope.depth <= 16 else { return }
  let ctes = Map(scope.ctes.to_array())
  let visible = visible.copy()
  let positions = positions.copy()
  if CAP_QUERY_CTE {
    let declared : Array[(String, Selection)] = []
    // How many times SQLite expands each CTE, counted once for the WITH.
    let expansions : Ref[Array[Int32]?] = { val: None, }
    for at, cte in select.ctes {
      let (name, body) = cte
      declared.push(cte)
      let recursive = CAP_QUERY_RECURSIVE_CTE &&
        recursive_cte(select, name, body)
      // A recursive CTE's working table enters `ctes` here.
      let relation = Some(
        prepare_cte(select, name, body, {
          ..readable_scope(scope).nested(),
          ctes,
        }),
      ) catch {
        _ => None
      }
      guard relation is Some(relation) else { return }
      let body_scope = { ..scope, ctes: Map(ctes.to_array()), }
      let working = if recursive { [(name, Poison)] } else { [] }
      let working_position = if recursive {
        [{ name: identifier(name), kept: false, single: false, }]
      } else {
        []
      }
      register_once_body(
        body,
        body_scope,
        plan,
        returning_target,
        views,
        visible + working,
        positions + working_position,
      )
      let independent = independent_subquery(body, body_scope) &&
        !reads_dependent_cte(
          scope.store,
          body,
          visible + (if recursive { [(name, Stop)] } else { [] }),
        )
      let kept = cte_kept_whole(body, recursive)
      let mut single = false
      match plan.shared_cte(body) {
        Some(entry) => {
          if !independent {
            entry.independent = false
          }
          plan.mark_receiver(select, scope)
          single = entry.kept &&
            !entry.multiple &&
            independent &&
            entry.unstable
        }
        None =>
          if independent && kept {
            let reads = plan.reads_changing(
              scope.store,
              cte_reader(declared.copy(), name),
              visible,
            )
            if !name.has_prefix("\u{0}") &&
              (
                returning_target is Some(_) ||
                ({
                  let counts = match expansions.val {
                    Some(counts) => counts
                    None => {
                      let counts = with_expansions(select, select.ctes, [])
                      expansions.val = Some(counts)
                      counts
                    }
                  }
                  counts[at] >= 2
                })
              ) {
              if cte_fills_at_start(select, name, Some(scope)) {
                plan.output.push({
                  expression: ScalarSelect(body),
                  relation: None,
                  top: false,
                  views,
                  cte: Some(body),
                })
              } else if plan.checked && reads {
                plan.reject(name)
              }
            } else {
              single = reads
            }
          }
      }
      positions.push({ name: identifier(name), kept, single, })
      set_cte(ctes, name, relation)
      visible.push((name, if independent { Stop } else { Poison }))
    }
  }
  if plan.checked && CAP_QUERY_SOURCE {
    check_once_positions(select, scope.store, plan, positions)
  }
  // The arm prepares its own CTEs again over the enclosing ones, in order.
  register_once_arm(
    select, scope, plan, returning_target, views, visible, positions,
  )
  let scope = { ..scope, ctes, }
  if CAP_QUERY_COMPOUND {
    for arm in select.compound.unwrap_or([]) {
      register_once_body(
        arm.1,
        scope,
        plan,
        returning_target,
        views,
        visible,
        positions,
      )
    }
  }
}

///|
fn register_once_arm(
  arm : Selection,
  scope : Evaluation,
  plan : OncePlan,
  returning_target : String?,
  views : Array[Source],
  visible : Array[(String, CteRead)],
  positions : Array[CtePosition],
) -> Unit {
  // Sources resolve with the enclosing rows readable, then every row is masked
  // so that inner subqueries are checked against the arm's sources as well: a
  // name the arm would shadow cannot pass as a NEW/OLD reference.
  let context = Some(
    selection_source_context(arm, readable_scope(scope).nested()),
  ) catch {
    _ => None
  }
  guard context is Some(context) else { return }
  let inner = {
    ..scope.nested(),
    ctes: context.ctes,
    row: unreadable_row(context.row),
  }
  for source in arm.sources {
    if inner.ctes.contains(identifier(source.name)) {
      continue
    }
    for object in scope.store.objects {
      if object.kind == "view" &&
        matches_identifier(object.name, identifier(source.name)) &&
        object.selection is Some(view) {
        register_once_body(
          view,
          {
            ..evaluation(scope.store, scope.params, []),
            depth: scope.depth + 1,
          },
          plan,
          returning_target,
          views + [source],
          [],
          [],
        )
      }
    }
  }
  let aliases = unreadable_row(arm.projections.map(p => binding(p.label, Null)))
  let ordering = { ..inner, row: aliases + inner.row, }
  for x in selection_expressions(arm) {
    register_once_subqueries(
      x,
      inner,
      plan,
      returning_target~,
      top=false,
      views~,
      visible~,
      positions~,
    )
  }
  for o in arm.orders {
    register_once_subqueries(
      o.expression,
      ordering,
      plan,
      returning_target~,
      top=false,
      views~,
      visible~,
      positions~,
    )
  }
}

///|
/// Statement scope for registration: the row a statement evaluates per target,
/// with NEW/OLD as the only readable outer scope inside a trigger body.
fn once_scope(
  store : Store,
  params : Array[Value],
  row : Environment,
) -> Evaluation {
  evaluation(store, params, unreadable_row(row))
}

///|
fn once_frames(
  expressions : Array[Expr],
  scope : Evaluation,
  plan : OncePlan,
  returning_target~ : String? = None,
) -> Unit {
  for e in expressions {
    register_once_subqueries(e, scope, plan, returning_target~)
  }
}

///|
/// Registration for one INSERT / UPDATE / DELETE. `body` is WHERE, SET and
/// UPSERT expressions, of which the first `before_writes` finish before any
/// write; RETURNING keeps per-row subqueries that read the target.
/// `statement_with` is an UPDATE's leading WITH.
fn statement_once_plan(
  store : Store,
  params : Array[Value],
  row : Environment,
  body : Array[Expr],
  returning : Array[Expr],
  target : String,
  returning_row~ : Environment? = None,
  before_writes~ : Int32 = 0,
  statement_with~ : Selection? = None,
) -> OncePlan {
  let every_table = changes_any_table(store, target)
  let early : Array[Expr] = []
  let late : Array[Expr] = []
  for i, e in body {
    if i < before_writes {
      early.push(e)
    } else {
      late.push(e)
    }
  }
  let shared = match statement_with {
    Some(w) if CAP_QUERY_CTE => {
      relink_statement_ctes(w, body + returning)
      shared_ctes(store, w, target, every_table, early, late, returning)
    }
    _ => []
  }
  let plan = {
    output: [],
    shared,
    target,
    every_table,
    checked: false,
    rejection: None,
  }
  let scope = once_scope(store, params, row)
  once_frames(early, scope, plan)
  plan.checked = true
  once_frames(late, scope, plan)
  // An aliased UPDATE's RETURNING names its target by the table name.
  let returning_scope = match returning_row {
    Some(other) => once_scope(store, params, other)
    None => scope
  }
  once_frames(returning, returning_scope, plan, returning_target=Some(target))
  for entry in plan.shared {
    guard entry.kept && entry.multiple && entry.independent else { continue }
    if !entry.receivers.is_empty() && entry.receivers.all(r => r.fills) {
      plan.output.push({
        expression: ScalarSelect(entry.body),
        relation: None,
        top: false,
        views: [],
        cte: Some(entry.body),
      })
    } else if entry.per_row && entry.unstable {
      plan.reject(entry.name)
    }
  }
  plan
}

///|
/// Frames for one INSERT / UPDATE / DELETE execution; see `statement_once_plan`.
fn data_statement_frames(
  store : Store,
  params : Array[Value],
  row : Environment,
  body : Array[Expr],
  returning : Array[Expr],
  target : String,
  budget : InCacheBudget,
  returning_row~ : Environment? = None,
  before_writes~ : Int32 = 0,
  statement_with~ : Selection? = None,
) -> StatementFrames raise SqlError {
  guard CAP_EXPRESSION_SUBQUERY &&
    (body.any(has_subquery) || returning.any(has_subquery)) else {
    return no_statement_frames()
  }
  if CAP_FUNCTION_RANDOM {
    check_random_expressions(store, body + returning)
  }
  let plan = statement_once_plan(
    store,
    params,
    row,
    body,
    returning,
    target,
    returning_row~,
    before_writes~,
    statement_with~,
  )
  if plan.rejection is Some(message) {
    fail(message)
  }
  let onces = plan.output
  {
    onces,
    in_selects: if OPT_IN_SELECT_LOOKUP && CAP_QUERY_IN_SELECT {
      statement_in_select_frames(onces, evaluation(store, params, row), budget)
    } else {
      []
    },
    views: [],
  }
}

///|
/// Whether evaluating `e` may read `target` (a physical table, when given) or
/// a `Poison` CTE through a subquery, a view, a CTE or a FROM subquery. `ctes`
/// are the CTE names in scope, innermost last; a FROM follows the last one of
/// its name, whose body sees only the entries before it (and its working table
/// when recursive), as SQLike evaluates it. `memo` keeps each body's answer so
/// that repeated references cost one walk. Unsure cases answer true.
fn expression_reads_table(
  store : Store,
  e : Expr,
  target : String?,
  ctes : Array[(String, CteRead)],
  depth : Int32,
  memo : Array[(Selection, Bool)],
) -> Bool {
  fn visit(x : Expr) {
    expression_reads_table(store, x, target, ctes, depth, memo)
  }

  match e {
    InSelect(left, select) =>
      visit(left) ||
      selection_reads_table(store, select, target, ctes, depth + 1, memo)
    ScalarSelect(select) | Exists(select) =>
      selection_reads_table(store, select, target, ctes, depth + 1, memo)
    Unary(_, a) | Cast(a, _) | Collate(a, _) => visit(a)
    Binary(_, a, b) => visit(a) || visit(b)
    Call(_, args) => args.any(visit)
    Between(a, b, c) => visit(a) || visit(b) || visit(c)
    Case(base, arms, other) =>
      base.map(visit).unwrap_or(false) ||
      arms.any(p => visit(p.0) || visit(p.1)) ||
      visit(other)
    Window(_, args, partitions, orders, _) =>
      args.any(visit) ||
      partitions.any(visit) ||
      orders.any(o => visit(o.expression))
    RowNumber(orders) => orders.any(o => visit(o.expression))
    _ => false
  }
}

///|
fn selection_reads_table(
  store : Store,
  select : Selection,
  target : String?,
  ctes : Array[(String, CteRead)],
  depth : Int32,
  memo : Array[(Selection, Bool)],
) -> Bool {
  guard depth <= 32 else { return true }
  let ctes = if CAP_QUERY_CTE {
    ctes +
    select.ctes.map(c => {
      (
        c.0,
        Follow(c.1, CAP_QUERY_RECURSIVE_CTE && recursive_cte(select, c.0, c.1)),
      )
    })
  } else {
    ctes
  }
  for source in select.sources {
    let name = identifier(source.name)
    if FEATURE_JSON_TABLE && json_table_source(source) {
      continue
    }
    let mut cte = -1
    if CAP_QUERY_CTE {
      for i, c in ctes {
        if identifier(c.0) == name {
          cte = i
        }
      }
    }
    if cte >= 0 {
      match ctes[cte].1 {
        Poison => return true
        Stop => ()
        Follow(body, recursive) => {
          let scope : Array[(String, CteRead)] = []
          for i in 0..<cte {
            scope.push(ctes[i])
          }
          if recursive {
            scope.push((ctes[cte].0, Stop))
          }
          if body_reads_table(store, body, target, scope, depth + 1, memo) {
            return true
          }
        }
      }
      continue
    }
    guard target is Some(target) else { continue }
    if name == identifier(target) {
      return true
    }
    for object in store.objects {
      if object.kind == "view" &&
        matches_identifier(object.name, name) &&
        object.selection is Some(view) &&
        body_reads_table(store, view, Some(target), [], depth + 1, memo) {
        return true
      }
    }
  }
  for e in selection_expressions(select) + select.orders.map(o => o.expression) {
    if expression_reads_table(store, e, target, ctes, depth, memo) {
      return true
    }
  }
  for arm in select.compound.unwrap_or([]) {
    if selection_reads_table(store, arm.1, target, ctes, depth + 1, memo) {
      return true
    }
  }
  false
}

///|
/// A CTE or view body sees a fixed scope, so its answer is kept by identity.
/// While it is walked the entry answers true, which only a cycle can read.
fn body_reads_table(
  store : Store,
  body : Selection,
  target : String?,
  ctes : Array[(String, CteRead)],
  depth : Int32,
  memo : Array[(Selection, Bool)],
) -> Bool {
  // Only a CTE chain can repeat references without repeating evaluation; a
  // view is expanded at each reference when it is evaluated as well.
  guard CAP_QUERY_CTE else {
    return selection_reads_table(store, body, target, ctes, depth, memo)
  }
  for entry in memo {
    if physical_equal(entry.0, body) {
      return entry.1
    }
  }
  let at = memo.length()
  memo.push((body, true))
  let reads = selection_reads_table(store, body, target, ctes, depth, memo)
  memo[at] = (body, reads)
  reads
}

///|
fn once_frame(store : Store, expression : Expr) -> OnceFrame? {
  let frames = store.triggers.frames
  for frame in frames.onces {
    if physical_equal(frame.expression, expression) &&
      same_views(frame.views, frames.views) {
      return Some(frame)
    }
  }
  None
}

///|
fn same_views(a : Array[Source], b : Array[Source]) -> Bool {
  guard a.length() == b.length() else { return false }
  for i, s in a {
    if !physical_equal(s, b[i]) {
      return false
    }
  }
  true
}

///|
fn once_relation(
  frame : OnceFrame,
  select : Selection,
  ctx : Evaluation,
  existence : Bool,
) -> Relation raise SqlError {
  match frame.relation {
    Some(relation) => relation
    None => {
      let relation = select_relation_in(select, ctx.nested(), existence)
      // A scalar subquery reads its first row and EXISTS only its emptiness.
      let relation = if !(frame.expression is InSelect(_, _)) &&
        relation.rows.length() > 1 {
        { ..relation, rows: [relation.rows[0]], }
      } else {
        relation
      }
      frame.relation = Some(relation)
      relation
    }
  }
}

///|
/// The relation a subquery expression reads now: its statement-once result if
/// registered, otherwise a fresh evaluation for this row.
fn subquery_relation(
  expression : Expr,
  select : Selection,
  ctx : Evaluation,
  existence : Bool,
) -> Relation raise SqlError {
  // A scalar subquery and EXISTS read one row: SQLite makes the LIMIT
  // (LIMIT <> 0), or 1, and keeps the OFFSET. `query_limit` computes the
  // comparison of a "$nonzero" limit.
  let select = if expression is InSelect(_, _) {
    select
  } else {
    {
      ..select,
      limit: match select.limit {
        Literal(Integer(-1L)) => Literal(Integer(1L))
        Literal(value) => Literal(limit_nonzero(value))
        limit => Call("$nonzero", [limit])
      },
    }
  }
  if once_frame(ctx.store, expression) is Some(frame) {
    return once_relation(frame, select, ctx, existence)
  }
  select_relation_in(select, ctx.nested(), existence)
}

///|
/// The SELECTs an expression holds directly: IN, scalar and EXISTS subqueries.
fn expression_each_selection(e : Expr, f : (Selection) -> Unit) -> Unit {
  fn visit(x : Expr) {
    expression_each_selection(x, f)
  }

  match e {
    InSelect(left, select) => {
      visit(left)
      f(select)
    }
    ScalarSelect(select) | Exists(select) => f(select)
    Unary(_, a) | Cast(a, _) | Collate(a, _) => visit(a)
    Binary(_, a, b) => {
      visit(a)
      visit(b)
    }
    Call(_, args) =>
      for x in args {
        visit(x)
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
fn at_most_two(n : Int32) -> Int32 {
  if n > 2 {
    2
  } else {
    n
  }
}

///|
/// How many times SQLite expands the FROM name `target` in `select`, counting
/// two or more as 2: each FROM item that names it, in nested SELECTs, compound
/// arms and FROM subqueries, and in the bodies of `select`'s own CTEs once for
/// each expansion of those. A WITH that defines the name again hides it. `skip`
/// are CTE bodies given to SELECTs from an UPDATE's leading WITH, which
/// neither hide nor count where they are given.
fn selection_name_uses(
  select : Selection,
  target : String,
  skip~ : Array[Selection] = [],
) -> Int32 {
  let own = select.ctes.filter(c => !skip.any(b => physical_equal(b, c.1)))
  if own.any(c => !c.0.has_prefix("\u{0}") && identifier(c.0) == target) {
    return 0
  }
  let counts = with_expansions(select, own, skip)
  let mut total = outside_uses(select, target, skip)
  for i, c in own {
    total += counts[i] * selection_name_uses(c.1, target, skip~)
  }
  at_most_two(total)
}

///|
/// Expansions of each CTE in `own` (part of `select`'s WITH, in dependency
/// order): FROM items outside the CTE bodies, then the bodies of later CTEs.
fn with_expansions(
  select : Selection,
  own : Array[(String, Selection)],
  skip : Array[Selection],
) -> Array[Int32] {
  let counts = Array::make(own.length(), 0)
  let mut i = own.length() - 1
  while i >= 0 {
    let name = identifier(own[i].0)
    let mut uses = outside_uses(select, name, skip)
    for j in (i + 1)..<own.length() {
      uses += counts[j] * selection_name_uses(own[j].1, name, skip~)
    }
    counts[i] = at_most_two(uses)
    i -= 1
  }
  counts
}

///|
/// Expansions of `target` in `select` outside its own CTE bodies.
fn outside_uses(
  select : Selection,
  target : String,
  skip : Array[Selection],
) -> Int32 {
  let total = [0]
  fn nested(x : Selection) {
    total[0] = at_most_two(total[0] + selection_name_uses(x, target, skip~))
  }

  for source in select.sources {
    if identifier(source.name) == target {
      total[0] = at_most_two(total[0] + 1)
    }
    expression_each_selection(source.on, nested)
  }
  for
    e in select.projections.map(p => p.expression) +
    [select.predicate] +
    select.groups +
    [select.having, select.limit, select.offset] +
    select.orders.map(o => o.expression) {
    expression_each_selection(e, nested)
  }
  for arm in select.compound.unwrap_or([]) {
    nested(arm.1)
  }
  total[0]
}

///|
fn expression_name_uses(
  e : Expr,
  target : String,
  skip : Array[Selection],
) -> Int32 {
  let total = [0]
  expression_each_selection(e, x => {
    total[0] = at_most_two(total[0] + selection_name_uses(x, target, skip~))
  })
  total[0]
}

///|
/// Whether SQLite keeps a CTE body whole instead of flattening it into each
/// reference: a recursive CTE, LIMIT / OFFSET, a compound other than UNION
/// ALL, or an arm with no FROM, aggregates, GROUP BY / HAVING, DISTINCT or
/// windows.
fn cte_kept_whole(body : Selection, recursive : Bool) -> Bool {
  if recursive ||
    !(body.limit is Literal(Integer(-1L))) ||
    !(body.offset is Literal(Integer(0L))) {
    return true
  }
  let compound = body.compound.unwrap_or([])
  if compound.any(a => a.0 != "union all") {
    return true
  }
  ([body] + compound.map(a => a.1)).any(arm => {
    let windows : Array[Expr] = []
    for p in arm.projections {
      collect_windows(p.expression, windows)
    }
    arm.sources.is_empty() ||
    arm.distinct ||
    !arm.groups.is_empty() ||
    !(arm.having is Literal(Integer(1L))) ||
    arm.projections.any(p => aggregate(p.expression)) ||
    !windows.is_empty()
  })
}

///|
/// A SELECT that reads CTE `name` of `ctes` (its WITH up to that CTE), to ask
/// what the CTE reads.
fn cte_reader(ctes : Array[(String, Selection)], name : String) -> Selection {
  {
    ..empty_selection(),
    ctes,
    sources: [
      {
        name,
        qualifier: name,
        left: false,
        right: None,
        using_columns: None,
        natural: None,
        on: yes(),
      },
    ],
  }
}

///|
/// Whether a write to `target` may change other tables: its triggers or its
/// foreign key actions.
fn changes_any_table(store : Store, target : String) -> Bool {
  let key = identifier(target)
  store.objects.any(o => o.kind == "trigger" && matches_identifier(o.table, key)) ||
  store.tables.any(t => {
    matches_identifier(t.name, key) &&
    (
      foreign_actions_possible(store, t, true) ||
      foreign_actions_possible(store, t, false)
    )
  })
}

///|
/// Whether every evaluation of `select` fills the materialization of CTE
/// `name`, computed once for the statement. A second FROM reference in one
/// SELECT reuses it, and SQLite fills it as that SELECT starts. A lone FROM
/// item fills it when its loop opens, which a zero LIMIT, or a false WHERE term
/// that reads none of the SELECT's FROM items, skips. Without `scope`, only a
/// SELECT with no WHERE counts.
fn cte_fills_at_start(
  select : Selection,
  name : String,
  scope : Evaluation?,
) -> Bool {
  let own = identifier(name)
  let direct = select.sources.filter(s => identifier(s.name) == own).length()
  if direct >= 2 {
    return true
  }
  guard direct == 1 && select.sources.length() == 1 else { return false }
  guard select.limit is Literal(Integer(n)) && n != 0L else { return false }
  match scope {
    None => select.predicate is Literal(Integer(1L))
    Some(scope) => !constant_conjunct(select, scope)
  }
}

///|
fn and_terms(e : Expr, output : Array[Expr]) -> Unit {
  match e {
    Binary("and", a, b) => {
      and_terms(a, output)
      and_terms(b, output)
    }
    _ => output.push(e)
  }
}

///|
/// Whether a WHERE term of `select` reads none of its FROM items, which SQLite
/// tests before opening any loop.
fn constant_conjunct(select : Selection, scope : Evaluation) -> Bool {
  guard !(select.predicate is Literal(Integer(1L))) else { return false }
  let context = Some(
    selection_source_context(select, readable_scope(scope).nested()),
  ) catch {
    _ => None
  }
  guard context is Some(context) else { return true }
  let masked = {
    ..context,
    row: unreadable_row(context.row),
    forbid_json_inputs: true,
  }
  let terms : Array[Expr] = []
  and_terms(select.predicate, terms)
  terms.any(term => {
    let resolved = Some(
      prepare_apart(() => prepare_expression(term, masked, false, false)),
    ) catch {
      _ => None
    }
    resolved is Some(_)
  })
}

///|
/// Whether SQLite may decline to run FROM item `i` of `select` as a co-routine,
/// and materialize it instead: a RIGHT or FULL JOIN anywhere in the FROM, an
/// outer or CROSS join at or before the item, or an earlier FROM item kept
/// whole. An outer join that the WHERE reduces to an inner one is still
/// counted.
fn possibly_not_coroutine(
  select : Selection,
  i : Int32,
  kept : (Int32) -> Bool,
) -> Bool {
  if select.sources.any(s => s.right == Some(true)) {
    return true
  }
  for k in 1..<(i + 1) {
    // CROSS JOIN is kept as `right: Some(false)`.
    if select.sources[k].left || select.sources[k].right == Some(false) {
      return true
    }
  }
  for k in 0..<i {
    if kept(k) {
      return true
    }
  }
  false
}

///|
fn position_of(positions : Array[CtePosition], name : String) -> CtePosition? {
  let mut found = None
  for p in positions {
    if p.name == name {
      found = Some(p)
    }
  }
  found
}

///|
fn view_body(store : Store, name : String) -> Selection? {
  for object in store.objects {
    if object.kind == "view" &&
      matches_identifier(object.name, name) &&
      object.selection is Some(view) {
      return Some(view)
    }
  }
  None
}

///|
/// Refuse a FROM item of `select` that SQLite computes once because of where it
/// stands (a view named twice in the FROM, or an item that cannot be a
/// co-routine) while it may read a changed table: SQLite fills it when its
/// loop first opens, which depends on the rows before it.
fn check_once_positions(
  select : Selection,
  store : Store,
  plan : OncePlan,
  positions : Array[CtePosition],
) -> Unit {
  let kinds : Array[(Bool, Bool, String?)] = []
  for s in select.sources {
    let name = identifier(s.name)
    if FEATURE_JSON_TABLE && json_table_source(s) {
      kinds.push((false, false, None))
      continue
    }
    match position_of(positions, name) {
      Some(p) => kinds.push((p.kept, p.single, None))
      None =>
        match view_body(store, name) {
          Some(view) => {
            let kept = cte_kept_whole(view, false)
            let single = kept &&
              plan.reads_changing(store, cte_reader([], s.name), [])
            kinds.push((kept, single, Some(name)))
          }
          None => kinds.push((false, false, None))
        }
    }
  }
  for i, source in select.sources {
    let (_, single, view) = kinds[i]
    guard single else { continue }
    let twice = view is Some(v) &&
      select.sources.filter(s => identifier(s.name) == v).length() >= 2
    if twice || possibly_not_coroutine(select, i, k => kinds[k].0) {
      plan.reject(
        if source.name.has_prefix("\u{0}") {
          "FROM subquery " + source.qualifier
        } else {
          source.name
        },
      )
      return
    }
  }
}

///|
/// Which statement CTEs may read a table the statement changes, directly or
/// through the statement CTEs they name.
fn statement_unstable(
  store : Store,
  with_clause : Selection,
  target : String,
  every_table : Bool,
) -> Array[Bool] {
  let names : Map[String, Int32] = Map([])
  for i, c in with_clause.ctes {
    names[identifier(c.0)] = i
  }
  let stops = with_clause.ctes.map(c => (c.0, Stop))
  let unstable = with_clause.ctes.map(c => {
    if every_table {
      store.tables.any(t => {
        selection_reads_table(store, c.1, Some(t.name), stops, 0, [])
      })
    } else {
      selection_reads_table(store, c.1, Some(target), stops, 0, [])
    }
  })
  let mut grown = true
  while grown {
    grown = false
    for i, c in with_clause.ctes {
      if !unstable[i] {
        // A name that a WITH inside the body binds there is not a statement
        // CTE.
        let read : Map[String, Bool] = Map([])
        selection_source_names(c.1, read, shadow=true)
        for name, _ in read {
          if names.get(name) is Some(j) && unstable[j] {
            unstable[i] = true
            grown = true
            break
          }
        }
      }
    }
  }
  unstable
}

///|
/// The SELECTs in `e` given statement CTE bodies (`bodies[i]`), with whether
/// each fills body `i` at its start as far as can be told without a scope.
fn collect_receivers(
  e : Expr,
  names : Array[String],
  bodies : Array[Selection],
  output : Array[Array[CteReceiver]],
) -> Unit {
  expression_each_selection(e, x => {
    selection_receivers(x, names, bodies, output, false)
  })
}

///|
fn selection_receivers(
  select : Selection,
  names : Array[String],
  bodies : Array[Selection],
  output : Array[Array[CteReceiver]],
  locked : Bool,
) -> Unit {
  for c in select.ctes {
    let mut given = false
    for i, body in bodies {
      if physical_equal(body, c.1) {
        given = true
        output[i].push({
          select,
          locked,
          fills: !locked && cte_fills_at_start(select, names[i], None),
        })
      }
    }
    if !given {
      selection_receivers(c.1, names, bodies, output, false)
    }
  }
  for source in select.sources {
    collect_receivers(source.on, names, bodies, output)
  }
  for
    e in select.projections.map(p => p.expression) +
    [select.predicate] +
    select.groups +
    [select.having, select.limit, select.offset] +
    select.orders.map(o => o.expression) {
    collect_receivers(e, names, bodies, output)
  }
  let limited = locked || !(select.limit is Literal(Integer(-1L)))
  for arm in select.compound.unwrap_or([]) {
    selection_receivers(arm.1, names, bodies, output, limited)
  }
}

///|
/// The CTEs of an UPDATE's leading WITH, with their expansions counted over the
/// statement. `early` finish before any write; `late` and RETURNING run
/// between writes.
fn shared_ctes(
  store : Store,
  with_clause : Selection,
  target : String,
  every_table : Bool,
  early : Array[Expr],
  late : Array[Expr],
  returning : Array[Expr],
) -> Array[SharedCte] {
  let n = with_clause.ctes.length()
  let names = with_clause.ctes.map(c => identifier(c.0))
  let bodies = with_clause.ctes.map(c => c.1)
  fn uses(items : Array[Expr], name : String) -> Int32 {
    let mut total = 0
    for e in items {
      total = at_most_two(total + expression_name_uses(e, name, bodies))
    }
    total
  }

  let direct = names.map(name => uses(early + late + returning, name))
  // Nothing reaches a CTE the statement never names.
  let used = direct.any(count => count > 0)
  // inner[j][i]: expansions of CTE i in the body of CTE j.
  let inner = if used {
    bodies.mapi((j, body) => {
      names.mapi((i, name) => {
        if i == j {
          0
        } else {
          selection_name_uses(body, name, skip=bodies)
        }
      })
    })
  } else {
    []
  }
  let counts = direct.copy()
  // Counts only grow and stop at two, so a round that changes none is final.
  let mut changed = used
  while changed {
    changed = false
    for i in 0..<n {
      let mut total = direct[i]
      for j in 0..<n {
        total = at_most_two(total + counts[j] * inner[j][i])
      }
      if total != counts[i] {
        counts[i] = total
        changed = true
      }
    }
  }
  fn reach(items : Array[Expr]) -> Array[Bool] {
    let reached = names.map(name => used && uses(items, name) > 0)
    let mut changed = reached.any(r => r)
    while changed {
      changed = false
      for j in 0..<n {
        if reached[j] {
          for i in 0..<n {
            if inner[j][i] > 0 && !reached[i] {
              reached[i] = true
              changed = true
            }
          }
        }
      }
    }
    reached
  }

  let returned = reach(returning)
  let per_row = reach(late + returning)
  let unstable = statement_unstable(store, with_clause, target, every_table)
  let receivers : Array[Array[CteReceiver]] = names.map(_ => [])
  for e in early + late + returning {
    collect_receivers(e, names, bodies, receivers)
  }
  with_clause.ctes.mapi((i, c) => {
    let recursive = (cte_recursion(c.1, c.0) catch { _ => -1 }) >= 0
    {
      name: c.0,
      body: c.1,
      kept: cte_kept_whole(c.1, recursive),
      multiple: counts[i] >= 2 || returned[i],
      per_row: per_row[i],
      unstable: unstable[i],
      receivers: receivers[i],
      independent: true,
    }
  })
}

///|
fn cte_once_frame(store : Store, body : Selection) -> OnceFrame? {
  let frames = store.triggers.frames
  for frame in frames.onces {
    if frame.cte is Some(cte) &&
      physical_equal(cte, body) &&
      same_views(frame.views, frames.views) {
      return Some(frame)
    }
  }
  None
}

///|
/// A CTE of the SELECT now running: its statement-once result if registered,
/// otherwise a fresh evaluation.
fn statement_cte(
  owner : Selection,
  name : String,
  body : Selection,
  ctx : Evaluation,
  evaluated~ : Selection? = None,
  scope~ : OrderJudge? = None,
) -> Relation raise SqlError {
  // `evaluated` is the body as its reference runs it (`derived_order`); the
  // once frame stays the body's.
  let query = evaluated.unwrap_or(body)
  if CAP_EXPRESSION_SUBQUERY && cte_once_frame(ctx.store, body) is Some(frame) {
    match frame.relation {
      Some(relation) => return relation
      None => {
        let relation = execute_cte(owner, name, query, ctx, scope~)
        frame.relation = Some(relation)
        return relation
      }
    }
  }
  execute_cte(owner, name, query, ctx, scope~)
}
