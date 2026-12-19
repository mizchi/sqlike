///|
/// An expression of an enclosing SELECT that a subquery reads, as SQLite
/// resolves it before the subquery runs (resolveSelectStep):
/// `Call("$outer", [levels, tag, expression])`. `levels` counts the subqueries
/// between the reading SELECT and the one whose scope evaluates `expression`
/// (0: the SELECT itself, for a copy placed in its own clause). A tag of 0 or
/// more marks an aggregate that SQLite gives that SELECT
/// (sqlite3ReferencesSrcList) and keys its value within a group; -1 is a copy
/// of a result column read by AS name where no aggregate may stand, -2 one in
/// HAVING.
fn outer_call(levels : Int32, tag : Int32, e : Expr) -> Expr {
  Call("$outer", [
    Literal(Integer(levels.to_int64())),
    Literal(Integer(tag.to_int64())),
    e,
  ])
}

///|
/// The scope of the SELECT `levels` subqueries out of `ctx`, with its row as
/// `ctx` reads it. Its AS names are not visible: the expression stands where
/// a result column does.
fn outer_scope(ctx : Evaluation, levels : Int32) -> Evaluation raise SqlError {
  let scope = if levels == 0 {
    ctx
  } else {
    guard levels > 0 &&
      levels <= ctx.outer.length() &&
      levels <= ctx.outer_scopes.length() else {
      fail("unsupported SQL: outer reference")
    }
    {
      ..ctx.outer_scopes[levels - 1],
      row: ctx.outer[levels - 1],
      outer: ctx.outer[levels:].to_owned(),
      outer_scopes: ctx.outer_scopes[levels:].to_owned(),
    }
  }
  let own = scope.outer.length()
  if scope.result_names.iter().any(entry => entry.0 == own) {
    {
      ..scope,
      result_names: scope.result_names.filter(entry => entry.0 != own),
    }
  } else {
    scope
  }
}

///|
/// The scope `$outer` resolves its expression in. A probe of a group's values
/// (`keyed`) leaves that SELECT's row unreadable, but the expression is part
/// of that SELECT: an aggregate reads every row of the group, and a copy of a
/// result column is checked with the SELECT's own output
/// (`validate_grouped_selection`). Rows further out stay as the probe left
/// them.
fn outer_reading(
  ctx : Evaluation,
  levels : Int64,
  _tag : Int64,
) -> Evaluation raise SqlError {
  let scope = outer_scope(ctx, levels.to_int())
  if levels != 0L && output_probes.val > 0 {
    { ..scope, row: scope.row.map(b => { ..b, readable: true, }), }
  } else {
    scope
  }
}

///|
/// The value of `$outer`. An aggregate is computed once for each group of the
/// SELECT that owns it, however many rows of the subquery read it.
fn evaluate_outer(
  levels : Int32,
  tag : Int32,
  e : Expr,
  ctx : Evaluation,
) -> Value raise SqlError {
  let scope = outer_scope(ctx, levels)
  guard tag >= 0 && scope.group is Some(_) else { return evaluate(e, scope) }
  let key = "$outer:" + tag.to_string()
  match scope.window_values.get(key) {
    Some(value) => value
    None => {
      let value = evaluate(e, scope)
      scope.window_values[key] = value
      value
    }
  }
}

///|
/// Resolve `$outer` where it is read.
fn prepare_outer(
  levels : Int64,
  tag : Int64,
  e : Expr,
  ctx : Evaluation,
  aggregates : Bool,
  windows : Bool,
) -> Unit raise SqlError {
  let scope = outer_reading(ctx, levels, tag)
  if levels == 0L {
    prepare_expression(e, scope, aggregates, windows)
  } else {
    prepare_expression(e, scope, tag >= 0L || tag == -2L, false)
  }
}

///|
/// Whether any SELECT has had an aggregate lifted into it. Until one has, the
/// aggregate checks do not search subqueries for lifted aggregates.
let outer_lifts : Ref[Bool] = Ref(false)

///|
/// The aggregates lifted into the SELECT `level` subqueries out of `s`, or
/// (`copies`) the copies of its result columns that its HAVING reads.
fn lifted_aggregates(
  s : Selection,
  level : Int32,
  out : Array[Expr],
  copies~ : Bool = false,
) -> Unit {
  fn expression(e : Expr) -> Unit {
    lifted_expression_aggregates(e, level, out, copies~)
  }

  for p in s.projections {
    expression(p.expression)
  }
  expression(s.predicate)
  for g in s.groups {
    expression(g)
  }
  expression(s.having)
  for o in s.orders {
    expression(o.expression)
  }
  for source in s.sources {
    if !(FEATURE_JSON_TABLE && json_table_source(source)) {
      expression(source.on)
    }
  }
  for c in s.ctes {
    lifted_aggregates(c.1, level, out, copies~)
  }
  for arm in s.compound.unwrap_or([]) {
    lifted_aggregates(arm.1, level, out, copies~)
  }
}

///|
/// The aggregates lifted from the subqueries of `e` into the SELECT `level`
/// subqueries out of `e`'s.
fn lifted_expression_aggregates(
  e : Expr,
  level : Int32,
  out : Array[Expr],
  copies~ : Bool = false,
) -> Unit {
  fn go(x : Expr) -> Unit {
    lifted_expression_aggregates(x, level, out, copies~)
  }

  match e {
    Call("$outer", [Literal(Integer(l)), Literal(Integer(tag)), x]) =>
      if l.to_int() == level && (if copies { tag == -2L } else { tag >= 0L }) {
        out.push(x)
      }
    ScalarSelect(s) | Exists(s) => lifted_aggregates(s, level + 1, out, copies~)
    InSelect(x, s) => {
      go(x)
      lifted_aggregates(s, level + 1, out, copies~)
    }
    Unary(_, x) | Cast(x, _) | Collate(x, _) => go(x)
    Binary(_, a, b) => {
      go(a)
      go(b)
    }
    Between(a, b, c) => {
      go(a)
      go(b)
      go(c)
    }
    Call(_, args) =>
      for x in args {
        go(x)
      }
    Case(base, arms, other) => {
      if base is Some(x) {
        go(x)
      }
      for arm in arms {
        go(arm.0)
        go(arm.1)
      }
      go(other)
    }
    Window(_, args, partitions, orders, _) => {
      for x in args + partitions {
        go(x)
      }
      for o in orders {
        go(o.expression)
      }
    }
    RowNumber(orders) =>
      for o in orders {
        go(o.expression)
      }
    _ => ()
  }
}

///|
/// The aggregates lifted from the subqueries of `e` into `e`'s own SELECT.
fn subquery_lifted_aggregates(e : Expr) -> Array[Expr] {
  let out : Array[Expr] = []
  if outer_lifts.val {
    match e {
      ScalarSelect(s) | Exists(s) | InSelect(_, s) =>
        lifted_aggregates(s, 1, out)
      _ => ()
    }
  }
  out
}

///|
/// The aggregates lifted into `select` from the subqueries of its clauses.
fn selection_lifted_aggregates(select : Selection) -> Array[Expr] {
  let out : Array[Expr] = []
  if outer_lifts.val {
    lifted_aggregates(select, 0, out)
  }
  out
}

///|
/// The copies of `select`'s result columns that subqueries of its HAVING
/// read by AS name; they are part of its aggregate output.
fn having_lifted_copies(select : Selection) -> Array[Expr] {
  let out : Array[Expr] = []
  if outer_lifts.val {
    lifted_expression_aggregates(select.having, 0, out, copies=true)
  }
  out
}

///|
/// The name of the first aggregate function of `e` outside its subqueries.
fn first_aggregate_name(e : Expr) -> String? {
  match e {
    Call("$outer", _) => None
    Call(name, args) =>
      if aggregate_name(name, args.length()) {
        Some(name)
      } else {
        args.iter().filter_map(first_aggregate_name).next()
      }
    Unary(_, x) | Cast(x, _) | Collate(x, _) | InSelect(x, _) =>
      first_aggregate_name(x)
    Binary(_, a, b) => [a, b].iter().filter_map(first_aggregate_name).next()
    Between(a, b, c) => [a, b, c].iter().filter_map(first_aggregate_name).next()
    Case(base, arms, other) => {
      let parts = base.map(x => [x]).unwrap_or([])
      for arm in arms {
        parts.push(arm.0)
        parts.push(arm.1)
      }
      parts.push(other)
      parts.iter().filter_map(first_aggregate_name).next()
    }
    _ => None
  }
}

///|
/// Where a name or aggregate stands within its SELECT, for what SQLite lets it
/// read: WHERE, ON and GROUP BY allow no aggregate.
priv enum LiftClause {
  Output
  Condition
  Having
  Order
}

///|
/// Whether an aggregate may stand in the clause (NC_AllowAgg).
fn LiftClause::aggregates(self : LiftClause) -> Bool {
  match self {
    Output | Having | Order => true
    Condition => false
  }
}

///|
/// A SELECT between a subquery's name and the SELECT whose names are lifted:
/// the columns of its FROM, and its AS names where the name stands in a clause
/// that reads them (lookupName).
priv struct LiftLevel {
  row : Environment
  aliases : Array[(String, Projection)]
}

///|
/// Where `q.n` resolves from the innermost SELECT of `chain`: the FROM of a
/// level, or (`true`) an AS name of one; None past the last.
fn lift_name(
  chain : Array[LiftLevel],
  q : String,
  n : String,
) -> (Int32, Bool)? {
  let key = identifier(n)
  for i, level in chain {
    let found = try (find_binding(level.row, q, n) is Some(_)) catch {
      _ => true
    }
    if found {
      return Some((i, false))
    }
    if q == "" && level.aliases.iter().any(a => a.0 == key) {
      return Some((i, true))
    }
  }
  None
}

///|
/// The levels of `chain` past its `skip` innermost ones that `e` reads, each
/// less `skip`; past the last when it reads a column further out. False when
/// it reads what lifting does not follow: an AS name of such a level, an
/// expression already lifted, a window, or a subquery with CTEs, compound arms
/// or a table-valued source.
fn lift_references(
  e : Expr,
  chain : Array[LiftLevel],
  ctx : Evaluation,
  skip : Int32,
  refs : Array[Int32],
) -> Bool {
  fn go(x : Expr) -> Bool {
    lift_references(x, chain, ctx, skip, refs)
  }

  fn name(q : String, n : String, literal : Bool) -> Bool {
    match lift_name(chain, q, n) {
      Some((i, false)) => {
        if i >= skip {
          refs.push(i - skip)
        }
        true
      }
      Some((i, true)) => i < skip
      None => {
        if !literal {
          refs.push(chain.length() - skip)
        }
        true
      }
    }
  }

  fn selection(s : Selection) -> Bool {
    guard s.ctes.is_empty() &&
      s.compound is None &&
      !s.sources
      .iter()
      .any(source => FEATURE_JSON_TABLE && json_table_source(source)) else {
      return false
    }
    let base = selection_source_context(s, ctx.nested(), conditions=false) catch {
      _ => return false
    }
    let seen : Array[LiftLevel] = [{ row: base.row, aliases: [], }] + chain
    let named : Array[LiftLevel] = [
        { row: base.row, aliases: result_aliases(s), },
      ] +
      chain
    fn sub(x : Expr, levels : Array[LiftLevel]) -> Bool {
      lift_references(x, levels, base, skip + 1, refs)
    }

    s.projections.iter().all(p => sub(p.expression, seen)) &&
    sub(s.predicate, named) &&
    s.groups.iter().all(g => sub(g, named)) &&
    sub(s.having, named) &&
    s.orders.iter().all(o => sub(o.expression, named)) &&
    s.sources.iter().all(source => sub(source.on, named))
  }

  match e {
    Column(q, n) => name(q, n, false)
    TruthLiteral(v) => name("", if v { "true" } else { "false" }, true)
    Literal(_) | Parameter(_) | CurrentTime(_) | Star(_) => true
    ScalarSelect(s) | Exists(s) => selection(s)
    InSelect(x, s) => go(x) && selection(s)
    Unary(_, x) | Cast(x, _) | Collate(x, _) => go(x)
    Binary(_, a, b) => go(a) && go(b)
    Between(a, b, c) => go(a) && go(b) && go(c)
    Call("$outer", _) => false
    Call(_, args) => args.iter().all(go)
    Case(base, arms, other) =>
      base.map(go).unwrap_or(true) &&
      arms.iter().all(arm => go(arm.0) && go(arm.1)) &&
      go(other)
    Window(_, _, _, _, _) | RowNumber(_) => false
  }
}

///|
/// Lifting into one SELECT: its AS names, the clause of it being walked, and
/// whether aggregates are lifted from that clause.
priv struct OuterLift {
  aliases : Array[(String, Projection)]
  mut clause : LiftClause
  mut aggregates : Bool
  // Where the lifting SELECT may hold no aggregate, the error SQLite reports
  // for one given to it: 1 "misuse of aggregate" (codegen), 2 the GROUP BY
  // check of resolveSelectStep; 0 where it may.
  mut misuse : Int32
  mut next : Int32
}

///|
/// `e`, a part of the SELECT at `chain[0]`, `levels` subqueries inside the
/// lifting SELECT, with each name that resolves to an AS name of the lifting
/// SELECT, and each aggregate that SQLite gives it, replaced by `$outer`.
/// `inside` is 1 within an aggregate's arguments of the lifting SELECT, 2
/// within one of a SELECT between or a window, where an aggregate given to
/// the lifting SELECT is not lifted. An unchanged expression is returned as
/// it is.
fn OuterLift::expression(
  self : OuterLift,
  e : Expr,
  chain : Array[LiftLevel],
  levels : Int32,
  ctx : Evaluation,
  clause : LiftClause,
  inside : Int32,
) -> Expr {
  fn go(x : Expr) -> Expr {
    self.expression(x, chain, levels, ctx, clause, inside)
  }

  fn all(xs : Array[Expr], f : (Expr) -> Expr) -> Array[Expr]? {
    let ys = xs.map(f)
    if ys.iter().zip(xs.iter()).all(pair => physical_equal(pair.0, pair.1)) {
      None
    } else {
      Some(ys)
    }
  }

  fn aliased(name : String) -> Expr? {
    guard levels > 0 &&
      lift_name(chain, "", name) is Some((i, true)) &&
      i == chain.length() - 1 else {
      return None
    }
    let key = identifier(name)
    guard self.aliases.iter().find_first(a => a.0 == key) is Some((_, target)) else {
      return None
    }
    if FEATURE_WINDOWS && first_window_name(target.expression) is Some(_) {
      return Some(Call("$aliased-window", [Literal(Text(target.label))]))
    }
    // A row value is left to the existing rejection.
    if FEATURE_ROW_VALUES && row_value_expression(target.expression) {
      return None
    }
    // A copy of an aggregate where none may stand: SQLite fails as it codes
    // it, which an EXISTS never does for its result columns.
    if !(self.clause is Having) &&
      first_aggregate_name(target.expression) is Some(f) {
      if inside == 2 {
        return None
      }
      return Some(
        Call("$misused-aggregate", [
          Literal(Text("misuse of aggregate: " + f + "()")),
        ]),
      )
    }
    Some(
      outer_call(
        levels,
        if self.clause is Having {
          -2
        } else {
          -1
        },
        target.expression,
      ),
    )
  }

  fn subquery(s : Selection, exists : Bool) -> Selection {
    self.selection(s, chain, levels + 1, ctx.nested(), inside, exists~)
  }

  match e {
    Column("", n) => aliased(n).unwrap_or(e)
    TruthLiteral(v) => aliased(if v { "true" } else { "false" }).unwrap_or(e)
    Call("$outer", _) => e
    Call(name, args) => {
      let aggregated = aggregate_name(name, args.length())
      if aggregated &&
        levels > 0 &&
        self.aggregates &&
        inside != 2 &&
        clause.aggregates() {
        let refs : Array[Int32] = []
        let target = chain.length() - 1
        if args.iter().all(a => lift_references(a, chain, ctx, 0, refs)) &&
          refs.contains(target) &&
          refs.iter().all(r => r >= target) {
          // SQLite gives it to the lifting SELECT, where it cannot stand.
          if inside == 1 || self.misuse == 1 {
            return Call("$misused-aggregate", [
              Literal(Text("misuse of aggregate: " + name + "()")),
            ])
          }
          if self.misuse == 2 {
            return Call("$misused-aggregate", [
              Literal(
                Text(
                  "aggregate functions are not allowed in the GROUP BY clause",
                ),
              ),
            ])
          }
          let tag = self.next
          self.next += 1
          outer_lifts.val = true
          return outer_call(levels, tag, e)
        }
      }
      let inner = if inside != 0 || !aggregated {
        inside
      } else if levels == 0 {
        1
      } else {
        2
      }
      match
        all(args, x => self.expression(x, chain, levels, ctx, clause, inner)) {
        Some(ys) => Call(name, ys)
        None => e
      }
    }
    ScalarSelect(s) => {
      let t = subquery(s, false)
      if physical_equal(t, s) {
        e
      } else {
        ScalarSelect(t)
      }
    }
    Exists(s) => {
      let t = subquery(s, true)
      if physical_equal(t, s) {
        e
      } else {
        Exists(t)
      }
    }
    InSelect(x, s) => {
      let y = go(x)
      let t = subquery(s, false)
      if physical_equal(y, x) && physical_equal(t, s) {
        e
      } else {
        InSelect(y, t)
      }
    }
    Unary(op, x) => {
      let y = go(x)
      if physical_equal(y, x) {
        e
      } else {
        Unary(op, y)
      }
    }
    Cast(x, t) => {
      let y = go(x)
      if physical_equal(y, x) {
        e
      } else {
        Cast(y, t)
      }
    }
    Collate(x, c) => {
      let y = go(x)
      if physical_equal(y, x) {
        e
      } else {
        Collate(y, c)
      }
    }
    Binary(op, a, b) => {
      let x = go(a)
      let y = go(b)
      if physical_equal(x, a) && physical_equal(y, b) {
        e
      } else {
        Binary(op, x, y)
      }
    }
    Between(a, b, c) => {
      let x = go(a)
      let y = go(b)
      let z = go(c)
      if physical_equal(x, a) && physical_equal(y, b) && physical_equal(z, c) {
        e
      } else {
        Between(x, y, z)
      }
    }
    Case(base, arms, other) => {
      let base2 = base.map(go)
      let arms2 = arms.map(arm => (go(arm.0), go(arm.1)))
      let other2 = go(other)
      let same = (match (base, base2) {
          (Some(a), Some(b)) => physical_equal(a, b)
          _ => true
        }) &&
        arms2
        .iter()
        .zip(arms.iter())
        .all(pair => {
          physical_equal(pair.0.0, pair.1.0) &&
          physical_equal(pair.0.1, pair.1.1)
        }) &&
        physical_equal(other2, other)
      if same {
        e
      } else {
        Case(base2, arms2, other2)
      }
    }
    Window(name, args, partitions, orders, frame) => {
      fn inner(x : Expr) -> Expr {
        self.expression(x, chain, levels, ctx, clause, 2)
      }

      let args2 = all(args, inner)
      let partitions2 = all(partitions, inner)
      let orders2 = orders.map(o => {
        let x = inner(o.expression)
        if physical_equal(x, o.expression) {
          o
        } else {
          { ..o, expression: x, }
        }
      })
      if args2 is None &&
        partitions2 is None &&
        orders2.iter().zip(orders.iter()).all(p => physical_equal(p.0, p.1)) {
        e
      } else {
        Window(
          name,
          args2.unwrap_or(args),
          partitions2.unwrap_or(partitions),
          orders2,
          frame,
        )
      }
    }
    _ => e
  }
}

///|
/// `s`, a subquery `levels` deep in the lifting SELECT that runs in `ctx`, with
/// its names and aggregates lifted. Its FROM subqueries and views read no
/// enclosing row and are left alone; its CTEs and compound arms run where it
/// does. A subquery whose FROM fails to resolve is left for preparation to
/// report.
fn OuterLift::selection(
  self : OuterLift,
  s : Selection,
  parent : Array[LiftLevel],
  levels : Int32,
  ctx : Evaluation,
  inside : Int32,
  exists~ : Bool = false,
) -> Selection {
  let base = selection_source_context(s, ctx, conditions=false) catch {
    _ => return s
  }
  let seen : Array[LiftLevel] = [{ row: base.row, aliases: [], }] + parent
  let named : Array[LiftLevel] = [
      { row: base.row, aliases: result_aliases(s), },
    ] +
    parent
  let changed = Ref(false)
  fn each(
    x : Expr,
    chain : Array[LiftLevel],
    clause : LiftClause,
    inside : Int32,
  ) -> Expr {
    let y = self.expression(x, chain, levels, base, clause, inside)
    if !physical_equal(x, y) {
      changed.val = true
    }
    y
  }

  // An EXISTS never computes its result columns (SRT_Exists), so SQLite
  // reports no misuse of an aggregate there; it is not lifted.
  let output = if exists && self.misuse != 0 { 2 } else { inside }
  let projections = s.projections.map(p => {
    let x = each(p.expression, seen, Output, output)
    if physical_equal(x, p.expression) {
      p
    } else {
      { ..p, expression: x, }
    }
  })
  let predicate = each(s.predicate, named, Condition, inside)
  let groups = s.groups.map(g => each(g, named, Condition, inside))
  let having = each(s.having, named, Having, inside)
  let sources = s.sources.map(source => {
    if FEATURE_JSON_TABLE && json_table_source(source) {
      source
    } else {
      let on = each(source.on, named, Condition, inside)
      if physical_equal(on, source.on) {
        source
      } else {
        { ..source, on, }
      }
    }
  })
  let orders = s.orders.map(o => {
    let x = each(o.expression, named, Order, inside)
    if physical_equal(x, o.expression) {
      o
    } else {
      { ..o, expression: x, }
    }
  })
  let scope = { ..ctx, ctes: base.ctes, }
  let ctes = s.ctes.map(c => {
    let body = self.selection(
      c.1,
      parent,
      levels,
      { ..scope, depth: ctx.depth + 1, },
      inside,
    )
    if !physical_equal(body, c.1) {
      changed.val = true
    }
    (c.0, body)
  })
  let compound = s.compound.map(arms => {
    arms.map(arm => {
      let body = self.selection(arm.1, parent, levels, scope, inside, exists~)
      if !physical_equal(body, arm.1) {
        changed.val = true
      }
      (arm.0, body)
    })
  })
  if !changed.val {
    return s
  }
  {
    ..s,
    projections,
    predicate,
    groups,
    having,
    sources,
    orders,
    ctes,
    compound,
  }
}

///|
/// Whether a subquery of `e` names `aliases` unqualified anywhere.
fn subquery_names_alias(
  e : Expr,
  aliases : Array[(String, Projection)],
) -> Bool {
  let found = Ref(false)
  fn name(n : String) -> Unit {
    let key = identifier(n)
    if aliases.iter().any(a => a.0 == key) {
      found.val = true
    }
  }

  fn expression(x : Expr, deep : Bool) -> Unit {
    walk_lift_candidates(x, deep, (n, inside) => if inside { name(n) }, _ => ())
  }

  expression(e, false)
  found.val
}

///|
/// Whether a subquery of `e` holds an aggregate call.
fn subquery_aggregates(e : Expr) -> Bool {
  let found = Ref(false)
  walk_lift_candidates(e, false, (_, _) => (), inside => {
    if inside {
      found.val = true
    }
  })
  found.val
}

///|
/// Visit the unqualified names and aggregate calls of `e`, each with whether
/// it stands in a subquery (`deep` once inside one).
fn walk_lift_candidates(
  e : Expr,
  deep : Bool,
  name : (String, Bool) -> Unit,
  aggregate : (Bool) -> Unit,
) -> Unit {
  fn go(x : Expr) -> Unit {
    walk_lift_candidates(x, deep, name, aggregate)
  }

  fn selection(s : Selection, aggregate : (Bool) -> Unit) -> Unit {
    fn sub(x : Expr) -> Unit {
      walk_lift_candidates(x, true, name, aggregate)
    }

    for p in s.projections {
      sub(p.expression)
    }
    sub(s.predicate)
    for g in s.groups {
      sub(g)
    }
    sub(s.having)
    for o in s.orders {
      sub(o.expression)
    }
    for source in s.sources {
      if !(FEATURE_JSON_TABLE && json_table_source(source)) {
        sub(source.on)
      }
    }
    // A CTE body or FROM subquery is prepared before anything in it is
    // lifted, so an aggregate there is never given to an enclosing SELECT
    // (one that reads an enclosing row is rejected), and a local one must not
    // start a lift walk that prepares the body a second time.
    for c in s.ctes {
      selection(c.1, _ => ())
    }
    for arm in s.compound.unwrap_or([]) {
      selection(arm.1, aggregate)
    }
  }

  match e {
    Column("", n) => name(n, deep)
    TruthLiteral(v) => name(if v { "true" } else { "false" }, deep)
    Call("$outer", _) => ()
    ScalarSelect(s) | Exists(s) => selection(s, aggregate)
    InSelect(x, s) => {
      go(x)
      selection(s, aggregate)
    }
    Unary(_, x) | Cast(x, _) | Collate(x, _) => go(x)
    Binary(_, a, b) => {
      go(a)
      go(b)
    }
    Between(a, b, c) => {
      go(a)
      go(b)
      go(c)
    }
    Call(f, args) => {
      if aggregate_name(f, args.length()) {
        aggregate(deep)
      }
      for x in args {
        go(x)
      }
    }
    Case(base, arms, other) => {
      if base is Some(x) {
        go(x)
      }
      for arm in arms {
        go(arm.0)
        go(arm.1)
      }
      go(other)
    }
    Window(_, args, partitions, orders, _) => {
      for x in args + partitions {
        go(x)
      }
      for o in orders {
        go(o.expression)
      }
    }
    RowNumber(orders) =>
      for o in orders {
        go(o.expression)
      }
    _ => ()
  }
}

///|
/// `select` with what its subqueries read of it lifted as SQLite resolves it
/// (resolveSelectStep): a name in a subquery of WHERE, ON, GROUP BY or HAVING
/// that no FROM clause between has and that is an AS name of `select` reads
/// that result column (lookupName); an aggregate in a subquery whose
/// arguments read columns of `select` and of no SELECT between is an
/// aggregate of `select` (sqlite3ReferencesSrcList). It counts once the
/// result columns are resolved: one of them makes `select` aggregate, one of
/// HAVING or ORDER BY is valid when the result columns or GROUP BY have, and
/// one of WHERE, ON or GROUP BY never is. `base` is its FROM scope.
fn lift_outer_names(select : Selection, base : Evaluation) -> Selection {
  let aliases = result_aliases(select)
  let lift : OuterLift = {
    aliases,
    clause: Output,
    aggregates: true,
    misuse: 0,
    next: 0,
  }
  let plain : Array[LiftLevel] = [{ row: base.row, aliases: [], }]
  let named : Array[LiftLevel] = [{ row: base.row, aliases, }]
  let changed = Ref(false)
  let lifting = CAP_FUNCTION_AGGREGATES ||
    CAP_FUNCTION_GROUP_CONCAT ||
    CAP_FUNCTION_JSON_AGGREGATE
  // `misuse` as in `OuterLift`; -1 where no aggregate is lifted.
  fn each(x : Expr, clause : LiftClause, names : Bool, misuse : Int32) -> Expr {
    let names = names && !aliases.is_empty() && subquery_names_alias(x, aliases)
    let aggregates = lifting && misuse >= 0 && subquery_aggregates(x)
    guard names || aggregates else { return x }
    lift.clause = clause
    lift.aggregates = aggregates
    lift.misuse = misuse.max(0)
    let y = lift.expression(
      x,
      if names {
        named
      } else {
        plain
      },
      0,
      base,
      clause,
      0,
    )
    if !physical_equal(x, y) {
      changed.val = true
    }
    y
  }

  let projections = select.projections.map(p => {
    let x = each(p.expression, Output, false, 0)
    if physical_equal(x, p.expression) {
      p
    } else {
      { ..p, expression: x, }
    }
  })
  let grouped = !select.groups.is_empty() ||
    projections.iter().any(p => aggregate(p.expression))
  // HAVING on a query that does not aggregate fails before it is resolved.
  let having = each(select.having, Having, true, if grouped { 0 } else { -1 })
  let predicate = each(select.predicate, Condition, true, 1)
  let sources = select.sources.map(source => {
    if FEATURE_JSON_TABLE && json_table_source(source) {
      source
    } else {
      let on = each(source.on, Condition, true, 1)
      if physical_equal(on, source.on) {
        source
      } else {
        { ..source, on, }
      }
    }
  })
  // The ORDER BY of a compound is resolved against its result columns.
  let orders = if select.compound is None {
    select.orders.map(o => {
      let x = each(o.expression, Order, false, if grouped { 0 } else { 1 })
      if physical_equal(x, o.expression) {
        o
      } else {
        { ..o, expression: x, }
      }
    })
  } else {
    select.orders
  }
  let groups = select.groups.map(g => each(g, Condition, true, 2))
  if !changed.val {
    return select
  }
  { ..select, projections, predicate, groups, having, sources, orders, }
}

///|
/// Whether a subquery of `select`'s clauses may read an AS name of it or
/// hold an aggregate SQLite may give it, so that `lift_outer_names` has work.
fn may_lift_outer_names(select : Selection) -> Bool {
  guard CAP_EXPRESSION_SUBQUERY else { return false }
  let aliases = result_aliases(select)
  let lifting = CAP_FUNCTION_AGGREGATES ||
    CAP_FUNCTION_GROUP_CONCAT ||
    CAP_FUNCTION_JSON_AGGREGATE
  fn named(e : Expr) -> Bool {
    !aliases.is_empty() && subquery_names_alias(e, aliases)
  }

  fn condition(e : Expr) -> Bool {
    named(e) || (lifting && subquery_aggregates(e))
  }

  (
    lifting &&
    (
      select.projections.iter().any(p => subquery_aggregates(p.expression)) ||
      (
        select.compound is None &&
        select.orders.iter().any(o => subquery_aggregates(o.expression))
      )
    )
  ) ||
  condition(select.predicate) ||
  condition(select.having) ||
  select.groups.iter().any(condition) ||
  select.sources
  .iter()
  .any(s => !(FEATURE_JSON_TABLE && json_table_source(s)) && condition(s.on))
}
