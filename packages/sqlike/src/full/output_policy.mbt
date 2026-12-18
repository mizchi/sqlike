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
    // A column of an enclosing query holds one value for every group.
    Column(q, n) =>
      if !scope.representative && !outer_column(scope.context, q, n) {
        fail("unsupported SQL: bare column in aggregate output")
      }
    Star(_) =>
      if !scope.representative {
        fail("unsupported SQL: bare column in aggregate output")
      }
    TruthLiteral(value) =>
      if !scope.representative &&
        find_context(scope.context, "", if value { "true" } else { "false" })
        is Some(_) {
        fail("unsupported SQL: bare column in aggregate output")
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
/// A subquery of aggregate output reads a group's first row, which SQLite
/// fills in for every column (the MIN/MAX row when there is one). Accept one
/// that reads only GROUP BY columns of this SELECT, whose values that row
/// holds for its group, and no column of it beside MIN/MAX.
fn validate_group_subquery(
  select : Selection,
  scope : GroupOutputScope,
) -> Unit raise SqlError {
  let keyed = try {
    ignore(selection_template(select, scope.keyed.nested()))
    true
  } catch {
    _ => false
  }
  if !keyed {
    ignore(selection_template(select, scope.context.nested()))
    fail("unsupported SQL: subquery in aggregate output")
  }
}

///|
/// The column references of `e`, or false when it has a subquery, whose
/// names may be its own.
fn aggregate_argument_columns(
  e : Expr,
  output : Array[(String, String)],
) -> Bool {
  fn go(x : Expr) -> Bool {
    aggregate_argument_columns(x, output)
  }

  match e {
    Column(q, n) => {
      output.push((q, n))
      true
    }
    ScalarSelect(_) | Exists(_) | InSelect(_, _) => false
    Unary(_, x) | Cast(x, _) | Collate(x, _) => go(x)
    Binary(_, a, b) => go(a) && go(b)
    Between(a, b, c) => go(a) && go(b) && go(c)
    Call(_, args) => args.iter().all(go)
    Case(base, arms, other) =>
      base.map(go).unwrap_or(true) &&
      arms.iter().all(arm => go(arm.0) && go(arm.1)) &&
      go(other)
    Window(_, args, partitions, orders, _) =>
      args.iter().all(go) &&
      partitions.iter().all(go) &&
      orders.iter().all(o => go(o.expression))
    RowNumber(orders) => orders.iter().all(o => go(o.expression))
    _ => true
  }
}

///|
/// SQLite gives an aggregate whose arguments read only columns of enclosing
/// queries to the innermost of them (sqlite3ReferencesSrcList), which then
/// aggregates. Reject it rather than aggregate the subquery's own rows.
fn reject_outer_aggregates(
  e : Expr,
  context : Evaluation,
) -> Unit raise SqlError {
  fn go(x : Expr) -> Unit raise SqlError {
    reject_outer_aggregates(x, context)
  }

  fn own(row : Environment, q : String, n : String) -> Bool {
    try (find_binding(row, q, n) is Some(_)) catch {
      _ => true
    }
  }

  match e {
    Call(name, args) =>
      if aggregate_name(name, args.length()) {
        let columns : Array[(String, String)] = []
        if args.iter().all(a => aggregate_argument_columns(a, columns)) &&
          !columns.is_empty() &&
          columns
          .iter()
          .all(c => {
            !own(context.row, c.0, c.1) &&
            context.outer.iter().any(row => own(row, c.0, c.1))
          }) {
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
) -> Unit raise SqlError {
  if !context.outer.is_empty() &&
    (
      CAP_FUNCTION_AGGREGATES ||
      CAP_FUNCTION_GROUP_CONCAT ||
      CAP_FUNCTION_JSON_AGGREGATE
    ) {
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
    validate_grouped_selection(select, context)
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
) -> Unit raise SqlError {
  let grouped = !select.groups.is_empty() ||
    select.projections.any(p => aggregate(p.expression))
  if !grouped {
    guard select.having is Literal(Integer(1L)) &&
      !select.orders.any(o => aggregate(o.expression)) else {
      fail("unsupported SQL: aggregate context outside aggregate SELECT")
    }
    return
  }
  let extremes = select.projections.any(p => extremum_aggregate(p.expression)) ||
    extremum_aggregate(select.having) ||
    select.orders.any(o => extremum_aggregate(o.expression))
  let representative = CAP_QUERY_AGGREGATE_REPRESENTATIVE &&
    aggregate_representative_plan(select) is Some(_)
  // A key column is one GROUP BY term, under any COLLATE, names.
  let columns : Array[Binding] = []
  if !extremes {
    for g in select.groups {
      if skip_collations(g) is Column(q, n) {
        let found = find_binding(context.row, q, n) catch { _ => None }
        if found is Some(b) {
          columns.push(b)
        }
      }
    }
  }
  let scope = {
    keys: select.groups.map(g => {
      resolved_expression_json(@json.to_json(skip_collations(g)), context)
    }),
    extremes,
    representative,
    context,
    keyed: {
      ..context,
      row: context.row.map(b => {
        if columns
          .iter()
          .any(k => {
            identifier(k.qualifier) == identifier(b.qualifier) &&
            identifier(k.name) == identifier(b.name)
          }) {
          b
        } else {
          { ..b, readable: false, }
        }
      }),
    },
  }
  for p in select.projections {
    validate_group_output(p.expression, scope)
  }
  validate_group_output(select.having, scope)
  for o in select.orders {
    if o.expression is Column("", name) {
      let aliases = select.projections.filter(p => {
        identifier(p.label) == identifier(name)
      })
      if aliases.length() == 1 {
        validate_group_output(aliases[0].expression, scope)
        continue
      }
    }
    validate_group_output(o.expression, scope)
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
