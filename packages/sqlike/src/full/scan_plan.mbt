///|
/// sqlite3ExprSkipCollateAndLikely.
fn plan_skip(e : Expr) -> Expr {
  match e {
    Collate(x, _)
    | Call("likely", [x])
    | Call("unlikely", [x])
    | Call("likelihood", [x, _]) => plan_skip(x)
    _ => e
  }
}

///|
/// A term of an ORDER BY, GROUP BY or result set.
fn PlanScope::order_term(
  self : PlanScope,
  e : Expr,
  descending : Bool,
  bignull : Bool,
) -> PlanOrder raise SqlError {
  let column = match plan_skip(e) {
    Column(q, n) =>
      match self.resolve([], q, n) {
        Ours(c) => c
        _ => PLAN_NO_COLUMN
      }
    _ => PLAN_NO_COLUMN
  }
  {
    column,
    collation: expression_collation(e, self.ctx),
    descending,
    bignull,
    reads_self: self.usage(e, [], []),
    constant: plan_parse_constant(e),
  }
}

///|
/// An ORDER BY term as resolveOrderGroupBy leaves it: an AS name or an
/// ordinal is a copy of its result column, under the term's COLLATE.
fn plan_order_source(
  e : Expr,
  results : Array[Expr],
  labels : Array[String?],
) -> Expr raise SqlError {
  let wrap = (r : Expr) => {
    match e {
      Collate(_, c) => Collate(r, c)
      _ => r
    }
  }
  let bare = plan_skip(e)
  if bare is Column("", name) {
    for i, label in labels {
      if label is Some(l) && identifier(l) == identifier(name) {
        return wrap(results[i])
      }
    }
  }
  if order_integer(bare) is Some(k) {
    guard k >= 1L && k <= results.length().to_int64() else {
      fail("ORDER BY term out of range")
    }
    return wrap(results[k.to_int() - 1])
  }
  e
}

///|
/// sqlite3ExprCompare of two resolved expressions, where it is known.
fn PlanScope::same(self : PlanScope, a : Expr, b : Expr) -> Bool raise SqlError {
  match (a, b) {
    (Column(q, n), Column(r, m)) =>
      match (self.resolve([], q, n), self.resolve([], r, m)) {
        (Ours(x), Ours(y)) => x == y
        (Outer(x), Outer(y)) => x == y
        _ => fail("expression comparison")
      }
    (Literal(x), Literal(y)) => @json.to_json(x) == @json.to_json(y)
    (Parameter(x), Parameter(y)) => x == y
    (Collate(x, c), Collate(y, d)) =>
      c.to_lower() == d.to_lower() && self.same(x, y)
    (Unary(o, x), Unary(p, y)) => o == p && self.same(x, y)
    (Cast(x, t), Cast(y, u)) => t == u && self.same(x, y)
    (Binary(o, x, y), Binary(p, z, w)) =>
      o == p && self.same(x, z) && self.same(y, w)
    (Call(f, xs), Call(g, ys)) => {
      guard f == g && xs.length() == ys.length() else { return false }
      for i, x in xs {
        if !self.same(x, ys[i]) {
          return false
        }
      }
      true
    }
    (Column(_, _), _)
    | (_, Column(_, _))
    | (Literal(_), _)
    | (_, Literal(_))
    | (Parameter(_), _)
    | (_, Parameter(_))
    | (Collate(_, _), _)
    | (_, Collate(_, _)) => false
    _ =>
      if @json.to_json(a) == @json.to_json(b) {
        true
      } else {
        fail("expression comparison")
      }
  }
}

///|
/// The aggregate calls of `e` outside subqueries.
fn plan_aggregate_calls(e : Expr, calls : Array[Expr]) -> Unit {
  match e {
    Call(name, args) =>
      if aggregate_name(name, args.length()) {
        let key = @json.to_json(e)
        if !calls.any(c => @json.to_json(c) == key) {
          calls.push(e)
        }
      } else {
        for a in args {
          plan_aggregate_calls(a, calls)
        }
      }
    Unary(_, x) | Collate(x, _) | Cast(x, _) | InSelect(x, _) =>
      plan_aggregate_calls(x, calls)
    Binary(_, a, b) => {
      plan_aggregate_calls(a, calls)
      plan_aggregate_calls(b, calls)
    }
    Between(x, a, b) => {
      plan_aggregate_calls(x, calls)
      plan_aggregate_calls(a, calls)
      plan_aggregate_calls(b, calls)
    }
    Case(base, arms, otherwise) => {
      if base is Some(x) {
        plan_aggregate_calls(x, calls)
      }
      for arm in arms {
        plan_aggregate_calls(arm.0, calls)
        plan_aggregate_calls(arm.1, calls)
      }
      plan_aggregate_calls(otherwise, calls)
    }
    _ => ()
  }
}

///|
/// `e` with its aggregate calls made NULL: what reads bare columns.
fn plan_bare(e : Expr) -> Expr {
  match e {
    Call(name, args) =>
      if aggregate_name(name, args.length()) {
        Literal(Null)
      } else {
        Call(name, args.map(plan_bare))
      }
    Unary(o, x) => Unary(o, plan_bare(x))
    Collate(x, c) => Collate(plan_bare(x), c)
    Cast(x, t) => Cast(plan_bare(x), t)
    InSelect(x, s) => InSelect(plan_bare(x), s)
    Binary(o, a, b) => Binary(o, plan_bare(a), plan_bare(b))
    Between(x, a, b) => Between(plan_bare(x), plan_bare(a), plan_bare(b))
    Case(base, arms, otherwise) =>
      Case(
        base.map(plan_bare),
        arms.map(arm => (plan_bare(arm.0), plan_bare(arm.1))),
        plan_bare(otherwise),
      )
    _ => e
  }
}

///|
/// The argument of a DISTINCT aggregate.
fn plan_distinct_argument(call : Expr) -> Expr? {
  match call {
    Call(_, [Call("$distinct", [x]), ..]) => Some(x)
    _ => None
  }
}

///|
/// Whether a LIMIT is the integer SQLite reads as a fixed limit
/// (computeLimitRegisters, SF_FixedLimit), as the `(fixed, LogEst)` variants
/// it may be: a nested SELECT's LIMIT 1 may be a scalar subquery's rewrite,
/// and a bound value is read only when SQLite prepares the statement again.
fn plan_limits(limit : Expr, context : Evaluation) -> Array[(Bool, Int32)] {
  let value = match limit {
    Literal(Integer(n)) | Unary("+", Literal(Integer(n))) => Some(n)
    Parameter(i) =>
      match context.params.get(i) {
        Some(Integer(n)) => return [(false, 0)] + plan_fixed_limit(n)
        _ => return [(false, 0)]
      }
    _ => None
  }
  match value {
    Some(n) =>
      if context.depth > 0 && n <= 1L {
        [(false, 0)] + plan_fixed_limit(n)
      } else {
        let fixed = plan_fixed_limit(n)
        if fixed.is_empty() {
          [(false, 0)]
        } else {
          fixed
        }
      }
    None => [(false, 0)]
  }
}

///|
fn plan_fixed_limit(n : Int64) -> Array[(Bool, Int32)] {
  if n >= 1L && n <= 0x7fffffffL {
    [(true, log_est(n))]
  } else {
    []
  }
}

///|
/// A plan SQLite makes for a SELECT, kept for its syntax tree: it reads the
/// schema and the SELECT's shape, never a row.
priv struct ScanPlanEntry {
  sources : Array[Source]
  projections : Array[Projection]
  predicate : Expr
  orders : Array[Ordering]
  groups : Array[Expr]
  having : Expr
  ctes : Array[(String, Selection)]
  distinct : Bool
  shadowed : Bool
  depth : Int32
  outer : Int32
  limits : Array[(Bool, Int32)]
  plan : ScanPlan?
}

///|
/// SQLite's scan of the one table `select` reads, where it can read rows in
/// another order than the rowid's: the index, the direction, and what the
/// order gives the SELECT. `None` where nothing changes or the planner does
/// not model the query. `original` is the SELECT as written, which keys the
/// store's plans.
fn plan_select_scan(
  select : Selection,
  original : Selection,
  context : Evaluation,
) -> ScanPlan? {
  let limits = plan_limits(select.limit, context)
  // A CTE of an enclosing statement can take the table's name.
  let shadowed = original.sources.any(source => {
    context.ctes.contains(identifier(source.name))
  })
  let plans = context.store.scan_plans
  for entry in plans {
    if physical_equal(entry.sources, original.sources) &&
      physical_equal(entry.projections, original.projections) &&
      physical_equal(entry.predicate, original.predicate) &&
      physical_equal(entry.orders, original.orders) &&
      physical_equal(entry.groups, original.groups) &&
      physical_equal(entry.having, original.having) &&
      physical_equal(entry.ctes, original.ctes) &&
      original.compound is None &&
      entry.distinct == original.distinct &&
      entry.shadowed == shadowed &&
      entry.depth == context.depth &&
      entry.outer == context.outer.length() &&
      entry.limits == limits {
      return entry.plan
    }
  }
  let plan = plan_select_scan_in(select, context, limits) catch { _ => None }
  if plans.length() >= 64 {
    plans.clear()
  }
  plans.push({
    sources: original.sources,
    projections: original.projections,
    predicate: original.predicate,
    orders: original.orders,
    groups: original.groups,
    having: original.having,
    ctes: original.ctes,
    distinct: original.distinct,
    shadowed,
    depth: context.depth,
    outer: context.outer.length(),
    limits,
    plan,
  })
  plan
}

///|
fn plan_select_scan_in(
  select : Selection,
  context : Evaluation,
  limits : Array[(Bool, Int32)],
) -> ScanPlan? raise SqlError {
  let store = context.store
  guard select.ctes.is_empty() &&
    select.compound is None &&
    select.sources.length() == 1 else {
    return None
  }
  // A FROM subquery, view or CTE body: SQLite may flatten it.
  guard !(context.depth > 0 && context.outer.is_empty()) else { return None }
  let source = select.sources[0]
  guard !source.left &&
    source.right != Some(true) &&
    source.on is Literal(Integer(1L)) &&
    source.using_columns is None &&
    source.natural != Some(true) &&
    !(FEATURE_JSON_TABLE && json_table_source(source)) else {
    return None
  }
  let key = identifier(source.name)
  guard !key.has_prefix("sqlite_") &&
    !context.ctes.contains(key) &&
    !store.objects.any(o => o.kind == "view" && identifier(o.name) == key) else {
    return None
  }
  guard store.tables.iter().find_first(t => matches_identifier(t.name, key))
    is Some(table) else {
    return None
  }
  // A rowid table without another index is read in rowid order.
  guard table.without_rowid || secondary_indexed(store, table) else {
    return None
  }
  guard !CAP_EXPRESSION_SUBQUERY ||
    selection_lifted_aggregates(select).is_empty() else {
    return None
  }
  let windowed = selection_windows(select)
  let template = row_environment(
    table,
    { id: 0L, values: Array::make(table.columns.length(), Null), },
    source.qualifier,
  )
  let ctx = { ..context, row: template, }
  let moved = if CAP_QUERY_GROUP_BY {
    having_to_where(select, ctx)
  } else {
    select
  }
  let original = []
  if !(select.predicate is Literal(Integer(1L))) {
    where_split(select.predicate, original)
  }
  let prefix = []
  where_split(select.predicate, prefix)
  let all = []
  where_split(moved.predicate, all)
  let predicates = original + all[prefix.length():].to_owned()
  // existsToJoin makes such an EXISTS a join.
  guard !predicates.any(e => e is Exists(_)) else { return None }
  let ipk = integer_primary(table)
  let indexes = plan_indexes(store, table)
  let scope : PlanScope = {
    store,
    table,
    qualifier: source.qualifier,
    ipk,
    ctx,
    used: Array::make(table.columns.length(), false),
    folding: Ref(false),
    indexes,
    counting: Ref(false),
    refs: Map([]),
  }
  let terms = scope.terms(predicates, original.length())
  // `colUsed`: every clause of the SELECT.
  for p in select.projections {
    ignore(scope.usage(p.expression, [], []))
  }
  for g in select.groups {
    ignore(scope.usage(g, [], []))
  }
  ignore(scope.usage(select.having, [], []))
  for o in select.orders {
    ignore(scope.usage(o.expression, [], []))
  }
  // The result columns, `*` expanded.
  let results : Array[Expr] = []
  let labels : Array[String?] = []
  for p in select.projections {
    match p.expression {
      Star(q) => {
        guard q == "" || identifier(q) == identifier(source.qualifier) else {
          fail("star")
        }
        for c in table.columns {
          results.push(Column(source.qualifier, c.name))
          labels.push(None)
        }
      }
      e => {
        results.push(e)
        labels.push(if p.explicit_label { Some(p.label) } else { None })
      }
    }
  }
  let order_sources = select.orders.map(o => {
    plan_order_source(ordering_expression(o.expression), results, labels)
  })
  let orders = select.orders.mapi((i, o) => {
    scope.order_term(
      order_sources[i],
      o.descending,
      o.expression is Call("$nulls-first" | "$nulls-last", _),
    )
  })
  let result_set = results.map(e => scope.order_term(e, false, false))
  let mut request : PlanRequest = {
    order: None,
    result_set,
    flags: 0,
    limit: 0,
    results: results.length(),
  }
  let mut limited = false
  if windowed {
    // sqlite3WindowRewrite moves the FROM and WHERE into a subquery ordered
    // by the windows computed first, which the scan may give.
    guard !selection_aggregate(select) else { fail("windows of an aggregate") }
    let expressions = select.projections.map(p => {
      if p.expression is RowNumber(orders) {
        Window("row_number", [], [], orders, default_window_frame())
      } else {
        p.expression
      }
    })
    guard !expressions.any(e => has_subquery_window(e, ctx)) &&
      !select.orders.any(o => has_subquery_window(o.expression, ctx)) else {
      fail("window with a subquery")
    }
    let offsets = projection_offsets(select.projections, template)
    let references = order_references(
      select, expressions, offsets, template, ctx,
    )
    let instances = window_instances(
        select,
        expressions,
        select.orders,
        references,
        ctx,
      ).0
    request = {
      ..request,
      order: innermost_window_sort(instances, ctx).map(sort => {
        sort.map(o => {
          scope.order_term(
            ordering_expression(o.expression),
            o.descending,
            o.expression is Call("$nulls-first" | "$nulls-last", _),
          )
        })
      }),
    }
  } else if selection_aggregate(select) {
    let calls = []
    for e in results {
      plan_aggregate_calls(e, calls)
    }
    plan_aggregate_calls(select.having, calls)
    for o in order_sources {
      plan_aggregate_calls(o, calls)
    }
    let distinct = if calls.length() == 1 {
      plan_distinct_argument(calls[0])
    } else {
      None
    }
    if !select.groups.is_empty() {
      let n = select.groups.length()
      let copied = select.orders.length() == n
      let groups = select.groups.mapi((i, g) => {
        scope.order_term(g, copied && select.orders[i].descending, false)
      })
      let mut sortable = copied
      if copied {
        for i, g in select.groups {
          if orders[i].bignull || !scope.same(g, order_sources[i]) {
            sortable = false
            break
          }
        }
      }
      let (result_set, flags) = match distinct {
        Some(x) => (groups + [scope.order_term(x, false, false)], WANT_DISTINCT)
        None => (result_set, 0)
      }
      request = {
        ..request,
        order: Some(groups),
        result_set,
        flags: WANT_GROUPBY |
        (if sortable { WANT_SORTBYGROUP } else { 0 }) |
        flags,
      }
    } else {
      // isSimpleCount: OP_Count reads no row.
      if select.predicate is Literal(Integer(1L)) &&
        results.length() == 1 &&
        calls.length() == 1 &&
        select.having is Literal(Integer(1L)) &&
        results[0] is Call("count", [Star(_)]) {
        return None
      }
      let bare = results.any(e => scope.usage(plan_bare(e), [], [])) ||
        scope.usage(plan_bare(select.having), [], []) ||
        order_sources.any(e => scope.usage(plan_bare(e), [], []))
      let minmax = if select.having is Literal(Integer(1L)) &&
        calls.length() == 1 {
        match calls[0] {
          Call("min", [arg]) => {
            let arg = match arg {
              Call("$distinct", [x]) => x
              x => x
            }
            Some(
              (WANT_MIN, scope.order_term(arg, false, !scope.foldable(arg, []))),
            )
          }
          Call("max", [arg]) => {
            let arg = match arg {
              Call("$distinct", [x]) => x
              x => x
            }
            Some((WANT_MAX, scope.order_term(arg, true, false)))
          }
          _ => None
        }
      } else {
        None
      }
      let (result_set, flags) = match distinct {
        Some(x) if !bare => ([scope.order_term(x, false, false)], WANT_DISTINCT)
        _ => (result_set, 0)
      }
      request = {
        ..request,
        order: minmax.map(m => [m.1]),
        result_set,
        flags: minmax.map(m => m.0).unwrap_or(0) | flags,
      }
    }
  } else {
    // A DISTINCT whose ORDER BY is its result columns, ascending, is a GROUP
    // BY (sqlite3ExprListCompare in sqlite3Select).
    if select.distinct &&
      !select.orders.is_empty() &&
      select.orders.length() == results.length() {
      let mut grouping = true
      for i, o in select.orders {
        if o.descending ||
          orders[i].bignull ||
          !scope.same(order_sources[i], results[i]) {
          grouping = false
          break
        }
      }
      guard !grouping else { return None }
    }
    request = {
      ..request,
      order: if orders.is_empty() {
        None
      } else {
        Some(orders)
      },
      flags: if select.distinct {
        WANT_DISTINCT
      } else {
        0
      },
    }
    limited = true
  }
  let builder : LoopBuilder = {
    scope,
    terms,
    base: predicates.length(),
    table_width: plan_table_width(table, ipk),
    order_columns: [],
    loops: [],
    limit: Ref(20000),
  }
  if (request.flags & WANT_DISTINCT) != 0 &&
    !builder.distinct_redundant(request.result_set) &&
    request.order is None {
    request = {
      ..request,
      flags: request.flags | WANT_DISTINCTBY,
      order: Some(request.result_set),
    }
  }
  if request.order is Some(order) {
    for o in order {
      if o.column != PLAN_NO_COLUMN {
        builder.order_columns.push(o.column)
      }
    }
  }
  // whereShortCut: one row at most, in any order.
  guard !builder.shortcut() else { return None }
  builder.add_all()
  let limits = if limited { limits } else { [(false, 0)] }
  let uncertain = context.depth > 0 || !context.outer.is_empty()
  let rows = if uncertain { 49 } else { 1 }
  let mut outcome : (Int32, Bool, Int32, Bool, Int32)? = None
  // Every row the WHERE passes has the same key in some variant's index.
  let mut fixed = false
  for limit in limits {
    let variant = {
      ..request,
      flags: request.flags | (if limit.0 { WANT_USE_LIMIT } else { 0 }),
      limit: limit.1,
    }
    for row0 in 0..<rows {
      let (l, ordered, reverse, sorted) = builder.solve(variant, row0)
      // The index columns through the last IN, whose values the loop seeks
      // one by one.
      let mut prefix = 0
      for j in 0..<l.eq {
        if (terms[l.terms[j]].op & PLAN_IN) != 0 {
          prefix = j + 1
        }
      }
      if l.index >= 0 &&
        prefix == 0 &&
        l.eq >= indexes[l.index].key_count &&
        indexes[l.index].kind == 2 &&
        !table.without_rowid {
        fixed = true
      }
      let result = (l.index, reverse, ordered, sorted, prefix)
      guard outcome is None || outcome == Some(result) else { return None }
      outcome = Some(result)
    }
  }
  guard outcome is Some((position, reverse, ordered, _, prefix)) else {
    return None
  }
  let index = indexes[position]
  let order_count = match request.order {
    Some(order) => order.length()
    None => 0
  }
  // sqlite3WhereMinMaxOptEarlyOut: after the first row, the next IN value
  // or the end. Each rowid an IN names is one row, so where the seeks reach
  // the rowid (-1), the last of an index's columns, every row is read.
  let first_only = (request.flags & (WANT_MIN | WANT_MAX)) != 0 &&
    ordered > 0 &&
    !index.raw_columns[:prefix].contains(-1)
  Some({
    index,
    reverse,
    ordered,
    grouped: (request.flags & WANT_GROUPBY) != 0 && ordered == order_count,
    first_only,
    seeks: if first_only {
      index.raw_columns[:prefix]
      .to_owned()
      .mapi((j, column) => (table.columns[column].name, index.collations[j]))
    } else {
      []
    },
    rowid_order: !reverse && (index.kind == 0 || fixed),
  })
}

///|
/// The cache key of the entries of the index `name` in a scan's order.
fn plan_index_key(name : String) -> String {
  "\u{0}scan:" + name
}

///|
/// The rows of the scanned table in the plan's order.
fn plan_rows(
  store : Store,
  table : Table,
  plan : ScanPlan,
) -> Array[StoredRow] raise SqlError {
  let rows = if plan.index.kind == 2 {
    let entries = index_rows_for_fields(
      store,
      table,
      plan.index.name,
      plan.index.fields,
      None,
    )
    let out = []
    for block in entries.blocks {
      for row in block {
        out.push(row)
      }
    }
    out
  } else {
    scan_rows(store, table)
  }
  if plan.reverse {
    rows.rev_in_place()
  }
  rows
}

///|
/// `source_rows` of the scanned table, in the plan's order.
fn planned_source_rows(
  store : Store,
  source : Source,
  plan : ScanPlan,
) -> Array[Environment] raise SqlError {
  let table = get_table(store, source.name)
  let layout = row_environment(
    table,
    { id: 0L, values: Array::make(table.columns.length(), Null), },
    source.name,
  )
  plan_rows(store, table, plan).map(row => row_environment_from(layout, row))
}

///|
/// `scan_stops` under a plan: SQLite outputs the rows as it reads them where
/// the plan gives the whole ORDER BY.
fn plan_stops(select : Selection, plan : ScanPlan) -> Bool? {
  guard select.groups.is_empty() &&
    !select.distinct &&
    select.having is Literal(Integer(1L)) else {
    return None
  }
  let windows = []
  for
    e in select.projections.map(p => p.expression) +
    select.orders.map(o => o.expression) {
    if aggregate(e) || e is RowNumber(_) {
      return None
    }
    collect_windows(e, windows)
  }
  guard windows.is_empty() &&
    (select.orders.is_empty() || plan.ordered == select.orders.length()) else {
    return None
  }
  Some(false)
}

///|
/// The rows the min() / max() optimization reads of `input`, which holds the
/// rows WHERE keeps in the plan's order.
fn plan_first_rows(
  plan : ScanPlan,
  input : Array[Environment],
  base : Evaluation,
) -> Array[Environment] raise SqlError {
  guard !plan.seeks.is_empty() else { return [input[0]] }
  let key = (row : Environment) => {
    plan.seeks.map(seek => evaluate(Column("", seek.0), { ..base, row, }))
  }
  let kept = [input[0]]
  let mut previous = key(input[0])
  for i in 1..<input.length() {
    let values = key(input[i])
    let mut same = true
    for j, seek in plan.seeks {
      if compare_stored(base.store, previous[j], values[j], seek.1) != 0 {
        same = false
        break
      }
    }
    if !same {
      kept.push(input[i])
      previous = values
    }
  }
  kept
}
