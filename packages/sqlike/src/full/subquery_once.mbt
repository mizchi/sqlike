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
/// Register the statement's once-evaluated subqueries. A correlated subquery
/// (or a per-row RETURNING one) still runs its own independent subqueries once.
/// `visible` are the CTEs of enclosing correlated SELECTs, innermost last.
fn register_once_subqueries(
  e : Expr,
  scope : Evaluation,
  output : Array[OnceFrame],
  returning_target~ : String? = None,
  top~ : Bool = true,
  views~ : Array[Source] = [],
  visible~ : Array[(String, CteRead)] = [],
) -> Unit {
  guard CAP_EXPRESSION_SUBQUERY else { return }
  fn visit(x : Expr) {
    register_once_subqueries(
      x,
      scope,
      output,
      returning_target~,
      top~,
      views~,
      visible~,
    )
  }
  fn selection(select : Selection) {
    register_once_selection(
      e, select, scope, output, returning_target, top, views, visible,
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
  output : Array[OnceFrame],
  returning_target : String?,
  top : Bool,
  views : Array[Source],
  visible : Array[(String, CteRead)],
) -> Unit {
  let per_row = returning_target is Some(target) &&
    final_arm_reads(select, target)
  if !per_row &&
    independent_subquery(select, scope) &&
    !reads_dependent_cte(scope.store, select, visible) {
    output.push({ expression: e, relation: None, top, views, })
    return
  }
  register_once_body(select, scope, output, returning_target, views, visible)
}

///|
/// The independent subqueries inside a SELECT that itself runs per row: its
/// CTEs and FROM subqueries (each seeing the CTEs before it), its clauses, its
/// ORDER BY (where result aliases come first), and the views it reads. A CTE
/// computed from the target row is resolved but marks what reads it per row.
fn register_once_body(
  select : Selection,
  scope : Evaluation,
  output : Array[OnceFrame],
  returning_target : String?,
  views : Array[Source],
  visible : Array[(String, CteRead)],
) -> Unit {
  guard scope.depth <= 16 else { return }
  let ctes = Map(scope.ctes.to_array())
  let visible = visible.copy()
  if CAP_QUERY_CTE {
    for cte in select.ctes {
      let (name, body) = cte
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
      register_once_body(
        body,
        body_scope,
        output,
        returning_target,
        views,
        visible + working,
      )
      let independent = independent_subquery(body, body_scope) &&
        !reads_dependent_cte(
          scope.store,
          body,
          visible + (if recursive { [(name, Stop)] } else { [] }),
        )
      ctes[identifier(name)] = relation
      visible.push((name, if independent { Stop } else { Poison }))
    }
  }
  // The arm prepares its own CTEs again over the enclosing ones, in order.
  register_once_arm(select, scope, output, returning_target, views, visible)
  let scope = { ..scope, ctes, }
  if CAP_QUERY_COMPOUND {
    for arm in select.compound.unwrap_or([]) {
      register_once_body(arm.1, scope, output, returning_target, views, visible)
    }
  }
}

///|
fn register_once_arm(
  arm : Selection,
  scope : Evaluation,
  output : Array[OnceFrame],
  returning_target : String?,
  views : Array[Source],
  visible : Array[(String, CteRead)],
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
          output,
          returning_target,
          views + [source],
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
      output,
      returning_target~,
      top=false,
      views~,
      visible~,
    )
  }
  for o in arm.orders {
    register_once_subqueries(
      o.expression,
      ordering,
      output,
      returning_target~,
      top=false,
      views~,
      visible~,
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
  output : Array[OnceFrame],
  returning_target~ : String? = None,
) -> Unit {
  for e in expressions {
    register_once_subqueries(e, scope, output, returning_target~)
  }
}

///|
/// Frames for one INSERT / UPDATE / DELETE execution. `body` is WHERE, SET and
/// UPSERT expressions; RETURNING keeps per-row subqueries that read the target.
fn data_statement_frames(
  store : Store,
  params : Array[Value],
  row : Environment,
  body : Array[Expr],
  returning : Array[Expr],
  target : String,
  budget : InCacheBudget,
  returning_row~ : Environment? = None,
) -> StatementFrames {
  guard CAP_EXPRESSION_SUBQUERY &&
    (body.any(has_subquery) || returning.any(has_subquery)) else {
    return no_statement_frames()
  }
  let scope = once_scope(store, params, row)
  let onces : Array[OnceFrame] = []
  once_frames(body, scope, onces)
  // An aliased UPDATE's RETURNING names its target by the table name.
  let returning_scope = match returning_row {
    Some(other) => once_scope(store, params, other)
    None => scope
  }
  once_frames(returning, returning_scope, onces, returning_target=Some(target))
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
  if once_frame(ctx.store, expression) is Some(frame) {
    return once_relation(frame, select, ctx, existence)
  }
  select_relation_in(select, ctx.nested(), existence)
}
