///|
/// Never substitute a replacement character for bytes SQLite would retain.
/// The portable TEXT contract contains Unicode strings, not arbitrary byte text.
fn checked_text_value(value : Value) -> String raise SqlError {
  match value {
    Blob(bytes) =>
      @utf8.decode(bytes) catch {
        _ => fail("unsupported SQL: non-UTF-8 BLOB to TEXT conversion")
      }
    _ => text_value(value)
  }
}

///|
fn validate_collation(name : String) -> Unit raise SqlError {
  guard ["binary", "nocase", "rtrim"].contains(name) else {
    fail("unsupported SQL collation: " + name)
  }
}

///|
fn extremum_aggregate(e : Expr) -> Bool {
  if !CAP_FUNCTION_AGGREGATES {
    return false
  }
  match e {
    Call("min", [_]) | Call("max", [_]) => true
    Call("$outer", [Literal(Integer(levels)), _, x]) =>
      levels == 0L && extremum_aggregate(x)
    Call(_, args) => args.any(extremum_aggregate)
    Unary(_, e) | Collate(e, _) | Cast(e, _) => extremum_aggregate(e)
    Binary(_, a, b) => extremum_aggregate(a) || extremum_aggregate(b)
    Between(e, a, b) =>
      extremum_aggregate(e) || extremum_aggregate(a) || extremum_aggregate(b)
    Case(base, arms, other) =>
      base.map(extremum_aggregate).unwrap_or(false) ||
      arms.any(p => extremum_aggregate(p.0) || extremum_aggregate(p.1)) ||
      extremum_aggregate(other)
    Window(_, args, parts, orders, _) =>
      args.any(extremum_aggregate) ||
      parts.any(extremum_aggregate) ||
      orders.any(o => extremum_aggregate(o.expression))
    RowNumber(orders) => orders.any(o => extremum_aggregate(o.expression))
    // A MIN / MAX SQLite gives this SELECT from a subquery.
    ScalarSelect(_) | Exists(_) =>
      CAP_EXPRESSION_SUBQUERY &&
      subquery_lifted_aggregates(e).any(extremum_aggregate)
    InSelect(x, _) =>
      extremum_aggregate(x) ||
      (
        CAP_EXPRESSION_SUBQUERY &&
        subquery_lifted_aggregates(e).any(extremum_aggregate)
      )
    _ => false
  }
}

///|
/// What an aggregate SELECT's output is checked against.
priv struct GroupOutputScope {
  // The GROUP BY terms without their COLLATE, columns resolved.
  keys : Array[Json]
  extremes : Bool
  representative : Bool
  context : Evaluation
  // `context` with only the GROUP BY columns of this SELECT readable, none
  // with MIN/MAX: the scope a subquery of the output may read.
  keyed : Evaluation
  // The scope a subquery of the output resolves in: `context`, with the
  // result columns an ORDER BY term names by AS name after the row's own.
  named : Evaluation
  // The result columns an ORDER BY term names by AS name: no FROM column
  // has the name (`order_name_slots`).
  aliases : Array[(String, Expr)]
}

///|
/// Aggregate arguments have their own per-row scope. Outside them, only group
/// expressions or a verified MIN/MAX representative are accepted.
fn validate_group_output(
  e : Expr,
  scope : GroupOutputScope,
) -> Unit raise SqlError {
  if !scope.extremes &&
    !scope.keys.is_empty() &&
    scope.keys.contains(
      resolved_expression_json(@json.to_json(e), scope.context),
    ) {
    return
  }
  fn go(x : Expr) -> Unit raise SqlError {
    validate_group_output(x, scope)
  }

  match e {
    Column("", n) if group_order_alias(scope, n) is Some(target) =>
      validate_group_output(target, { ..scope, aliases: [], })
    // A column of an enclosing query holds one value for every group.
    Column(q, n) =>
      if !scope.representative && !outer_column(scope.context, q, n) {
        fail("unsupported SQL: bare column in aggregate output")
      }
    Star(_) =>
      if !scope.representative {
        fail("unsupported SQL: bare column in aggregate output")
      }
    TruthLiteral(value) => {
      let name = if value { "true" } else { "false" }
      match group_order_alias(scope, name) {
        Some(target) => validate_group_output(target, { ..scope, aliases: [], })
        // A column of the name reads like one: an enclosing query's holds one
        // value for every group.
        None =>
          if !scope.representative &&
            find_context(scope.context, "", name) is Some(_) &&
            !outer_column(scope.context, "", name) {
            fail("unsupported SQL: bare column in aggregate output")
          }
      }
    }
    // An expression of an enclosing SELECT holds one value for every group.
    Call("$outer", [Literal(Integer(levels)), _, x]) =>
      if levels == 0L {
        go(x)
      }
    Call(name, args) =>
      if !aggregate_name(name, args.length()) {
        for arg in args {
          go(arg)
        }
      }
    Unary(_, e) | Collate(e, _) | Cast(e, _) => go(e)
    Binary(_, a, b) => {
      go(a)
      go(b)
    }
    Between(e, a, b) => {
      go(e)
      go(a)
      go(b)
    }
    Case(base, arms, other) => {
      if base is Some(e) {
        go(e)
      }
      for (a, b) in arms {
        go(a)
        go(b)
      }
      go(other)
    }
    Window(_, args, partitions, orders, _) => {
      for arg in args {
        go(arg)
      }
      for p in partitions {
        go(p)
      }
      for order in orders {
        go(order.expression)
      }
    }
    RowNumber(orders) =>
      for o in orders {
        go(o.expression)
      }
    ScalarSelect(select) | Exists(select) =>
      validate_group_subquery(select, scope)
    InSelect(value, select) => {
      go(value)
      validate_group_subquery(select, scope)
    }
    _ => ()
  }
}

///|
/// The result column an unqualified name of an ORDER BY term reads.
fn group_order_alias(scope : GroupOutputScope, name : String) -> Expr? {
  let key = identifier(name)
  scope.aliases.iter().find_first(a => a.0 == key).map(a => a.1)
}

///|
/// Whether `q.n` names a column of an enclosing query rather than one of
/// this SELECT's FROM clause.
fn outer_column(context : Evaluation, q : String, n : String) -> Bool {
  try
    find_binding(context.row, q, n) is None &&
    context.outer.iter().any(row => find_binding(row, q, n) is Some(_))
  catch {
    _ => false
  }
}

///|
/// How many probes are running. A probe prepares a subquery again, in a scope
/// with some rows unreadable, only to learn whether it reads them. Ordinary
/// preparation has already checked that subquery, so the SELECTs inside a
/// probe skip their aggregate-output checks, whose own probes would otherwise
/// repeat at every level of nesting.
let output_probes : Ref[Int32] = Ref(0)

///|
/// Whether `select`, a subquery of `context`, fails to prepare there.
fn probe_fails(select : Selection, context : Evaluation) -> Bool {
  output_probes.val += 1
  let failed = try {
    ignore(selection_template(select, context.nested()))
    false
  } catch {
    _ => true
  }
  output_probes.val -= 1
  failed
}

///|
/// A subquery of aggregate output reads a group's first row, which SQLite
/// fills in for every column (the MIN/MAX row when there is one). Accept one
/// that reads only GROUP BY columns of this SELECT, whose values that row
/// holds for its group, and no column of it beside MIN/MAX.
fn validate_group_subquery(
  select : Selection,
  scope : GroupOutputScope,
) -> Unit raise SqlError {
  if probe_fails(select, scope.keyed) {
    ignore(selection_template(select, scope.named.nested()))
    fail("unsupported SQL: subquery in aggregate output")
  }
}

///|
/// What `e`, an aggregate's argument, reads, as SQLite's
/// sqlite3ReferencesSrcList counts it: `own` a column of this SELECT's FROM,
/// `other` a column of an enclosing query. TRUE and FALSE count when they name
/// a column. A subquery counts the columns it reads of this SELECT or of the
/// enclosing queries, found by preparing it with those rows unreadable.
fn aggregate_references(
  e : Expr,
  context : Evaluation,
  own : Ref[Bool],
  other : Ref[Bool],
) -> Unit {
  fn go(x : Expr) -> Unit {
    aggregate_references(x, context, own, other)
  }

  fn found(row : Environment, q : String, n : String) -> Bool {
    try (find_binding(row, q, n) is Some(_)) catch {
      _ => true
    }
  }

  fn name(q : String, n : String) -> Unit {
    if found(context.row, q, n) {
      own.val = true
    } else if context.outer.iter().any(row => found(row, q, n)) {
      other.val = true
    }
  }

  fn subquery(s : Selection) -> Unit {
    // Once the aggregate reads this SELECT it is this SELECT's.
    if own.val {
      return
    }
    if probe_fails(s, { ..context, row: unreadable_row(context.row), }) {
      // It reads this SELECT unless it fails on its own, with its own error
      // elsewhere.
      if !probe_fails(s, context) {
        own.val = true
      }
    } else if probe_fails(s, {
        ..context,
        outer: context.outer.map(unreadable_row),
      }) {
      other.val = true
    }
  }

  match e {
    Column(q, n) => name(q, n)
    TruthLiteral(v) => name("", if v { "true" } else { "false" })
    Call("$outer", [Literal(Integer(levels)), _, x]) =>
      if levels == 0L {
        go(x)
      } else {
        other.val = true
      }
    ScalarSelect(s) | Exists(s) => subquery(s)
    InSelect(x, s) => {
      go(x)
      subquery(s)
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
      for x in args {
        go(x)
      }
      for x in partitions {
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
/// SQLite gives an aggregate whose arguments read columns of enclosing
/// queries but none of this SELECT (sqlite3ReferencesSrcList) to the
/// innermost of them, which then aggregates. Reject it rather than aggregate
/// the subquery's own rows.
fn reject_outer_aggregates(
  e : Expr,
  context : Evaluation,
) -> Unit raise SqlError {
  fn go(x : Expr) -> Unit raise SqlError {
    reject_outer_aggregates(x, context)
  }

  match e {
    Call("$outer", [Literal(Integer(levels)), _, x]) =>
      if levels == 0L {
        go(x)
      }
    Call(name, args) =>
      if aggregate_name(name, args.length()) {
        let own = Ref(false)
        let other = Ref(false)
        for a in args {
          aggregate_references(a, context, own, other)
        }
        if other.val && !own.val {
          fail("unsupported SQL: outer aggregate in subquery")
        }
      } else {
        for arg in args {
          go(arg)
        }
      }
    Unary(_, x) | Cast(x, _) | Collate(x, _) | InSelect(x, _) => go(x)
    Binary(_, a, b) => {
      go(a)
      go(b)
    }
    Between(a, b, c) => {
      go(a)
      go(b)
      go(c)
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
      for x in args {
        go(x)
      }
      for x in partitions {
        go(x)
      }
      for o in orders {
        go(o.expression)
      }
    }
    _ => ()
  }
}

///|
fn validate_aggregate_output(
  select : Selection,
  context : Evaluation,
  output : Environment,
) -> Unit raise SqlError {
  if output_probes.val > 0 {
    return
  }
  // SQLite cannot compute an aggregate it gives this SELECT from a subquery
  // once a window function moves the aggregation into a subquery of its own.
  if FEATURE_WINDOWS &&
    CAP_EXPRESSION_SUBQUERY &&
    (
      select.projections.any(p => first_window_name(p.expression) is Some(_)) ||
      select.orders.any(o => first_window_name(o.expression) is Some(_))
    ) &&
    selection_lifted_aggregates(select).get(0) is Some(Call(name, _)) {
    fail("misuse of aggregate: " + name + "()")
  }
  // The constants come first, so that a build without aggregates drops the
  // check.
  if (
      CAP_FUNCTION_AGGREGATES ||
      CAP_FUNCTION_GROUP_CONCAT ||
      CAP_FUNCTION_JSON_AGGREGATE
    ) &&
    !context.outer.is_empty() {
    for p in select.projections {
      reject_outer_aggregates(p.expression, context)
    }
    reject_outer_aggregates(select.having, context)
    for o in select.orders {
      reject_outer_aggregates(o.expression, context)
    }
  }
  if CAP_QUERY_GROUP_BY ||
    CAP_FUNCTION_AGGREGATES ||
    CAP_FUNCTION_GROUP_CONCAT ||
    CAP_FUNCTION_JSON_AGGREGATE {
    validate_grouped_selection(select, context, output)
  } else {
    guard select.groups.is_empty() else {
      fail("catalog capability disabled: query groupBy")
    }
    guard select.having is Literal(Integer(1L)) else {
      fail("unsupported SQL: aggregate context outside aggregate SELECT")
    }
  }
}

///|
fn validate_grouped_selection(
  select : Selection,
  context : Evaluation,
  output : Environment,
) -> Unit raise SqlError {
  let grouped = !select.groups.is_empty() ||
    select.projections.any(p => aggregate(p.expression))
  if !grouped {
    guard select.having is Literal(Integer(1L)) else {
      fail("HAVING clause on a non-aggregate query")
    }
    guard !select.orders.any(o => aggregate(o.expression)) else {
      fail("unsupported SQL: aggregate context outside aggregate SELECT")
    }
    return
  }
  let extremes = select.projections.any(p => extremum_aggregate(p.expression)) ||
    extremum_aggregate(select.having) ||
    select.orders.any(o => extremum_aggregate(o.expression))
  let representative = CAP_QUERY_AGGREGATE_REPRESENTATIVE &&
    aggregate_representative_plan(select) is Some(_)
  // A key column is one GROUP BY term, under any COLLATE, names; `merged`
  // when the term is the bare name of a USING column.
  let columns : Array[(Binding, Bool)] = []
  if !extremes {
    for g in select.groups {
      let (q, n) = match skip_collations(g) {
        Column(q, n) => (q, n)
        // TRUE and FALSE name a column that has the name.
        TruthLiteral(v) => ("", if v { "true" } else { "false" })
        _ => continue
      }
      let found = find_binding(context.row, q, n) catch { _ => None }
      if found is Some(b) {
        columns.push(
          (b, q == "" && b.join_column is Some(MergedJoinColumn(_, _, _))),
        )
      }
    }
  }
  // After a RIGHT or FULL JOIN, a USING column's bare name reads the merged
  // value, which can differ from its qualified name within a group.
  let split = FEATURE_OUTER_JOIN &&
    select.sources.iter().any(s => s.right == Some(true))
  fn key(b : Binding) -> Bool {
    let keys = columns.filter(k => {
      identifier(k.0.qualifier) == identifier(b.qualifier) &&
      identifier(k.0.name) == identifier(b.name)
    })
    if split && b.join_column is Some(MergedJoinColumn(_, _, _)) {
      keys.iter().any(k => k.1) && keys.iter().any(k => !k.1)
    } else {
      !keys.is_empty()
    }
  }

  let keyed_row = context.row.map(b => {
    if key(b) {
      b
    } else {
      { ..b, readable: false, }
    }
  })
  let scope = {
    keys: select.groups.map(g => {
      resolved_expression_json(@json.to_json(skip_collations(g)), context)
    }),
    extremes,
    representative,
    context,
    keyed: { ..context, row: keyed_row, },
    named: context,
    aliases: [],
  }
  for p in select.projections {
    validate_group_output(p.expression, scope)
  }
  validate_group_output(select.having, scope)
  if CAP_EXPRESSION_SUBQUERY {
    for copy in having_lifted_copies(select) {
      validate_group_output(copy, scope)
    }
  }
  guard !select.orders.is_empty() else { return }
  // ORDER BY sees the result columns it names by AS name after the row's own
  // (`query_order_keys`); a subquery reads one only when the column holds a
  // value of the GROUP BY terms.
  let offsets = projection_offsets(select.projections, context.row)
  let slots = order_name_slots(select, offsets, context)
  let shown = slots.map(i => output[i])
  let keyed_shown = slots.map(i => {
    let e = result_column_expression(select, offsets, context.row, i)
    // The column's value for the group, as the result row holds it.
    let constant = !(FEATURE_WINDOWS && first_window_name(e) is Some(_)) &&
      (try {
        validate_group_output(e, scope)
        true
      } catch {
        _ => false
      })
    { ..output[i], readable: output[i].readable && constant, }
  })
  let ordered = {
    ..scope,
    keyed: { ..scope.keyed, row: keyed_row + keyed_shown, },
    named: { ..context, row: context.row + shown, },
    aliases: slots.map(i => {
      (
        identifier(output[i].name),
        result_column_expression(select, offsets, context.row, i),
      )
    }),
  }
  // A term that names a result column, by AS name (under COLLATE, TRUE and
  // FALSE included), number or equal expression, sorts by that column
  // (`order_references`, as `query_order_keys` evaluates it).
  let references = if select.compound is None {
    order_references(
      select,
      select.projections.map(p => p.expression),
      offsets,
      context.row,
      context,
    )
  } else {
    select.orders.map(_ => (-1, -1))
  }
  for k, o in select.orders {
    let j = references[k].0
    if j >= 0 {
      validate_group_output(select.projections[j].expression, scope)
      continue
    }
    if select.compound is Some(_) && o.expression is Column("", name) {
      let aliases = select.projections.filter(p => {
        identifier(p.label) == identifier(name)
      })
      if aliases.length() == 1 {
        validate_group_output(aliases[0].expression, scope)
        continue
      }
    }
    validate_group_output(o.expression, ordered)
  }
}

///|
/// Raw BLOB reads remain possible through physical projection. Expression
/// coercions in UTF-16 databases need byte-encoding provenance we do not retain.
fn expression_value(value : Value, store : Store) -> Value raise SqlError {
  if store.encoding.unwrap_or(1) != 1 && value is Blob(_) {
    fail("unsupported SQL: BLOB expression coercion in UTF-16 database")
  }
  value
}
