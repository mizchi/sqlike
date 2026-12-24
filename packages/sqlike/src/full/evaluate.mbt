///|
/// A row carries source/affinity metadata independently of its stored values.
priv enum JoinColumn {
  SuppressedJoinColumn
  MergedJoinColumn(Value, String, String)
}

///|
priv struct Binding {
  qualifier : String
  name : String
  display_name : String
  value : Value
  affinity : String
  collation : String
  hidden : Bool
  readable : Bool
  join_column : JoinColumn?
  // 0: ordinary/primitive; 1: direct TVF container; 2: relation provenance.
  json_value : Int32
  // A trigger's new or old row: only a name qualified by new or old reads it.
  pseudo : Bool
}

///|
type Environment = Array[Binding]

///|
priv struct Evaluation {
  store : Store
  params : Array[Value]
  row : Environment
  group : Array[Environment]?
  position : Int32
  outer : Array[Environment]
  ctes : Map[String, Relation]
  depth : Int32
  window_values : Map[String, Value]
  forbid_json_inputs : Bool
  row_metadata : Array[PreparedRowMetadata]
  in_lists : Array[InListFrame]
  in_selects : Array[InSelectFrame]
  // The AS names WHERE, ON, GROUP BY and HAVING subqueries may reach, with
  // the `outer.length()` of the SELECT that has them.
  result_names : Array[(Int32, Array[String])]
  // The evaluations `outer` holds the rows of, innermost first. Rows an
  // evaluation starts with (a trigger's NEW / OLD) come after them and have
  // none. `$outer` evaluates an expression of an enclosing SELECT in its own.
  outer_scopes : Array[Evaluation]
}

///|
priv struct QueryRow {
  output : Environment
  context : Evaluation
  keys : Array[Value]
}

///|
fn binding(name : String, value : Value) -> Binding {
  {
    qualifier: "",
    name,
    display_name: name,
    value,
    affinity: "",
    collation: "binary",
    hidden: false,
    readable: true,
    join_column: None,
    json_value: 0,
    pseudo: false,
  }
}

///|
fn find_binding(
  row : Environment,
  qualifier : String,
  name : String,
) -> Binding? raise SqlError {
  let key = identifier(name)
  let scope = identifier(qualifier)
  let mut found : Binding? = None
  let mut ambiguous = false
  for original in row {
    let b = if scope == "" {
      guard unqualified_binding(original) is Some(value) else { continue }
      value
    } else {
      original
    }
    if !matches_identifier(b.name, key) {
      continue
    }
    if scope == "" {
      if b.pseudo || matches_identifier(b.qualifier, "excluded") {
        continue
      }
      // Projected columns take precedence; retain the first duplicate label.
      if b.qualifier == "" {
        return Some(b)
      }
    } else if !matches_identifier(b.qualifier, scope) {
      continue
    }
    if found is Some(_) {
      ambiguous = true
    } else {
      found = Some(b)
    }
  }
  guard !ambiguous else {
    fail(
      "ambiguous column name: " +
      (if qualifier == "" { "" } else { qualifier + "." }) +
      name,
    )
  }
  found
}

///|
fn find_context(
  ctx : Evaluation,
  qualifier : String,
  name : String,
) -> Binding? raise SqlError {
  if find_binding(ctx.row, qualifier, name) is Some(b) {
    return Some(b)
  }
  for row in ctx.outer {
    if find_binding(row, qualifier, name) is Some(b) {
      return Some(b)
    }
  }
  None
}

///|
fn resolve_context(
  ctx : Evaluation,
  qualifier : String,
  name : String,
) -> Binding raise SqlError {
  match find_context(ctx, qualifier, name) {
    Some(b) => {
      guard b.readable else {
        fail("unsupported physical schema column: " + b.name)
      }
      b
    }
    None =>
      fail(
        if qualifier == "" && double_quoted(name) {
          "no such column: \"\{name}\" - should this be a string literal in single-quotes?"
        } else {
          "no such column: " +
          (if qualifier == "" { "" } else { qualifier + "." }) +
          name
        },
      )
  }
}

///|
fn Evaluation::nested(ctx : Evaluation) -> Evaluation {
  {
    ..ctx,
    row: [],
    window_values: Map([]),
    outer: [ctx.row] + ctx.outer,
    outer_scopes: [ctx] + ctx.outer_scopes,
    group: None,
    position: 0,
    depth: ctx.depth + 1,
    row_metadata: [],
    in_lists: [],
    in_selects: [],
  }
}

///|
fn expression_affinity(
  expression : Expr,
  context : Evaluation,
) -> String raise SqlError {
  match expression {
    Column(q, n) => resolve_context(context, q, n).affinity
    TruthLiteral(value) =>
      find_context(context, "", if value { "true" } else { "false" })
      .map(b => b.affinity)
      .unwrap_or("")
    Cast(_, name) => name
    Collate(e, _) => expression_affinity(e, context)
    Call("$fixed", [_, column, _]) => expression_affinity(column, context)
    Call("$outer", [Literal(Integer(levels)), Literal(Integer(tag)), e]) if CAP_EXPRESSION_SUBQUERY =>
      expression_affinity(e, outer_reading(context, levels, tag))
    ScalarSelect(select) =>
      if CAP_EXPRESSION_SUBQUERY {
        selection_template(
          subquery_metadata_selection(select),
          context.nested(),
        )[0].affinity
      } else {
        fail("catalog capability disabled: expression subquery")
      }
    _ => ""
  }
}

///|
fn expression_collation(
  expression : Expr,
  context : Evaluation,
) -> String raise SqlError {
  if explicit_collation(expression) is Some(name) {
    return name
  }
  match expression {
    Cast(e, _) | Unary("+", e) => expression_collation(e, context)
    Collate(_, name) => name
    Column(q, n) => resolve_context(context, q, n).collation
    TruthLiteral(value) =>
      find_context(context, "", if value { "true" } else { "false" })
      .map(b => b.collation)
      .unwrap_or("binary")
    Call("$fixed", [_, column, _]) => expression_collation(column, context)
    Call("$outer", [Literal(Integer(levels)), Literal(Integer(tag)), e]) if CAP_EXPRESSION_SUBQUERY =>
      expression_collation(e, outer_reading(context, levels, tag))
    ScalarSelect(_) => "binary"
    _ => "binary"
  }
}

///|
fn evaluate(expression : Expr, ctx : Evaluation) -> Value raise SqlError {
  match expression {
    Literal(value) => expression_value(value, ctx.store)
    CurrentTime(name) => {
      guard FEATURE_DATETIME else { fail("feature disabled: dateTime") }
      datetime_call(name, [Text("now")], ctx.store.triggers.clock)
    }
    TruthLiteral(value) =>
      match find_context(ctx, "", if value { "true" } else { "false" }) {
        Some(b) => b.value
        None => boolean(value)
      }
    Parameter(index) => {
      guard index < ctx.params.length() else { fail("missing SQL binding") }
      expression_value(ctx.params[index], ctx.store)
    }
    Column(qualifier, name) =>
      expression_value(resolve_context(ctx, qualifier, name).value, ctx.store)
    Star(_) => fail("SQL * outside result columns or COUNT")
    Cast(e, name) =>
      if CAP_EXPRESSION_CAST {
        guard name != "blob" || ctx.store.encoding.unwrap_or(1) == 1 else {
          fail("unsupported SQL: TEXT to BLOB cast in UTF-16 database")
        }
        cast_value(evaluate(e, ctx), name)
      } else {
        fail("catalog capability disabled: expression cast")
      }
    Collate(e, _) => evaluate(e, ctx)
    Window(_, _, _, _, _) => {
      guard FEATURE_WINDOWS else { fail("feature disabled: windowFunctions") }
      ctx.window_values
      .get(@json.to_json(expression).stringify())
      .unwrap_or(Null)
    }
    RowNumber(_) => {
      guard FEATURE_WINDOWS else { fail("feature disabled: windowFunctions") }
      Integer((ctx.position + 1).to_int64())
    }
    Unary("-", x) if minus_literal(x) is Some(r) => Real(-r)
    Unary(op, e) => unary_value(op, evaluate(e, ctx))
    Binary(op, left, right) => {
      if FEATURE_ROW_VALUES &&
        (row_value_expression(left) || row_value_expression(right)) {
        return compare_row_values(
          op,
          row_value(left, ctx, false),
          row_value(right, ctx, false),
          ctx,
        )
      }
      if op == "and" || op == "or" {
        return and_or_value(expression, op, left, right, ctx)
      }
      let a = evaluate(left, ctx)
      let b = evaluate(right, ctx)
      if comparison_operator(op) {
        compare_expression(op, left, a, right, b, ctx)
      } else {
        binary_value(op, a, b)
      }
    }
    Between(e, low, high) =>
      if CAP_EXPRESSION_BETWEEN {
        if FEATURE_ROW_VALUES && row_value_expression(e) {
          let base = row_value(e, ctx, true)
          let low = compare_row_values(
            ">=",
            base,
            row_value(low, ctx, false),
            ctx,
          )
          let high = compare_row_values(
            "<=",
            base,
            row_value(high, ctx, false),
            ctx,
          )
          return if truth(low) == 0 || truth(high) == 0 {
            Integer(0L)
          } else if low is Null || high is Null {
            Null
          } else {
            Integer(1L)
          }
        }
        let value = evaluate(e, ctx)
        let a = compare_expression(">=", e, value, low, evaluate(low, ctx), ctx)
        let b = compare_expression(
          "<=",
          e,
          value,
          high,
          evaluate(high, ctx),
          ctx,
        )
        if truth(a) == 0 || truth(b) == 0 {
          Integer(0L)
        } else if a is Null || b is Null {
          Null
        } else {
          Integer(1L)
        }
      } else {
        fail("catalog capability disabled: expression between")
      }
    Case(base, arms, otherwise) =>
      if CAP_EXPRESSION_CASE {
        if FEATURE_ROW_VALUES && base is Some(e) && row_value_expression(e) {
          let base = row_value(e, ctx, true)
          for (condition, result) in arms {
            if truth(
                compare_row_values(
                  "=",
                  base,
                  row_value(condition, ctx, false),
                  ctx,
                ),
              ) ==
              1 {
              return evaluate(result, ctx)
            }
          }
          return evaluate(otherwise, ctx)
        }
        let value = base.map(e => evaluate(e, ctx))
        for (condition, result) in arms {
          let matches = if base is Some(e) && value is Some(value) {
            truth(
              compare_expression(
                "=",
                e,
                value,
                condition,
                evaluate(condition, ctx),
                ctx,
              ),
            ) ==
            1
          } else {
            holds(condition, ctx)
          }
          if matches {
            return evaluate(result, ctx)
          }
        }
        evaluate(otherwise, ctx)
      } else {
        fail("catalog capability disabled: expression case")
      }
    InSelect(value, select) =>
      if CAP_EXPRESSION_SUBQUERY && CAP_QUERY_IN_SELECT {
        if OPT_IN_SELECT_LOOKUP {
          if in_select_lookup(expression, ctx) is Some(value) {
            return value
          }
        }
        if FEATURE_ROW_VALUES && row_value_expression(value) {
          return row_in_select(expression, value, select, ctx)
        }
        let left = evaluate(value, ctx)
        let relation = subquery_relation(expression, select, ctx, false)
        let source = subquery_metadata_selection(select)
        let metadata = selection_template(source, ctx.nested())[0]
        let la = expression_affinity(value, ctx)
        let affinity = in_comparison_affinity(la, metadata.affinity)
        let left = apply_affinity(
          merged_comparison_value(value, left, la, ctx),
          affinity,
        )
        let collation = comparison_collation(
          value,
          source.projections[0].expression,
          ctx,
          right_default=Some(metadata.collation),
        )
        let mut unknown = false
        for row in relation.rows {
          let right = apply_affinity(row[0].value, affinity)
          if !(left is Null) &&
            !(right is Null) &&
            compare_stored(ctx.store, left, right, collation) == 0 {
            return Integer(1L)
          }
          if left is Null || right is Null {
            unknown = true
          }
        }
        if unknown {
          Null
        } else {
          Integer(0L)
        }
      } else {
        fail("catalog capability disabled: query inSelect")
      }
    ScalarSelect(select) =>
      if CAP_EXPRESSION_SUBQUERY {
        let relation = subquery_relation(expression, select, ctx, false)
        if relation.rows.is_empty() {
          Null
        } else {
          relation.rows[0][0].value
        }
      } else {
        fail("catalog capability disabled: expression subquery")
      }
    Exists(select) =>
      if CAP_EXPRESSION_SUBQUERY {
        boolean(
          !subquery_relation(expression, select, ctx, true).rows.is_empty(),
        )
      } else {
        fail("catalog capability disabled: expression subquery")
      }
    // An internal reference that name resolution adds, not a SQL function
    // call: a catalog that reads an AS name from a subquery may have none.
    Call("$outer", [Literal(Integer(levels)), Literal(Integer(tag)), e]) if CAP_EXPRESSION_SUBQUERY =>
      evaluate_outer(levels.to_int(), tag.to_int(), e, ctx)
    // A column SQLite's constant propagation fixes (where_terms): its
    // constant with the column's affinity, computed when it is first read.
    Call("$fixed", [Literal(Integer(i)), column, value]) => {
      let key = "$fixed:" + i.to_string()
      match ctx.window_values.get(key) {
        Some(v) => v
        None => {
          let v = expression_value(
            apply_affinity(
              evaluate(value, ctx),
              expression_affinity(column, ctx),
            ),
            ctx.store,
          )
          ctx.window_values[key] = v
          v
        }
      }
    }
    Call(name, args) =>
      if CAP_EXPRESSION_CALL {
        evaluate_call(name, args, ctx)
      } else {
        fail("catalog capability disabled: expression call")
      }
  }
}

///|
fn evaluate_call(
  name : String,
  args : Array[Expr],
  ctx : Evaluation,
) -> Value raise SqlError {
  if FEATURE_ROW_VALUES && name == "$row-column" {
    return row_column_value(args, ctx)
  }
  if CAP_EXPRESSION_SUBQUERY && name == "$misused-aggregate" {
    guard args is [Literal(Text(message))] else {
      fail("unsupported SQL: outer reference")
    }
    fail(message)
  }
  if FEATURE_WINDOWS && name == "$aliased-window" {
    guard args is [Literal(Text(label))] else {
      fail("unsupported SQL: outer reference")
    }
    fail("misuse of aliased window function " + label)
  }
  if OPT_IN_LIST_LOOKUP && CAP_FUNCTION_IN_LIST && name == "in" {
    if in_list_lookup(args, ctx) is Some(value) {
      return value
    }
  }
  if FEATURE_ROW_VALUES &&
    CAP_FUNCTION_IN_LIST &&
    name == "in" &&
    !args.is_empty() &&
    row_value_expression(args[0]) {
    return row_in_list(args, ctx)
  }
  if FEATURE_AGGREGATE_ORDER &&
    !args.is_empty() &&
    filter_input(args[0]) is Call("$aggregate-order", _) {
    return ordered_aggregate(name, args, ctx)
  }
  if CAP_FUNCTION_RAISE && name == "raise" {
    guard !ctx.store.triggers.active.is_empty() else {
      fail("RAISE() may only be used within a trigger-program")
    }
    if trigger_raise_action(args) == "ignore" {
      raise TriggerIgnore
    }
    raise TriggerAbort(text_value(evaluate(args[1], ctx)))
  }
  if FEATURE_SQL_JSON &&
    CAP_FUNCTION_JSON_AGGREGATE &&
    (name == "json_group_array" || name == "json_group_object") {
    return json_aggregate(name, args, ctx)
  }
  if CAP_FUNCTION_GROUP_CONCAT &&
    (name == "group_concat" || name == "string_agg") {
    return group_concat(args, ctx)
  }
  if CAP_FUNCTION_AGGREGATES &&
    ["count", "sum", "total", "avg", "max", "min"].contains(name) &&
    args.length() == 1 {
    let group = ctx.group.unwrap_or([ctx.row])
    let values : Array[Value] = []
    let input = filter_input(args[0])
    let distinct = input is Call("$distinct", _)
    let arg = match input {
      Call("$distinct", [e]) => e
      _ => input
    }
    let predicate = aggregate_predicate(args[0])
    for row in group {
      let here = if arg is Star(_) && predicate is None {
        ctx
      } else {
        { ..ctx, row, group: None, }
      }
      if predicate is Some(p) && !holds(p, here) {
        continue
      }
      let value : Value = if arg is Star(_) {
        Integer(1L)
      } else {
        evaluate(arg, here)
      }
      if !(value is Null) &&
        (
          !distinct ||
          !values.any(v => {
            compare_stored(ctx.store, v, value, expression_collation(arg, ctx)) ==
            0
          })
        ) {
        values.push(value)
      }
    }
    if name == "count" {
      return Integer(values.length().to_int64())
    }
    if values.is_empty() {
      return if name == "total" { Real(0) } else { Null }
    }
    if name == "max" || name == "min" {
      let mut result = values[0]
      for v in values {
        let c = compare_stored(
          ctx.store,
          v,
          result,
          expression_collation(arg, ctx),
        )
        if (name == "max" && c > 0) || (name == "min" && c < 0) {
          result = v
        }
      }
      return result
    }
    let sum = sum_state()
    for value in values {
      sum.add(value)
    }
    return sum.finish(name)
  }

  if CAP_FUNCTION_COALESCE && (name == "coalesce" || name == "ifnull") {
    for e in args {
      let value = evaluate(e, ctx)
      if !(value is Null) {
        return value
      }
    }
    return Null
  }
  if CAP_FUNCTION_CONDITIONAL && (name == "iif" || name == "if") {
    let mut index = 0
    while index + 1 < args.length() {
      if holds(args[index], ctx) {
        return evaluate(args[index + 1], ctx)
      }
      index += 2
    }
    return if index < args.length() { evaluate(args[index], ctx) } else { Null }
  }
  // sqlite3ExprCodeIN compares a list of at most two values in order and
  // stops at the first match (IN_INDEX_NOOP). Only where no index can be
  // driven from it: the left operand reads nothing of the row.
  let in_order = CAP_FUNCTION_IN_LIST &&
    name == "in" &&
    args.length() > 1 &&
    args.length() <= 3 &&
    !(FEATURE_ROW_VALUES && row_value_expression(args[0])) &&
    row_free(args[0], ctx)
  let values = if in_order { [] } else { args.map(e => evaluate(e, ctx)) }
  match name {
    "like" => {
      guard CAP_FUNCTION_LIKE else { fail("catalog capability disabled: like") }
      like_value(values)
    }
    "min" | "max" => {
      guard CAP_FUNCTION_EXTREMA else {
        fail("catalog capability disabled: extrema")
      }
      if values.any(v => v is Null) {
        return Null
      }
      let collation = function_collation(args, ctx, false).unwrap_or("binary")
      let mut best = values[0]
      for v in values[1:] {
        let order = compare_stored(ctx.store, v, best, collation)
        if (name == "min" && order <= 0) || (name == "max" && order > 0) {
          best = v
        }
      }
      best
    }
    "nullif" => {
      guard CAP_FUNCTION_NULLIF else {
        fail("catalog capability disabled: nullif")
      }
      // The first operand with a collating sequence decides, as for scalar
      // min/max: CAST, unary + and lifted outer names keep their column's.
      let collation = function_collation(args, ctx, false).unwrap_or("binary")
      if values[0] is Null ||
        (
          !(values[1] is Null) &&
          compare_stored(ctx.store, values[0], values[1], collation) == 0
        ) {
        Null
      } else {
        values[0]
      }
    }
    "changes" => {
      guard CAP_FUNCTION_CONNECTION_COUNTERS else {
        fail("catalog capability disabled: changes")
      }
      guard values.is_empty() else {
        fail("wrong number of arguments: changes")
      }
      Integer(
        (if ctx.store.triggers.data_depth > 0 {
          ctx.store.triggers.prior_changes
        } else {
          connection_changes(ctx.store)
        }).to_int64(),
      )
    }
    "last_insert_rowid" => {
      guard CAP_FUNCTION_CONNECTION_COUNTERS else {
        fail("catalog capability disabled: last_insert_rowid")
      }
      guard values.is_empty() else {
        fail("wrong number of arguments: last_insert_rowid")
      }
      Integer(ctx.store.last_rowid)
    }
    "random" => {
      guard CAP_FUNCTION_RANDOM else {
        fail("catalog capability disabled: random")
      }
      guard values.is_empty() else { fail("wrong number of arguments: random") }
      Integer(random_integer())
    }
    "randomblob" => {
      guard CAP_FUNCTION_RANDOM else {
        fail("catalog capability disabled: randomblob")
      }
      guard values.length() == 1 else {
        fail("wrong number of arguments: randomblob")
      }
      random_blob(values[0])
    }
    "coalesce" | "ifnull" => {
      guard CAP_FUNCTION_COALESCE else {
        fail("catalog capability disabled: coalesce")
      }
      guard values.length() >= 2 && (name != "ifnull" || values.length() == 2) else {
        fail("wrong number of arguments: coalesce")
      }
      for value in values {
        if !(value is Null) {
          return value
        }
      }
      Null
    }
    "typeof" => {
      guard CAP_FUNCTION_TYPEOF else {
        fail("catalog capability disabled: typeof")
      }
      guard values.length() == 1 else {
        fail("wrong number of arguments: typeof")
      }
      Text(
        match values[0] {
          Null => "null"
          Integer(_) => "integer"
          Real(_) => "real"
          Text(_) => "text"
          Blob(_) => "blob"
        },
      )
    }
    "hex" => {
      guard CAP_FUNCTION_HEX else { fail("catalog capability disabled: hex") }
      guard values.length() == 1 else { fail("wrong number of arguments: hex") }
      let bytes = match values[0] {
        Blob(b) => b
        Text(s) =>
          if ctx.store.encoding.unwrap_or(1) == 1 {
            @utf8.encode(s)
          } else {
            @utf16.encode(
              s,
              endianness=if ctx.store.encoding == Some(2) {
                Little
              } else {
                Big
              },
            )
          }
        other => @utf8.encode(text_value(other))
      }
      let hex = @buffer.Buffer()
      let digits = b"0123456789ABCDEF"
      for b in bytes {
        hex.write_byte(digits[b.to_int() / 16])
        hex.write_byte(digits[b.to_int() % 16])
      }
      Text(@utf8.decode_lossy(hex.to_bytes()))
    }
    "length" => {
      guard CAP_FUNCTION_LENGTH else {
        fail("catalog capability disabled: length")
      }
      guard values.length() == 1 else {
        fail("wrong number of arguments: length")
      }
      match values[0] {
        Null => Null
        Blob(b) => Integer(b.length().to_int64())
        v => {
          let mut count = 0L
          for c in text_value(v).iter() {
            if c == '\u{0}' {
              break
            }
            count += 1L
          }
          Integer(count)
        }
      }
    }
    "lower" | "upper" => {
      guard CAP_FUNCTION_CASE_CONVERSION else {
        fail("catalog capability disabled: case conversion")
      }
      guard values.length() == 1 else {
        fail("wrong number of arguments: case")
      }
      if values[0] is Null {
        Null
      } else {
        let lower = identifier(checked_text_value(values[0]))
        if name == "lower" {
          Text(lower)
        } else {
          let b = @utf8.encode(lower)
            .to_array()
            .map(c => {
              if c >= b'a' && c <= b'z' {
                (c.to_int() - 32).to_byte()
              } else {
                c
              }
            })
          Text(@utf8.decode_lossy(Bytes::from_array(b)))
        }
      }
    }
    "abs" => {
      guard CAP_FUNCTION_ABS else { fail("catalog capability disabled: abs") }
      guard values.length() == 1 else { fail("wrong number of arguments: abs") }
      match values[0] {
        Null => Null
        Integer(n) => {
          guard n != -9223372036854775808L else { fail("integer overflow") }
          Integer(n.abs())
        }
        // A negative zero keeps its sign, as in SQLite's absFunc.
        Real(n) => Real(if n < 0.0 { -n } else { n })
        // TEXT and BLOB are read as REAL (sqlite3_value_double), as in SQLite.
        value => {
          let n = as_double(value)
          Real(if n < 0.0 { -n } else { n })
        }
      }
    }
    "in" => {
      guard CAP_FUNCTION_IN_LIST else {
        fail("catalog capability disabled: in")
      }
      guard args.length() > 0 else { fail("invalid IN") }
      if args.length() == 1 {
        return Integer(0L)
      }
      let left = if in_order { evaluate(args[0], ctx) } else { values[0] }
      // Comparison uses NUMERIC coercion, not REAL storage affinity. Keeping
      // INTEGER RHS values exact avoids rounding beyond 2^53 before equality.
      let a = if left is Null {
        ""
      } else {
        let affinity = expression_affinity(args[0], ctx)
        if affinity == "real" {
          "numeric"
        } else {
          affinity
        }
      }
      // A NULL left operand still computes every value.
      let mut unknown = left is Null
      for i = 1; i < args.length(); i = i + 1 {
        let value = if in_order { evaluate(args[i], ctx) } else { values[i] }
        if left is Null || value is Null {
          unknown = true
        } else if compare_stored(
            ctx.store,
            left,
            apply_affinity(value, a),
            expression_collation(args[0], ctx),
          ) ==
          0 {
          return Integer(1L)
        }
      }
      if unknown {
        Null
      } else {
        Integer(0L)
      }
    }
    _ =>
      if FEATURE_SQL_JSON && json_arity(name, values.length()) {
        json_call(name, args, values, ctx)
      } else if FEATURE_DATETIME && datetime_arity(name, values.length()) {
        datetime_call(name, values, ctx.store.triggers.clock)
      } else {
        scalar_call(name, values, ctx.store.encoding.unwrap_or(1))
      }
  }
}

///|
fn row_environment(
  table : Table,
  row : StoredRow,
  qualifier : String,
  pseudo~ : Bool = false,
) -> Environment {
  let result = table.columns.mapi((i, c) => {
    qualifier,
    name: c.name,
    display_name: c.name,
    value: row.values[i],
    affinity: column_affinity(table, c),
    collation: c.collation,
    hidden: false,
    readable: true,
    join_column: None,
    json_value: 0,
    pseudo,
  })
  if !table.without_rowid {
    let ipk = integer_primary(table)
    for name in ["rowid", "_rowid_", "oid"] {
      if !table.columns.any(c => identifier(c.name) == name) {
        result.push({
          qualifier,
          name,
          display_name: if ipk >= 0 {
            table.columns[ipk].name
          } else {
            "rowid"
          },
          value: Integer(row.id),
          affinity: "integer",
          collation: "binary",
          hidden: true,
          readable: true,
          join_column: None,
          json_value: 0,
          pseudo,
        })
      }
    }
  }
  result
}

///|
/// Layout metadata is immutable within one statement; only values vary by row.
fn row_environment_from(layout : Environment, row : StoredRow) -> Environment {
  layout.mapi((i, b) => {
    ..b,
    value: if b.hidden {
      Integer(row.id)
    } else {
      row.values[i]
    },
  })
}

///|
fn aggregate(expression : Expr) -> Bool {
  if !CAP_FUNCTION_AGGREGATES &&
    !CAP_FUNCTION_GROUP_CONCAT &&
    !CAP_FUNCTION_JSON_AGGREGATE {
    return false
  }
  match expression {
    // An expression of an enclosing SELECT is a constant here; a copy placed
    // in this SELECT is its own.
    Call("$outer", [Literal(Integer(levels)), _, e]) =>
      levels == 0L && aggregate(e)
    Call(name, args) =>
      aggregate_name(name, args.length()) || args.any(aggregate)
    Binary(_, a, b) => aggregate(a) || aggregate(b)
    // An aggregate SQLite gives this SELECT from a subquery's arguments.
    InSelect(e, _) =>
      aggregate(e) ||
      (
        CAP_EXPRESSION_SUBQUERY &&
        !subquery_lifted_aggregates(expression).is_empty()
      )
    ScalarSelect(_) | Exists(_) =>
      CAP_EXPRESSION_SUBQUERY &&
      !subquery_lifted_aggregates(expression).is_empty()
    Between(e, a, b) => aggregate(e) || aggregate(a) || aggregate(b)
    Case(base, arms, otherwise) =>
      base.map(aggregate).unwrap_or(false) ||
      arms.any(arm => aggregate(arm.0) || aggregate(arm.1)) ||
      aggregate(otherwise)
    Unary(_, e) | Collate(e, _) | Cast(e, _) => aggregate(e)
    Window(_, args, partitions, orders, _) =>
      args.any(aggregate) ||
      partitions.any(aggregate) ||
      orders.any(o => aggregate(o.expression))
    _ => false
  }
}

///|
fn project(
  projections : Array[Projection],
  ctx : Evaluation,
) -> Environment raise SqlError {
  let output : Environment = []
  for p in projections {
    if p.expression is Star(q) {
      for b in ctx.row {
        if !b.hidden &&
          (q != "" || !(b.join_column is Some(SuppressedJoinColumn))) &&
          (q == "" || identifier(b.qualifier) == identifier(q)) {
          guard b.readable else {
            fail("unsupported physical schema column: " + b.name)
          }
          output.push({
            ..(if b.join_column is Some(MergedJoinColumn(_, _, _)) {
              unqualified_binding(b).unwrap()
            } else {
              b
            }),
            qualifier: "",
            join_column: None,
            json_value: if FEATURE_JSON_TABLE && b.json_value > 0 {
              2
            } else {
              0
            },
          })
        }
      }
    } else {
      output.push({
        qualifier: "",
        name: projection_name(p, ctx),
        display_name: projection_name(p, ctx),
        value: match p.expression {
          Column(q, n) => resolve_context(ctx, q, n).value
          _ => evaluate(p.expression, ctx)
        },
        affinity: expression_affinity(p.expression, ctx),
        collation: expression_collation(p.expression, ctx),
        hidden: false,
        readable: true,
        join_column: None,
        json_value: if FEATURE_JSON_TABLE &&
          p.expression is Column(q, n) &&
          resolve_context(ctx, q, n).json_value > 0 {
          2
        } else {
          0
        },
        pseudo: false,
      })
    }
  }
  output
}

///|
fn result_json(rows : Array[Environment]) -> Json {
  Json::array(
    rows.map(row => {
      let object : Map[String, Json] = Map([])
      for b in row {
        if !b.hidden {
          object[b.name] = value_json(b.value)
        }
      }
      Json::object(object)
    }),
  )
}

///|
/// INTEGER PRIMARY KEY aliases use the declared column name unless AS is given.
fn projection_name(p : Projection, ctx : Evaluation) -> String raise SqlError {
  if !p.explicit_label && p.expression is Column(q, n) {
    resolve_context(ctx, q, n).display_name
  } else {
    p.label
  }
}

///|
/// Comparison keeps expression affinity while evaluating each operand once.
fn compare_expression(
  op : String,
  left : Expr,
  a : Value,
  right : Expr,
  b : Value,
  ctx : Evaluation,
) -> Value raise SqlError {
  if (op == "is" || op == "is not") &&
    right is TruthLiteral(expected) &&
    find_context(ctx, "", if expected { "true" } else { "false" }) is None {
    return boolean((truth(a) == (if expected { 1 } else { 0 })) == (op == "is"))
  }
  if a is Null || b is Null {
    if op == "is" || op == "is not" {
      boolean((a is Null && b is Null) == (op == "is"))
    } else {
      Null
    }
  } else {
    let la = expression_affinity(left, ctx)
    let ra = expression_affinity(right, ctx)
    let a = merged_comparison_value(left, a, la, ctx)
    let b = merged_comparison_value(right, b, ra, ctx)
    let collation = comparison_collation(left, right, ctx)
    compare_nonnull(op, a, b, la, ra, collation, ctx.store)
  }
}

///|
fn aggregate_number(value : Value) -> Value {
  let parsed = numeric(value, true)
  match parsed {
    Integer(_) | Real(_) => parsed
    _ => Real(as_double(value))
  }
}

///|
/// The REAL literal a minus folds into, as SQLite's parser and code generator
/// do: a minus takes the place of a unary plus, and one on a REAL literal is
/// the negative literal (-0.0 stays negative).
fn minus_literal(e : Expr) -> Double? {
  match e {
    Literal(Real(r)) => Some(r)
    Unary("+", x) => minus_literal(x)
    _ => None
  }
}

///|
fn unary_value(op : String, value : Value) -> Value {
  if op == "not" {
    let t = truth(value)
    if t == -1 {
      Null
    } else {
      boolean(t == 0)
    }
  } else if op == "+" {
    value
  } else if op == "~" {
    if value is Null {
      Null
    } else {
      Integer(integer_value(value) ^ -1L)
    }
  } else {
    match numeric(value, false) {
      Null => Null
      Integer(n) =>
        if n == -9223372036854775808L {
          Real(9223372036854775808.0)
        } else {
          Integer(-n)
        }
      // Any other minus is 0 - x, whose zero is positive.
      Real(n) => Real(0.0 - n)
      _ => Integer(0L)
    }
  }
}

///|
/// The truth SQLite gives an AND/OR operand without computing it
/// (ExprAlwaysTrue/ExprAlwaysFalse): an integer literal that fits a 32-bit int,
/// or TRUE/FALSE that names no column. -1 for every other operand.
fn literal_truth(e : Expr, ctx : Evaluation) -> Int32 raise SqlError {
  match e {
    Literal(Integer(n)) if n >= 0L && n <= 2147483647L =>
      if n == 0L {
        0
      } else {
        1
      }
    TruthLiteral(v) if find_context(ctx, "", if v { "true" } else { "false" })
      is None => if v { 1 } else { 0 }
    _ => -1
  }
}

///|
/// sqlite3ExprSimplifiedAndOr: the operand left once a literal operand decides
/// or drops the other one, applied to the operands first. `e` itself when no
/// operand goes.
fn simplified_and_or(e : Expr, ctx : Evaluation) -> Expr raise SqlError {
  guard e is Binary(op, left, right) && (op == "and" || op == "or") else {
    return e
  }
  let left = simplified_and_or(left, ctx)
  let right = simplified_and_or(right, ctx)
  let l = literal_truth(left, ctx)
  let r = literal_truth(right, ctx)
  if l == 1 || r == 0 {
    if op == "and" {
      right
    } else {
      left
    }
  } else if r == 1 || l == 0 {
    if op == "and" {
      left
    } else {
      right
    }
  } else {
    e
  }
}

///|
/// AND/OR as a value, computed the way SQLite codes it (exprCodeTargetAndOr):
/// both operands are computed, except that a literal operand can settle the
/// result alone, and an operand that holds a subquery is skipped when the
/// other one settles the result. The other operand goes first then.
fn and_or_value(
  e : Expr,
  op : String,
  left : Expr,
  right : Expr,
  ctx : Evaluation,
) -> Value raise SqlError {
  let simple = simplified_and_or(e, ctx)
  if !physical_equal(simple, e) {
    return match truth(evaluate(simple, ctx)) {
      -1 => Null
      t => Integer(t.to_int64())
    }
  }
  let settles = if op == "and" { 0 } else { 1 }
  if has_subquery(left) && !has_subquery(right) {
    let b = evaluate(right, ctx)
    if truth(b) == settles {
      return Integer(settles.to_int64())
    }
    binary_value(op, evaluate(left, ctx), b)
  } else {
    let a = evaluate(left, ctx)
    if has_subquery(right) && truth(a) == settles {
      return Integer(settles.to_int64())
    }
    binary_value(op, a, evaluate(right, ctx))
  }
}

///|
/// Whether a condition holds, tested the way SQLite tests a WHERE term, a CASE
/// WHEN, HAVING, FILTER and a join's ON (sqlite3ExprIfFalse with
/// SQLITE_JUMPIFNULL): AND and OR stop at the first operand that settles the
/// test, so a false or NULL operand of AND fails it at once. A LEFT JOIN's ON
/// passes `literals=false`: SQLite does not fold its literal operands.
fn holds(
  e : Expr,
  ctx : Evaluation,
  literals~ : Bool = true,
) -> Bool raise SqlError {
  !jumps(e, ctx, false, true, literals)
}

///|
/// Whether a CHECK constraint passes: it holds or is NULL
/// (sqlite3ExprIfTrue with SQLITE_JUMPIFNULL).
fn check_passes(e : Expr, ctx : Evaluation) -> Bool raise SqlError {
  jumps(e, ctx, true, true, true)
}

///|
/// sqlite3ExprIfTrue (`want` true) and sqlite3ExprIfFalse (`want` false):
/// whether the jump is taken, that is whether `e` is `want`, or NULL when
/// `on_null`. The operands are computed in the order SQLite computes them and
/// only until the result is settled.
fn jumps(
  e : Expr,
  ctx : Evaluation,
  want : Bool,
  on_null : Bool,
  literals : Bool,
) -> Bool raise SqlError {
  match e {
    Binary(op, left, right) if op == "and" || op == "or" => {
      if literals {
        let simple = simplified_and_or(e, ctx)
        if !physical_equal(simple, e) {
          return jumps(simple, ctx, want, on_null, literals)
        }
      }
      // exprEvalRhsFirst: when only the left operand holds a subquery, the
      // right one is tested first.
      let (left, right) = if CAP_EXPRESSION_SUBQUERY &&
        has_subquery(left) &&
        !has_subquery(right) {
        (right, left)
      } else {
        (left, right)
      }
      if (op == "and") == want {
        // IfTrue(A AND B) and IfFalse(A OR B) leave as soon as A settles the
        // other way; a NULL A goes on to B only when NULL does not jump.
        !jumps(left, ctx, !want, !on_null, literals) &&
        jumps(right, ctx, want, on_null, literals)
      } else {
        jumps(left, ctx, want, on_null, literals) ||
        jumps(right, ctx, want, on_null, literals)
      }
    }
    Unary("not", x) => jumps(x, ctx, !want, on_null, literals)
    // exprCodeBetween: `x >= low AND x <= high`, the AND jumping as above.
    // Only where no index can be sought with the bounds: x reads nothing of
    // the row, so computing it twice is computing it once. SQLite's AND has
    // no subquery flag, so it never tests the high bound first.
    Between(x, low, high) if CAP_EXPRESSION_BETWEEN &&
      !(FEATURE_ROW_VALUES && [x, low, high].any(row_value_expression)) &&
      !has_subquery(low) &&
      row_free(x, ctx) =>
      jumps(
        Binary("and", Binary(">=", x, low), Binary("<=", x, high)),
        ctx,
        want,
        on_null,
        literals,
      )
    Binary(op, x, TruthLiteral(v)) if (op == "is" || op == "is not") &&
      find_context(ctx, "", if v { "true" } else { "false" }) is None => {
      // x IS TRUE and x IS NOT FALSE hold when x does; IS FALSE and
      // IS NOT TRUE when x fails. NULL settles IS NOT either way.
      let negated = op == "is not"
      jumps(x, ctx, (v != negated) == want, want == negated, literals)
    }
    _ => {
      let t = if literals { literal_truth(e, ctx) } else { -1 }
      let t = if t >= 0 { t } else { truth(evaluate(e, ctx)) }
      if t < 0 {
        on_null
      } else {
        (t == 1) == want
      }
    }
  }
}

///|
fn binary_value(op : String, a : Value, b : Value) -> Value raise SqlError {
  if op == "and" || op == "or" {
    let a = truth(a)
    let b = truth(b)
    if op == "and" {
      if a == 0 || b == 0 {
        Integer(0L)
      } else if a < 0 || b < 0 {
        Null
      } else {
        Integer(1L)
      }
    } else if a == 1 || b == 1 {
      Integer(1L)
    } else if a < 0 || b < 0 {
      Null
    } else {
      Integer(0L)
    }
  } else if ["+", "-", "*", "/", "%"].contains(op) {
    arithmetic(op, a, b)
  } else if op == "<<" || op == ">>" {
    shift_value(op, a, b)
  } else if op == "&" || op == "|" {
    if a is Null || b is Null {
      Null
    } else {
      let x = integer_value(a)
      let y = integer_value(b)
      Integer(if op == "&" { x & y } else { x | y })
    }
  } else if op == "||" {
    if a is Null || b is Null {
      Null
    } else {
      Text(checked_text_value(a) + checked_text_value(b))
    }
  } else if op == "like" {
    guard CAP_FUNCTION_LIKE else { fail("catalog capability disabled: like") }
    like_value([b, a])
  } else {
    fail("unsupported SQL operator: " + op)
  }
}

///|
fn comparison_operator(op : String) -> Bool {
  match op {
    "=" | "==" | "!=" | "<>" | "<" | ">" | "<=" | ">=" | "is" | "is not" => true
    _ => false
  }
}

///|
fn compare_nonnull(
  op : String,
  a : Value,
  b : Value,
  la : String,
  ra : String,
  collation : String,
  store : Store,
) -> Value raise SqlError {
  let a = if ["integer", "numeric", "real"].contains(ra) &&
    !["integer", "numeric", "real"].contains(la) {
    apply_affinity(a, "numeric")
  } else if ra == "text" && la == "" {
    apply_affinity(a, "text")
  } else {
    a
  }
  let b = if ["integer", "numeric", "real"].contains(la) &&
    !["integer", "numeric", "real"].contains(ra) {
    apply_affinity(b, "numeric")
  } else if la == "text" && ra == "" {
    apply_affinity(b, "text")
  } else {
    b
  }
  let comparison = compare_stored(store, a, b, collation)
  boolean(
    match op {
      "=" | "==" | "is" => comparison == 0
      "<>" | "!=" | "is not" => comparison != 0
      "<" => comparison < 0
      ">" => comparison > 0
      "<=" => comparison <= 0
      ">=" => comparison >= 0
      _ => fail("unsupported SQL operator: " + op)
    },
  )
}
