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
}

///|
priv struct StatementFrames {
  onces : Array[OnceFrame]
  in_selects : Array[InSelectFrame]
}

///|
fn no_statement_frames() -> StatementFrames {
  { onces: [], in_selects: [], }
}

///|
fn unreadable_row(row : Environment) -> Environment {
  row.map(b => { ..b, readable: false, })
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
fn register_once_subqueries(
  e : Expr,
  scope : Evaluation,
  output : Array[OnceFrame],
  returning_target~ : String? = None,
  top~ : Bool = true,
) -> Unit {
  guard CAP_EXPRESSION_SUBQUERY else { return }
  fn visit(x : Expr) {
    register_once_subqueries(x, scope, output, returning_target~, top~)
  }
  match e {
    InSelect(left, select) => {
      visit(left)
      register_once_selection(e, select, scope, output, returning_target, top)
    }
    ScalarSelect(select) | Exists(select) =>
      register_once_selection(e, select, scope, output, returning_target, top)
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
) -> Unit {
  let per_row = returning_target is Some(target) &&
    final_arm_reads(select, target)
  if !per_row && independent_subquery(select, scope) {
    output.push({ expression: e, relation: None, top, })
    return
  }
  register_once_body(select, scope, output, returning_target)
}

///|
/// The independent subqueries inside a SELECT that itself runs per row: its
/// clauses, its ORDER BY (where result aliases come first), and the bodies of
/// its CTEs, FROM subqueries and views, each in the scope it is evaluated in.
/// A view that a CTE shadows only adds frames that are never read.
fn register_once_body(
  select : Selection,
  scope : Evaluation,
  output : Array[OnceFrame],
  returning_target : String?,
) -> Unit {
  guard scope.depth <= 16 else { return }
  if CAP_QUERY_CTE {
    for cte in select.ctes {
      register_once_body(cte.1, scope, output, returning_target)
    }
  }
  // Inner subqueries are checked against this SELECT's sources as well, so a
  // name it would shadow cannot pass as a NEW/OLD reference.
  let arms = [select] +
    (if CAP_QUERY_COMPOUND {
      select.compound.map(a => a.map(p => p.1)).unwrap_or([])
    } else {
      []
    })
  for arm in arms {
    let inner = Some(selection_source_context(arm, scope.nested())) catch {
      _ => None
    }
    guard inner is Some(inner) else { continue }
    for source in arm.sources {
      for object in scope.store.objects {
        if object.kind == "view" &&
          matches_identifier(object.name, identifier(source.name)) &&
          object.selection is Some(view) {
          let view_scope = {
            ..evaluation(scope.store, scope.params, []),
            depth: scope.depth + 1,
          }
          register_once_body(view, view_scope, output, returning_target)
        }
      }
    }
    // A CTE of a correlated SELECT may read its row, so no inner scope sees it.
    let inner = { ..inner, row: unreadable_row(inner.row), ctes: Map([]), }
    let aliases = unreadable_row(
      arm.projections.map(p => binding(p.label, Null)),
    )
    let ordering = { ..inner, row: aliases + inner.row, }
    for x in selection_expressions(arm) {
      register_once_subqueries(x, inner, output, returning_target~, top=false)
    }
    for o in arm.orders {
      register_once_subqueries(
        o.expression,
        ordering,
        output,
        returning_target~,
        top=false,
      )
    }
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
) -> StatementFrames {
  guard CAP_EXPRESSION_SUBQUERY &&
    (body.any(has_subquery) || returning.any(has_subquery)) else {
    return no_statement_frames()
  }
  let scope = once_scope(store, params, row)
  let onces : Array[OnceFrame] = []
  once_frames(body, scope, onces)
  once_frames(returning, scope, onces, returning_target=Some(target))
  {
    onces,
    in_selects: if OPT_IN_SELECT_LOOKUP && CAP_QUERY_IN_SELECT {
      statement_in_select_frames(onces, evaluation(store, params, row), budget)
    } else {
      []
    },
  }
}

///|
/// Whether evaluating `e` may read `target` through a subquery, a view, a CTE
/// or a FROM subquery. `ctes` are the CTEs in scope, innermost last; only the
/// ones a FROM names are followed. Unsure cases answer true.
fn expression_reads_table(
  store : Store,
  e : Expr,
  target : String,
  ctes : Array[(String, Selection)],
  depth : Int32,
) -> Bool {
  fn visit(x : Expr) {
    expression_reads_table(store, x, target, ctes, depth)
  }
  match e {
    InSelect(left, select) =>
      visit(left) ||
      selection_reads_table(store, select, target, ctes, depth + 1)
    ScalarSelect(select) | Exists(select) =>
      selection_reads_table(store, select, target, ctes, depth + 1)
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
  target : String,
  ctes : Array[(String, Selection)],
  depth : Int32,
) -> Bool {
  guard depth <= 32 else { return true }
  let ctes = ctes + select.ctes
  for source in select.sources {
    let name = identifier(source.name)
    if FEATURE_JSON_TABLE && json_table_source(source) {
      continue
    }
    let mut cte = -1
    for i, c in ctes {
      if identifier(c.0) == name {
        cte = i
      }
    }
    if cte >= 0 {
      // The body does not see itself: a recursive reference ends the walk.
      let scope = ctes.mapi((i, c) => (if i == cte { "" } else { c.0 }, c.1))
      if selection_reads_table(store, ctes[cte].1, target, scope, depth + 1) {
        return true
      }
      continue
    }
    if name == identifier(target) {
      return true
    }
    for object in store.objects {
      if object.kind == "view" &&
        matches_identifier(object.name, name) &&
        object.selection is Some(view) &&
        selection_reads_table(store, view, target, [], depth + 1) {
        return true
      }
    }
  }
  for e in selection_expressions(select) + select.orders.map(o => o.expression) {
    if expression_reads_table(store, e, target, ctes, depth) {
      return true
    }
  }
  for arm in select.compound.unwrap_or([]) {
    if selection_reads_table(store, arm.1, target, ctes, depth + 1) {
      return true
    }
  }
  false
}

///|
fn once_frame(store : Store, expression : Expr) -> OnceFrame? {
  for frame in store.triggers.frames.onces {
    if physical_equal(frame.expression, expression) {
      return Some(frame)
    }
  }
  None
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
