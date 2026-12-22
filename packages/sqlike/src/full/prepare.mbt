///|
/// Resolve names and reject unsupported expressions before changing any row.
/// This phase does not execute scalar functions (an empty result may skip them).
fn prepare_expression(
  e : Expr,
  ctx : Evaluation,
  aggregates : Bool,
  windows : Bool,
) -> Unit raise SqlError {
  match e {
    Literal(_) | Parameter(_) => ()
    // TRUE/FALSE read a same-named column; an unreadable one fails like a
    // column reference (the correlation probe for statement-once subqueries).
    TruthLiteral(value) => {
      let name = if value { "true" } else { "false" }
      if !ctx.result_names.is_empty() {
        check_result_name_scope(ctx, name)
      }
      if CAP_EXPRESSION_SUBQUERY &&
        find_context(ctx, "", name) is Some(b) &&
        !b.readable {
        fail("unsupported physical schema column: " + b.name)
      }
    }
    CurrentTime(name) => {
      guard FEATURE_DATETIME else { fail("feature disabled: dateTime") }
      guard ["date", "time", "datetime"].contains(name) else {
        fail("unsupported SQL current time: " + name)
      }
    }
    Column(q, n) => {
      if q == "" && !ctx.result_names.is_empty() {
        check_result_name_scope(ctx, n)
      }
      let found = resolve_context(ctx, q, n)
      guard !FEATURE_JSON_TABLE ||
        !ctx.forbid_json_inputs ||
        !found.hidden ||
        !["json", "root"].contains(found.name) else {
        fail("unsupported JSON table input constraint")
      }
    }
    Star(_) => fail("unsupported * expression")
    Unary(op, e) => {
      guard ["+", "-", "not", "~"].contains(op) else {
        fail("unsupported SQL unary operator: " + op)
      }
      prepare_expression(e, ctx, aggregates, windows)
    }
    Collate(e, name) => {
      validate_collation(name)
      prepare_expression(e, ctx, aggregates, windows)
    }
    Cast(e, target) =>
      if CAP_EXPRESSION_CAST {
        guard ["integer", "real", "numeric", "text", "blob"].contains(target) else {
          fail("unsupported SQL cast: " + target)
        }
        prepare_expression(e, ctx, aggregates, windows)
      } else {
        fail("catalog capability disabled: expression cast")
      }
    Binary(op, a, b) => {
      if FEATURE_ROW_VALUES &&
        (row_value_expression(a) || row_value_expression(b)) {
        guard comparison_operator(op) else { fail("row value misused") }
        let width = prepare_row_value(a, ctx, aggregates, windows)
        guard prepare_row_value(b, ctx, aggregates, windows) == width else {
          fail("row value size mismatch")
        }
        return
      }
      if CAP_CATALOG_SPECIALIZED && !CAP_FUNCTION_LIKE && op == "like" {
        fail("catalog capability disabled: function like")
      }
      guard [
        "+", "-", "*", "/", "%", "<<", ">>", "&", "|", "||", "and", "or", "=", "==",
        "!=", "<>", "<", ">", "<=", ">=", "is", "is not", "like",
      ].contains(op) else {
        fail("unsupported SQL binary operator: " + op)
      }
      prepare_expression(a, ctx, aggregates, windows)
      prepare_expression(b, ctx, aggregates, windows)
    }
    Between(e, a, b) =>
      if CAP_EXPRESSION_BETWEEN {
        if FEATURE_ROW_VALUES && row_value_expression(e) {
          let width = prepare_row_value(e, ctx, aggregates, windows)
          guard prepare_row_value(a, ctx, aggregates, windows) == width &&
            prepare_row_value(b, ctx, aggregates, windows) == width else {
            fail("row value size mismatch")
          }
          return
        }
        prepare_expression(e, ctx, aggregates, windows)
        prepare_expression(a, ctx, aggregates, windows)
        prepare_expression(b, ctx, aggregates, windows)
      } else {
        fail("catalog capability disabled: expression between")
      }
    Case(base, arms, otherwise) =>
      if CAP_EXPRESSION_CASE {
        if FEATURE_ROW_VALUES && base is Some(e) && row_value_expression(e) {
          let width = prepare_row_value(e, ctx, aggregates, windows)
          for (condition, value) in arms {
            guard prepare_row_value(condition, ctx, aggregates, windows) ==
              width else {
              fail("row value size mismatch")
            }
            prepare_expression(value, ctx, aggregates, windows)
          }
          prepare_expression(otherwise, ctx, aggregates, windows)
          return
        }
        if base is Some(e) {
          prepare_expression(e, ctx, aggregates, windows)
        }
        for (condition, value) in arms {
          prepare_expression(condition, ctx, aggregates, windows)
          prepare_expression(value, ctx, aggregates, windows)
        }
        prepare_expression(otherwise, ctx, aggregates, windows)
      } else {
        fail("catalog capability disabled: expression case")
      }
    InSelect(value, select) =>
      if CAP_EXPRESSION_SUBQUERY && CAP_QUERY_IN_SELECT {
        validate_runtime_query_part("inSelect")
        if FEATURE_ROW_VALUES && row_value_expression(value) {
          let width = prepare_row_value(value, ctx, aggregates, windows)
          guard row_select_metadata(select, ctx).length() == width else {
            fail("row value size mismatch")
          }
          return
        }
        prepare_expression(value, ctx, aggregates, windows)
        guard selection_template(select, ctx.nested()).length() == 1 else {
          fail("sub-select returns more than one column")
        }
      } else {
        fail("catalog capability disabled: query inSelect")
      }
    ScalarSelect(select) =>
      if CAP_EXPRESSION_SUBQUERY {
        guard selection_template(select, ctx.nested()).length() == 1 else {
          fail("sub-select returns more than one column")
        }
      } else {
        fail("catalog capability disabled: expression subquery")
      }
    Exists(select) =>
      if CAP_EXPRESSION_SUBQUERY {
        ignore(selection_template(select, ctx.nested()))
      } else {
        fail("catalog capability disabled: expression subquery")
      }
    Window(name, args, partitions, orders, frame) => {
      guard FEATURE_WINDOWS else { fail("feature disabled: windowFunctions") }
      if window_reference_parts(frame) is Some((target, _)) {
        guard windows else { fail("misuse of window function: " + name) }
        fail("no such window: " + target)
      }
      guard window_frame_kind(frame.kind).0 != "" else {
        fail("unsupported SQL window frame: " + frame.kind)
      }
      // The parser's sqlite3WindowAlloc() check, again for decoded IR.
      guard window_frame_bounds_ordered(frame.start, frame.end) else {
        fail("unsupported frame specification")
      }
      // sqlite3WindowUpdate(), before a built-in function's own frame.
      guard window_frame_kind(frame.kind).0 != "range" ||
        orders.length() == 1 ||
        !(frame.start is (Preceding(_) | Following(_)) ||
        frame.end is (Preceding(_) | Following(_))) else {
        fail(
          "RANGE with offset PRECEDING/FOLLOWING requires one ORDER BY expression",
        )
      }
      guard windows && window_arity(name, args.length()) else {
        fail("misuse of window function: " + name)
      }
      guard !args.any(e => filter_input(e) is Call("$distinct", _)) else {
        fail("DISTINCT is not supported for window functions")
      }
      for i, e in args {
        if i == 0 && e is Call("$filter", _) {
          prepare_filtered_argument(e, ctx, name, true, args.length())
          continue
        }
        if i == 0 && e is Call("$aggregate-order", _) {
          prepare_ordered_argument(e, ctx, name, true, args.length())
          continue
        }
        if !(e is Star(_)) {
          prepare_expression(e, ctx, true, false)
        } else {
          guard name == "count" else { fail("invalid window *") }
        }
      }
      for e in partitions {
        prepare_expression(e, ctx, true, false)
      }
      for o in orders {
        prepare_expression(ordering_expression(o.expression), ctx, true, false)
      }
      for bound in [frame.start, frame.end] {
        match bound {
          Preceding(e) | Following(e) =>
            prepare_expression(e, { ..ctx, row: [], }, false, false)
          _ => ()
        }
      }
    }
    RowNumber(orders) => {
      guard FEATURE_WINDOWS else { fail("feature disabled: windowFunctions") }
      guard windows else { fail("misuse of window function") }
      for o in orders {
        prepare_expression(ordering_expression(o.expression), ctx, false, false)
      }
    }
    Call("$outer", [Literal(Integer(levels)), Literal(Integer(tag)), e]) if CAP_EXPRESSION_SUBQUERY =>
      prepare_outer(levels, tag, e, ctx, aggregates, windows)
    Call("$aliased-window", [Literal(Text(label))]) if FEATURE_WINDOWS =>
      fail("misuse of aliased window function " + label)
    Call("$misused-aggregate", [Literal(Text(message))]) if CAP_EXPRESSION_SUBQUERY =>
      fail(message)
    // The LIMIT <> 0 of a scalar or EXISTS subquery (`subquery_relation`).
    Call("$nonzero", [e]) if CAP_EXPRESSION_SUBQUERY =>
      prepare_expression(e, ctx, aggregates, windows)
    Call(name, args) =>
      if CAP_EXPRESSION_CALL {
        // IN is a lowered SQL operator, not a variadic function invocation.
        guard name == "in" || args.length() <= 1000 else {
          fail("SQL function argument limit")
        }
        validate_runtime_call(name, args.length())
        validate_runtime_json_values(name, args)
        if FEATURE_JSON_TABLE &&
          runtime_json_values(name, args).any(e => json_table_ambiguous(e, ctx)) {
          fail(
            "unsupported JSON table subtype through relation boundary or extrema",
          )
        }
        validate_function_features(name)
        if FEATURE_ROW_VALUES && name == "$row-column" {
          prepare_row_column(args, ctx)
          return
        }
        if FEATURE_ROW_VALUES && name == "in" && args.any(row_value_expression) {
          let width = prepare_row_value(args[0], ctx, aggregates, windows)
          for i in 1..<args.length() {
            guard prepare_row_value(args[i], ctx, aggregates, windows) == width else {
              fail("row value size mismatch")
            }
          }
          return
        }
        if name == "$distinct" {
          guard aggregates && args.length() == 1 else {
            fail("misuse of DISTINCT aggregate")
          }
          prepare_expression(args[0], ctx, false, false)
          return
        }
        if name == "raise" {
          guard CAP_FUNCTION_RAISE else {
            fail("catalog capability disabled: raise")
          }
          guard !ctx.store.triggers.active.is_empty() else {
            fail("RAISE() may only be used within a trigger-program")
          }
          ignore(trigger_raise_action(args))
          if args.length() == 2 {
            prepare_expression(args[1], ctx, false, false)
          }
          return
        }
        let grouped = aggregate_name(name, args.length())
        if grouped {
          guard aggregates &&
            (
              args.length() == 1 ||
              (
                (
                  name == "group_concat" ||
                  name == "string_agg" ||
                  name == "json_group_object"
                ) &&
                args.length() == 2
              )
            ) &&
            (name != "string_agg" || args.length() == 2) &&
            (name != "json_group_object" || args.length() == 2) else {
            fail("misuse of aggregate function: " + name)
          }
        } else {
          let valid = match name {
            "changes" | "last_insert_rowid" | "random" => args.length() == 0
            "randomblob" => args.length() == 1
            "coalesce" => args.length() >= 2
            "ifnull" => args.length() == 2
            "typeof" | "hex" | "length" | "lower" | "upper" | "abs" =>
              args.length() == 1
            "in" => args.length() >= 1
            _ =>
              scalar_arity(name, args.length()) ||
              json_arity(name, args.length()) ||
              datetime_arity(name, args.length())
          }
          guard valid else {
            fail("unsupported SQL function or arity: " + name)
          }
          // SQLite accepts only a floating-point literal token here. Without
          // the group, scalar_call rejects the call, so the check is dropped.
          if CAP_FUNCTION_LIKELIHOOD && name == "likelihood" {
            guard args[1] is Literal(Real(p)) && p >= 0.0 && p <= 1.0 else {
              fail(
                "second argument to likelihood() must be a constant between 0.0 and 1.0",
              )
            }
          }
        }
        for i, arg in args {
          if i == 0 && arg is Call("$filter", _) {
            prepare_filtered_argument(arg, ctx, name, false, args.length())
          } else if i == 0 && arg is Call("$aggregate-order", _) {
            prepare_ordered_argument(arg, ctx, name, false, args.length())
          } else if arg is Star(_) {
            guard name == "count" else {
              fail("unsupported function * argument")
            }
          } else if arg is Call("$distinct", [e]) {
            guard grouped && args.length() == 1 else {
              fail("DISTINCT aggregates require one argument")
            }
            prepare_expression(e, ctx, false, false)
          } else {
            prepare_expression(
              arg,
              ctx,
              aggregates && !grouped,
              windows && !grouped,
            )
          }
        }
      } else {
        fail("catalog capability disabled: expression call")
      }
  }
}

///|
fn project_template(
  projections : Array[Projection],
  ctx : Evaluation,
) -> Environment raise SqlError {
  let output : Environment = []
  for projection in projections {
    if projection.expression is Star(q) {
      let columns = ctx.row.filter(b => {
        !b.hidden &&
        (q != "" || !(b.join_column is Some(SuppressedJoinColumn))) &&
        (q == "" || identifier(b.qualifier) == identifier(q))
      })
      guard !columns.is_empty() else {
        fail("no such table in * expression: " + q)
      }
      for b in columns {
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
          value: Null,
          join_column: None,
          json_value: if FEATURE_JSON_TABLE && b.json_value > 0 {
            2
          } else {
            0
          },
        })
      }
    } else {
      prepare_expression(projection.expression, ctx, true, true)
      let tvf_origin = FEATURE_JSON_TABLE &&
        json_table_origin(projection.expression, ctx)
      // A result column inherits affinity/collation only from a direct reference.
      output.push({
        ..binding(projection_name(projection, ctx), Null),
        json_value: if tvf_origin {
          2
        } else {
          0
        },
        affinity: expression_affinity(projection.expression, ctx),
        collation: expression_collation(projection.expression, ctx),
      })
    }
  }
  output
}

///|
fn prepare_returning(
  projections : Array[Projection],
  ctx : Evaluation,
) -> Unit raise SqlError {
  for p in projections {
    if !(p.expression is Star(_)) {
      prepare_expression(p.expression, ctx, false, false)
    }
  }
  ignore(project_template(projections, ctx))
}

///|
fn constant_default(expression : Expr) -> Bool {
  match expression {
    Literal(_) | TruthLiteral(_) | CurrentTime(_) => true
    Unary(_, e) | Cast(e, _) | Collate(e, _) => constant_default(e)
    Binary(_, a, b) => constant_default(a) && constant_default(b)
    Call(_, args) => args.all(constant_default)
    Between(e, a, b) =>
      constant_default(e) && constant_default(a) && constant_default(b)
    Case(base, arms, otherwise) =>
      base.map(constant_default).unwrap_or(true) &&
      arms.all(pair => constant_default(pair.0) && constant_default(pair.1)) &&
      constant_default(otherwise)
    _ => false
  }
}

///|
fn literal_default(expression : Expr) -> Bool {
  match expression {
    Literal(_) | TruthLiteral(_) => true
    Unary("+" | "-", e) => literal_default(e)
    _ => false
  }
}

///|
fn prepare_default(store : Store, col : ColumnDef) -> Unit raise SqlError {
  if FEATURE_GENERATED_COLUMNS && generated_column(col) {
    return
  }
  guard constant_default(col.default_value) else {
    fail("unsupported SQL DEFAULT expression")
  }
  prepare_expression(
    col.default_value,
    { ..evaluation(store, [], []), outer: [], },
    false,
    false,
  )
}

///|
fn has_parameter(expression : Expr) -> Bool {
  match expression {
    Parameter(_) => true
    Unary(_, e) | Collate(e, _) | Cast(e, _) => has_parameter(e)
    Binary(_, a, b) => has_parameter(a) || has_parameter(b)
    InSelect(e, _) => has_parameter(e)
    Between(e, a, b) => has_parameter(e) || has_parameter(a) || has_parameter(b)
    Case(base, arms, otherwise) =>
      base.map(has_parameter).unwrap_or(false) ||
      arms.any(arm => has_parameter(arm.0) || has_parameter(arm.1)) ||
      has_parameter(otherwise)
    Call(_, args) => args.any(has_parameter)
    _ => false
  }
}

///|
fn has_subquery(e : Expr) -> Bool {
  match e {
    ScalarSelect(_) | Exists(_) | InSelect(_, _) => true
    Unary(_, e) | Collate(e, _) | Cast(e, _) => has_subquery(e)
    Binary(_, a, b) => has_subquery(a) || has_subquery(b)
    Between(e, a, b) => has_subquery(e) || has_subquery(a) || has_subquery(b)
    Case(base, arms, otherwise) =>
      base.map(has_subquery).unwrap_or(false) ||
      arms.any(arm => has_subquery(arm.0) || has_subquery(arm.1)) ||
      has_subquery(otherwise)
    // A fixed column's constant has none (constant_term).
    Call("$fixed", _) => false
    Call(_, args) => args.any(has_subquery)
    _ => false
  }
}
