///|
/// Result columns survive even when a CTE/view produces no rows.
priv struct Relation {
  rows : Array[Environment]
  template : Environment
}

///|
/// Virtual schema rows use the same evaluator as user tables.
fn schema_binding(name : String, value : Value) -> Binding {
  {
    ..binding(name, value),
    // Logical schemas do not track SQLite's physical page allocation or the
    // persistent sqlite_schema rowids. Never expose placeholder values.
    readable: name != "rootpage" && name != "rowid",
    affinity: if name == "rootpage" || name == "rowid" {
      "integer"
    } else {
      "text"
    },
  }
}

///|
fn schema_rows(store : Store) -> Array[Environment] {
  let rows : Array[Environment] = []
  for table in store.tables {
    rows.push([
      schema_binding("type", Text("table")),
      schema_binding("name", Text(table.name)),
      schema_binding("tbl_name", Text(table.name)),
      schema_binding("rootpage", Integer(0L)),
      schema_binding("sql", Text(table.sql)),
      {
        ..schema_binding("rowid", Integer((rows.length() + 1).to_int64())),
        hidden: true,
      },
    ])
  }
  for object in store.objects {
    rows.push([
      schema_binding("type", Text(object.kind)),
      schema_binding("name", Text(object.name)),
      schema_binding("tbl_name", Text(object.table)),
      schema_binding("rootpage", Integer(0L)),
      schema_binding("sql", Text(object.sql)),
      {
        ..schema_binding("rowid", Integer((rows.length() + 1).to_int64())),
        hidden: true,
      },
    ])
  }
  rows
}

///|
fn source_rows(
  store : Store,
  source : Source,
  params : Array[Value],
  ctes : Map[String, Relation],
  depth : Int32,
) -> Array[Environment] raise SqlError {
  guard depth <= 16 else { fail("SQL view/CTE recursion limit") }
  let name = source.name
  if ctes.get(identifier(name)) is Some(relation) {
    return source_column_rows(relation.rows)
  }
  if identifier(name) == "sqlite_schema" || identifier(name) == "sqlite_master" {
    return schema_rows(store)
  }
  for object in store.objects {
    if identifier(object.name) == identifier(name) && object.kind == "view" {
      guard object.selection is Some(selection) else {
        fail("view has no compiled query")
      }
      // A data statement's once frames are found per view reference.
      let views = store.triggers.frames.views
      let tracked = CAP_EXPRESSION_SUBQUERY &&
        !store.triggers.frames.onces.is_empty()
      if tracked {
        views.push(source)
      }
      defer (if tracked { ignore(views.pop()) })
      return source_column_rows(
        select_rows(store, selection, params, depth + 1),
      )
    }
  }
  let table = get_table(store, name)
  let rows = table.rows.copy()
  if table.without_rowid {
    let keys = primary_key(table)
    rows.sort_by((a, b) => {
      for i in keys {
        let c = compare_stored(
          store,
          a.values[i],
          b.values[i],
          table.columns[i].collation,
        )
        if c != 0 {
          return c
        }
      }
      0
    })
  } else {
    rows.sort_by((a, b) => a.id.compare(b.id))
  }
  let layout = row_environment(
    table,
    { id: 0L, values: Array::make(table.columns.length(), Null), },
    name,
  )
  rows.map(row => row_environment_from(layout, row))
}

///|
/// A compound's raw results preserve INTEGER cells, but reading a derived REAL
/// column applies SQLite's RealAffinity. FLEXNUM/NUMERIC columns keep the cells.
fn source_column_rows(rows : Array[Environment]) -> Array[Environment] {
  if rows.is_empty() || !rows[0].any(b => b.affinity == "real") {
    return rows
  }
  rows.map(row => {
    if row.any(b => b.affinity == "real" && b.value is Integer(_)) {
      row.map(b => {
        if b.affinity == "real" && b.value is Integer(n) {
          { ..b, value: Real(n.to_double()), }
        } else {
          b
        }
      })
    } else {
      row
    }
  })
}

///|
fn empty_source(
  store : Store,
  source : Source,
  ctes : Map[String, Relation],
  params : Array[Value],
  depth : Int32,
) -> Environment raise SqlError {
  if FEATURE_JSON_TABLE && json_table_source(source) {
    return json_table_template(source)
  }
  if ctes.get(identifier(source.name)) is Some(relation) {
    return relation.template.map(b => {
      ..b,
      value: Null,
      qualifier: source.qualifier,
    })
  }
  if identifier(source.name) == "sqlite_schema" ||
    identifier(source.name) == "sqlite_master" {
    return ["type", "name", "tbl_name", "rootpage", "sql", "rowid"].map(n => {
      ..schema_binding(n, Null),
      qualifier: source.qualifier,
      hidden: n == "rowid",
    })
  }
  for object in store.objects {
    if identifier(object.name) == identifier(source.name) &&
      object.kind == "view" {
      guard object.selection is Some(select) else {
        fail("view has no compiled query")
      }
      let template = selection_template(select, {
        ..evaluation(store, params, []),
        depth: depth + 1,
      })
      return template.map(b => {
        ..b,
        value: Null,
        qualifier: source.qualifier,
      })
    }
  }
  let table = get_table(store, source.name)
  row_environment(
    table,
    { id: 0L, values: Array::make(table.columns.length(), Null), },
    source.qualifier,
  )
}

///|
fn sort_query_rows(
  rows : Array[QueryRow],
  orders : Array[Ordering],
  collations : Array[String],
) -> Unit {
  rows.sort_by((a, b) => {
    for i, order in orders {
      let c = ordering_compare(
        a.context.store,
        order,
        a.keys[i],
        b.keys[i],
        collations[i],
      )
      if c != 0 {
        return c
      }
    }
    a.context.position.compare(b.context.position)
  })
}

///|
fn select_relation_in(
  select : Selection,
  context : Evaluation,
  existence : Bool,
  prepared~ : PreparedSelection? = None,
  source_only~ : Bool = false,
  each~ : SelectStream? = None,
) -> Relation raise SqlError {
  // A streamed INSERT SELECT takes each row as it is computed
  // (`stream_selection_rows`), so no plan may produce the rows at once.
  let streamed = CAP_STATEMENT_INSERT && each is Some(_)
  if CAP_QUERY_COMPOUND && select.compound is Some(_) {
    if CAP_STATEMENT_INSERT && each is Some(stream) {
      stream_compound_rows(select, context, stream)
      return { rows: [], template: [], }
    }
    return compound_relation(select, context, existence)
  }
  let store = context.store
  let params = context.params
  let depth = context.depth
  let mut metadata = prepared
  guard depth <= 16 else { fail("SQL query recursion limit") }
  let output_template = if FEATURE_UPDATE_FROM && source_only {
    []
  } else {
    match prepared {
      Some(plan) => plan.output
      None => selection_template(select, context)
    }
  }
  if prepared is None &&
    !existence &&
    (!FEATURE_UPDATE_FROM || !source_only) &&
    context.outer.is_empty() &&
    context.row.is_empty() &&
    context.ctes.is_empty() {
    let inferred = prepare_selection(
      store,
      select,
      params.length(),
      output=Some(output_template),
    )
    if CAP_QUERY_SOURCE &&
      !streamed &&
      inferred.point is Some(plan) &&
      execute_bound_point(plan, store, params) is Some(rows) {
      return { rows, template: output_template, }
    }
    metadata = Some(inferred)
  }
  let cache_budget = in_cache_budget()
  let execution = {
    ..context,
    row_metadata: if FEATURE_ROW_VALUES {
      metadata.map(m => m.row_metadata).unwrap_or([])
    } else {
      []
    },
    in_lists: if OPT_IN_LIST_LOOKUP {
      in_list_frames(
        metadata.map(m => m.in_lists).unwrap_or([]),
        budget=cache_budget,
      )
    } else {
      []
    },
    in_selects: if OPT_IN_SELECT_LOOKUP && CAP_QUERY_IN_SELECT {
      in_select_frames(
        metadata.map(m => m.in_selects).unwrap_or([]),
        budget=cache_budget,
      )
    } else {
      []
    },
  }
  if CAP_QUERY_SOURCE &&
    CAP_FUNCTION_AGGREGATES &&
    FEATURE_JSON_TABLE &&
    (!FEATURE_UPDATE_FROM || !source_only) &&
    !streamed &&
    !existence &&
    json_table_aggregate(select, execution, output_template) is Some(result) {
    return result
  }
  if CAP_QUERY_SOURCE &&
    CAP_FUNCTION_AGGREGATES &&
    (!FEATURE_UPDATE_FROM || !source_only) &&
    !streamed &&
    !existence &&
    simple_aggregate(
      select,
      execution,
      output_template,
      filter=if OPT_AGGREGATE_SCAN {
        if OPT_IN_LIST_LOOKUP && select.predicate is Call("in", _) {
          in_list_aggregate_filter(select, execution)
        } else if OPT_IN_SELECT_LOOKUP && CAP_QUERY_IN_SELECT {
          in_select_aggregate_filter(select, execution)
        } else {
          None
        }
      } else {
        None
      },
    )
    is Some(result) {
    return result
  }
  if CAP_QUERY_SOURCE &&
    !existence &&
    (!FEATURE_UPDATE_FROM || !source_only) &&
    !streamed &&
    simple_relation(
      select,
      execution,
      output_template,
      prepared=match metadata {
        Some(plan) => plan.simple
        None => None
      },
    )
    is Some(result) {
    return result
  }
  let ctes : Map[String, Relation] = if CAP_QUERY_CTE {
    Map(context.ctes.to_array())
  } else {
    context.ctes
  }
  if CAP_QUERY_CTE {
    for (name, selection) in select.ctes {
      ctes[identifier(name)] = statement_cte(select, name, selection, {
        ..context,
        ctes,
      })
    }
  }
  let json_budget : JsonTableBudget? = if FEATURE_JSON_TABLE &&
    select.sources.any(json_table_source) {
    json_table_joins(select.sources)
    Some({ bytes: 0, nodes: 0, paths: 0, })
  } else {
    None
  }
  let mut input : Array[Environment] = [[]]
  let mut template : Environment = []
  if CAP_QUERY_SOURCE {
    if !CAP_QUERY_JOIN {
      if select.sources.length() == 1 {
        let source = select.sources[0]
        if FEATURE_JSON_TABLE && json_table_source(source) {
          let joined = json_table_join(
            source,
            input,
            template,
            { ..context, ctes, },
            json_budget.unwrap(),
            select.predicate,
          )
          input = joined.rows
          template = joined.template
        } else {
          input = source_rows(store, source, params, ctes, depth).map(row => {
            row.map(b => { ..b, qualifier: source.qualifier, })
          })
          guard input.length() <= 100000 else {
            fail("SQL result resource limit")
          }
          template = empty_source(store, source, ctes, params, depth)
        }
      }
    } else {
      for source in select.sources {
        if FEATURE_JSON_TABLE && json_table_source(source) {
          let joined = json_table_join(
            source,
            input,
            template,
            { ..context, ctes, },
            json_budget.unwrap(),
            select.predicate,
          )
          input = joined.rows
          template = joined.template
          continue
        }
        if source.right == Some(true) && !FEATURE_OUTER_JOIN {
          fail("feature disabled: rightFullJoin")
        }
        let right = source_rows(store, source, params, ctes, depth).map(row => {
          row.map(b => { ..b, qualifier: source.qualifier, })
        })
        let empty = empty_source(store, source, ctes, params, depth)
        prepare_expression(
          source.on,
          { ..context, ctes, row: template + empty, forbid_json_inputs: true, },
          false,
          false,
        )
        let pairs = using_pairs(source, template, empty)
        let track_right = FEATURE_OUTER_JOIN && source.right == Some(true)
        let empty_left = if track_right {
          template.map(b => { ..b, value: Null, })
        } else {
          []
        }
        template = using_row(source, template, empty, pairs)
        let matched_right = if track_right {
          Array::make(right.length(), false)
        } else {
          []
        }
        let next : Array[Environment] = []
        for left in input {
          let mut matched = false
          for ri, row in right {
            let joined = left + row
            if truth(evaluate(source.on, { ..context, ctes, row: joined, })) ==
              1 &&
              using_matches(left, row, pairs, context) {
              next.push(using_row(source, left, row, pairs))
              matched = true
              if track_right {
                matched_right[ri] = true
              }
            }
            guard next.length() <= 100000 else {
              fail("SQL result resource limit")
            }
          }
          if source.left && !matched {
            next.push(using_row(source, left, empty, pairs))
          }
        }
        if FEATURE_OUTER_JOIN && source.right == Some(true) {
          for ri, row in right {
            if !matched_right[ri] {
              next.push(using_row(source, empty_left, row, pairs))
            }
            guard next.length() <= 100000 else {
              fail("SQL result resource limit")
            }
          }
        }
        input = next
      }
    }
  }
  let base : Evaluation = { ..execution, ctes, row: template, }
  if FEATURE_UPDATE_FROM && source_only {
    return { rows: input, template, }
  }
  if CAP_STATEMENT_INSERT && each is Some(stream) {
    stream_selection_rows(select, base, input, stream)
    return { rows: [], template: output_template, }
  }
  input = input.filter(row => {
    truth(evaluate(select.predicate, { ..base, row, })) == 1
  })
  let groups : Array[Array[Environment]] = []
  if CAP_QUERY_GROUP_BY && !select.groups.is_empty() {
    let collations = select.groups.map(e => expression_collation(e, base))
    // Groups keep first-appearance order. Keys compare like `compare_stored`:
    // integral REAL joins INTEGER, NOCASE / RTRIM fold text, NULLs are equal.
    let keys : Map[String, Int32] = Map([])
    for row in input {
      let values = select.groups.map(e => evaluate(e, { ..base, row, }))
      let key = Json::array(
        values.mapi((j, v) => {
          primary_part_key(v, "", collations[j]).unwrap_or(value_json(Null))
        }),
      ).stringify()
      match keys.get(key) {
        Some(found) => groups[found].push(row)
        None => {
          keys[key] = groups.length()
          groups.push([row])
        }
      }
    }
  } else if select.projections.any(p => aggregate(p.expression)) {
    groups.push(input)
  } else {
    for row in input {
      groups.push([row])
    }
  }
  let representative = if CAP_QUERY_AGGREGATE_REPRESENTATIVE {
    match metadata {
      Some(plan) => plan.representative
      None => aggregate_representative_plan(select)
    }
  } else {
    None
  }
  let contexts : Array[Evaluation] = []
  for group in groups {
    let ctx = {
      ..base,
      row: if CAP_QUERY_AGGREGATE_REPRESENTATIVE && representative is Some(plan) {
        aggregate_representative_row(plan, group, base, template)
      } else if group.is_empty() {
        template
      } else {
        group[0]
      },
      group: Some(group),
      position: contexts.length(),
      window_values: Map([]),
    }
    if truth(evaluate(select.having, ctx)) == 1 {
      contexts.push(ctx)
    }
  }
  if existence {
    let rows = if CAP_QUERY_LIMIT_OFFSET {
      let (count, start) = query_limit(select, base)
      contexts
      .mapi((i, _) => i)
      .filter(i => {
        i.to_int64() >= start.max(0L) &&
        (count < 0L || i.to_int64() - start.max(0L) < count)
      })
      .map(_ => ([] : Environment))
    } else {
      contexts.map(_ => [])
    }
    return { rows, template: output_template, }
  }
  // Legacy catalogs store a top-level row_number() as RowNumber; it is the
  // window row_number() OVER (ORDER BY …) in its place.
  let expressions = select.projections.map(p => {
    if FEATURE_WINDOWS && p.expression is RowNumber(orders) {
      Window("row_number", [], [], orders, default_window_frame())
    } else {
      p.expression
    }
  })
  let first_row = if contexts.is_empty() { base.row } else { contexts[0].row }
  let offsets = projection_offsets(select.projections, first_row)
  let references = order_references(
    select, expressions, offsets, first_row, base,
  )
  let slots = order_name_slots(select, offsets, base)
  // Each window with a subquery in its definition is a window of its own,
  // read only by the result column or ORDER BY term that holds it.
  let tagged = FEATURE_WINDOWS &&
    (
      expressions.any(e => has_subquery_window(e, base)) ||
      select.orders.any(o => has_subquery_window(o.expression, base))
    )
  let (expressions, orders) = if tagged {
    let next = Ref(0)
    (
      expressions.map(e => tag_subquery_windows(e, base, next)),
      select.orders.map(o => {
        ..o,
        expression: tag_subquery_windows(o.expression, base, next),
      }),
    )
  } else {
    (expressions, select.orders)
  }
  let evaluated = if !tagged {
    select
  } else {
    {
      ..select,
      projections: select.projections.mapi((i, p) => {
        if p.expression is RowNumber(_) {
          p
        } else {
          { ..p, expression: expressions[i], }
        }
      }),
      orders,
    }
  }
  // Result columns with windows whose copy an ORDER BY term uses.
  let copied : Array[Int32] = []
  let contexts = if FEATURE_WINDOWS {
    let instances : Array[(Expr, Bool)] = []
    fn add(e : Expr, linked : Bool) -> Int32 {
      let found : Array[Expr] = []
      collect_windows(e, found)
      for w in found {
        instances.push((w, linked))
      }
      found.length()
    }
    for e in expressions {
      ignore(add(e, true))
    }
    // SQLite resolves an ORDER BY term that names a result column into a copy
    // of that column whose windows it does not link, and an alias inside an
    // ORDER BY expression the same way when no column has the name.
    for k, o in orders {
      let (j, slot) = references[k]
      if j >= 0 {
        if add(expressions[j], false) > 0 && !copied.contains(j) {
          copied.push(j)
        }
      } else if slot < 0 {
        walk_windows(
          ordering_expression(o.expression),
          w => instances.push((w, true)),
          name => {
            if order_alias(select, name, base) is Some(j) &&
              add(expressions[j], false) > 0 &&
              !copied.contains(j) {
              copied.push(j)
            }
          },
        )
      }
    }
    compute_windows(instances, contexts, base)
  } else {
    contexts
  }
  let output : Array[QueryRow] = []
  for ctx in contexts {
    let projected = project(evaluated.projections, ctx)
    if FEATURE_WINDOWS {
      for pi, p in select.projections {
        if p.expression is RowNumber(_) {
          projected[offsets[pi]] = {
            ..projected[offsets[pi]],
            value: evaluate(expressions[pi], ctx),
          }
        }
      }
    }
    // The copies' values: their windows read the values computed for them.
    let copies = if copied.is_empty() {
      projected
    } else {
      let values = ctx.window_values.copy()
      for key, value in ctx.window_values {
        if key.has_prefix("$order:") {
          values[key.unsafe_substring(start=7, end=key.length())] = value
        }
      }
      let copy_ctx = { ..ctx, window_values: values, }
      let copies = projected.copy()
      for j in copied {
        copies[offsets[j]] = {
          ..copies[offsets[j]],
          value: evaluate(expressions[j], copy_ctx),
        }
      }
      copies
    }
    // Without DISTINCT, SQLite sorts by the copy and reads the column it
    // names back from the sort key; with DISTINCT both are the result column.
    if !select.distinct {
      for reference in references {
        if copied.contains(reference.0) {
          projected[reference.1] = copies[reference.1]
        }
      }
    }
    if CAP_QUERY_DISTINCT &&
      select.distinct &&
      output.any(previous => {
        previous.output.length() == projected.length() &&
        previous.output
        .mapi((i, b) => {
          compare_stored(store, b.value, projected[i].value, b.collation) == 0
        })
        .all(b => b)
      }) {
      continue
    }
    let keys = if CAP_QUERY_ORDER_BY {
      query_order_keys(
        evaluated,
        if select.distinct {
          projected
        } else {
          copies
        },
        copies,
        references,
        slots,
        ctx,
      )
    } else {
      []
    }
    output.push({ output: projected, context: ctx, keys, })
  }
  if CAP_QUERY_ORDER_BY {
    sort_query_rows(
      output,
      select.orders,
      query_order_collations(select, references, output_template, base),
    )
  }
  let rows = if CAP_QUERY_LIMIT_OFFSET {
    let (count, start) = query_limit(select, base)
    output
    .mapi((i, row) => (i, row))
    .filter(pair => {
      pair.0.to_int64() >= start.max(0L) &&
      (count < 0L || pair.0.to_int64() - start.max(0L) < count)
    })
    .map(pair => pair.1.output)
  } else {
    output.map(row => row.output)
  }
  { rows, template: output_template, }
}

///|
fn query_limit(
  select : Selection,
  base : Evaluation,
) -> (Int64, Int64) raise SqlError {
  if CAP_QUERY_LIMIT_OFFSET {
    let limit = apply_affinity(evaluate(select.limit, base), "integer")
    let offset = apply_affinity(evaluate(select.offset, base), "integer")
    guard limit is Integer(count) && offset is Integer(start) else {
      fail("datatype mismatch: LIMIT/OFFSET")
    }
    (count, start)
  } else {
    (-1L, 0L)
  }
}

///|
/// The ORDER BY keys of a row: a term that names a result column (see
/// `order_references`) takes it from `named`, and the other terms see the
/// result columns of `projected` at `slots` by name after the row's own.
fn query_order_keys(
  select : Selection,
  named : Environment,
  projected : Environment,
  references : Array[(Int32, Int32)],
  slots : Array[Int32],
  ctx : Evaluation,
) -> Array[Value] raise SqlError {
  let ordering_ctx = { ..ctx, row: ctx.row + slots.map(i => projected[i]), }
  select.orders.mapi((k, o) => {
    if references[k].1 >= 0 {
      named[references[k].1].value
    } else {
      evaluate(ordering_expression(o.expression), ordering_ctx)
    }
  })
}

///|
/// Whether `name` is a column of the row itself, without outer queries.
fn row_has_column(row : Environment, name : String) -> Bool {
  try (find_binding(row, "", name) is Some(_)) catch {
    _ => true
  }
}

///|
/// The projected columns an ORDER BY expression can name: SQLite reads a
/// column of the FROM clause first and an AS name only when no column has the
/// name (lookupName), the first of equal AS names.
fn order_name_slots(
  select : Selection,
  offsets : Array[Int32],
  base : Evaluation,
) -> Array[Int32] {
  let slots : Array[Int32] = []
  let taken : Array[String] = []
  for j, p in select.projections {
    let name = identifier(p.label)
    if !p.explicit_label ||
      taken.contains(name) ||
      row_has_column(base.row, name) {
      continue
    }
    taken.push(name)
    slots.push(offsets[j])
  }
  slots
}

///|
/// The bindings `project` expands `*` or `q.*` to.
fn star_columns(q : String, row : Environment) -> Array[Binding] {
  row.filter(b => {
    !b.hidden &&
    (q != "" || !(b.join_column is Some(SuppressedJoinColumn))) &&
    (q == "" || identifier(b.qualifier) == identifier(q))
  })
}

///|
/// Where each projection starts in the projected row, then the row's width.
fn projection_offsets(
  projections : Array[Projection],
  row : Environment,
) -> Array[Int32] {
  let offsets : Array[Int32] = []
  let mut at = 0
  for p in projections {
    offsets.push(at)
    at += if p.expression is Star(q) {
      star_columns(q, row).length()
    } else {
      1
    }
  }
  offsets.push(at)
  offsets
}

///|
/// The projection an ORDER BY alias inside an expression names: SQLite uses
/// an AS name there only when no column has the name (lookupName).
fn order_alias(select : Selection, name : String, base : Evaluation) -> Int32? {
  if row_has_column(base.row, name) {
    return None
  }
  for j, p in select.projections {
    if p.explicit_label && identifier(p.label) == identifier(name) {
      return Some(j)
    }
  }
  None
}

///|
/// An ORDER BY term SQLite reads as a column number: an integer that fits in
/// 32 bits under any unary signs (sqlite3ExprIsInteger).
fn order_integer(e : Expr) -> Int64? {
  match e {
    Literal(Integer(n)) =>
      if n >= -2147483648L && n <= 2147483647L {
        Some(n)
      } else {
        None
      }
    Unary("+", e) => order_integer(e)
    Unary("-", e) => order_integer(e).map(n => -n)
    _ => None
  }
}

///|
/// SQLite's `%r` ordinal: 1st, 2nd, 3rd, 4th, …, 11th, 12th, 13th, 21st.
fn sql_ordinal(n : Int32) -> String {
  let last = n % 10
  let suffix = if last >= 4 || last == 0 || n / 10 % 10 == 1 {
    "th"
  } else {
    ["", "st", "nd", "rd"][last]
  }
  n.to_string() + suffix
}

///|
/// The column the `k`th ORDER BY term names by number, if it is a number
/// (SQLite checks the number against the `width` result columns even when
/// no row comes).
fn order_position(
  k : Int32,
  order : Ordering,
  width : Int32,
) -> Int32? raise SqlError {
  let mut bare = ordering_expression(order.expression)
  while bare is Collate(inner, _) {
    bare = inner
  }
  guard order_integer(bare) is Some(n) else { return None }
  guard n >= 1L && n <= width.to_int64() else {
    fail(
      sql_ordinal(k + 1) +
      " ORDER BY term out of range - should be between 1 and " +
      width.to_string(),
    )
  }
  Some(n.to_int() - 1)
}

///|
/// What each ORDER BY term names: the projection, or -1, and its column in
/// the projected row, or -1. SQLite replaces a term that is an AS name, a
/// column number or an expression equal to a result column with a copy of
/// that column (resolveOrderGroupBy): the first AS name, else the number,
/// else the last equal column. A number names a column of `*` without a
/// projection to copy.
fn order_references(
  select : Selection,
  expressions : Array[Expr],
  offsets : Array[Int32],
  row : Environment,
  base : Evaluation,
) -> Array[(Int32, Int32)] raise SqlError {
  let width = offsets[select.projections.length()]
  // The names a term can match, in result order: AS names and, as in
  // SQLite, the column names `*` expands to.
  let names : Array[(String, Int32, Int32)] = []
  for j, p in select.projections {
    if p.expression is Star(q) {
      for i, b in star_columns(q, row) {
        names.push((identifier(b.name), -1, offsets[j] + i))
      }
    } else if p.explicit_label {
      names.push((identifier(p.label), j, offsets[j]))
    }
  }
  let keys : Array[Json?] = []
  let references : Array[(Int32, Int32)] = []
  for k, o in select.orders {
    let e = ordering_expression(o.expression)
    let mut bare = e
    while bare is Collate(inner, _) {
      bare = inner
    }
    if bare is Column("", name) &&
      names.iter().find_first(entry => entry.0 == identifier(name))
      is Some((_, j, slot)) {
      references.push((j, slot))
      continue
    }
    let mut found = -1
    if order_position(k, o, width) is Some(slot) {
      for j, p in select.projections {
        if !(p.expression is Star(_)) && offsets[j] == slot {
          found = j
        }
      }
      references.push((found, slot))
      continue
    }
    if keys.is_empty() {
      for x in expressions {
        keys.push(
          if x is Star(_) {
            None
          } else {
            Some(resolved_expression_json(@json.to_json(x), base))
          },
        )
      }
    }
    // sqlite3ExprCompare never equates two subqueries, so such a term keeps
    // its own per-row value.
    let key = resolved_expression_json(@json.to_json(e), base)
    if !json_has_subquery(key) {
      for j, x in keys {
        if x == Some(key) {
          found = j
        }
      }
    }
    references.push((found, if found >= 0 { offsets[found] } else { -1 }))
  }
  references
}

///|
/// A term that names a result column sorts by its collation unless the term
/// has its own COLLATE.
fn query_order_collations(
  select : Selection,
  references : Array[(Int32, Int32)],
  output_template : Environment,
  base : Evaluation,
) -> Array[String] raise SqlError {
  select.orders.mapi((k, o) => {
    let e = ordering_expression(o.expression)
    let slot = references[k].1
    if slot >= 0 && !(e is Collate(_, _)) && slot < output_template.length() {
      output_template[slot].collation
    } else {
      expression_collation(e, base)
    }
  })
}

///|
fn select_rows(
  store : Store,
  select : Selection,
  params : Array[Value],
  depth : Int32,
  prepared~ : PreparedSelection? = None,
) -> Array[Environment] raise SqlError {
  select_relation_in(
    select,
    { ..evaluation(store, params, []), depth, },
    false,
    prepared~,
  ).rows
}

///|
/// Validate source scopes without evaluating rows or retaining source data.
fn selection_source_context(
  select : Selection,
  context : Evaluation,
) -> Evaluation raise SqlError {
  guard context.depth <= 16 else { fail("SQL query recursion limit") }
  let ctes : Map[String, Relation] = if CAP_QUERY_CTE {
    Map(context.ctes.to_array())
  } else {
    context.ctes
  }
  if CAP_QUERY_CTE {
    for (name, selection) in select.ctes {
      ctes[identifier(name)] = prepare_cte(select, name, selection, {
        ..context,
        ctes,
      })
    }
  }
  if FEATURE_JSON_TABLE {
    json_table_joins(select.sources)
  }
  let mut row : Environment = []
  if CAP_QUERY_SOURCE {
    for source in select.sources {
      if source.right == Some(true) && !FEATURE_OUTER_JOIN {
        fail("feature disabled: rightFullJoin")
      }
      if FEATURE_JSON_TABLE && json_table_source(source) {
        prepare_json_table(source, { ..context, ctes, row, })
      }
      let right = empty_source(
        context.store,
        source,
        ctes,
        context.params,
        context.depth,
      )
      let condition = if FEATURE_JSON_TABLE && json_table_source(source) {
        let (_, _, _, condition) = json_table_parts(source)
        condition
      } else {
        source.on
      }
      prepare_expression(
        condition,
        { ..context, ctes, row: row + right, forbid_json_inputs: true, },
        false,
        false,
      )
      row = if CAP_QUERY_JOIN {
        using_row(source, row, right, using_pairs(source, row, right))
      } else {
        right
      }
    }
  }
  { ..context, ctes, row, }
}

///|
/// Resolve SELECT output and correlated scopes without evaluating any values.
fn selection_template(
  select : Selection,
  context : Evaluation,
  source_only~ : Bool = false,
) -> Environment raise SqlError {
  let base = selection_source_context(select, context)
  let ctes = base.ctes
  let row = base.row
  if FEATURE_UPDATE_FROM && source_only {
    return row
  }
  validate_aggregate_output(select, base)
  prepare_expression(
    select.predicate,
    { ..base, forbid_json_inputs: true, },
    false,
    false,
  )
  for e in select.groups {
    prepare_expression(e, base, false, false)
  }
  prepare_expression(
    select.having,
    { ..base, forbid_json_inputs: true, },
    true,
    false,
  )
  let mut output = project_template(select.projections, base)
  if CAP_QUERY_COMPOUND && select.compound is Some(arms) {
    let templates = [output]
    for (op, arm) in arms {
      let template = selection_template(arm, { ..context, ctes, })
      guard template.length() == output.length() else {
        fail(
          "SELECTs to the left and right of \{op.to_upper()} do not have the same number of result columns",
        )
      }
      templates.push(template)
    }
    output = compound_column_template(select, { ..context, ctes, }, templates)
  }
  if CAP_QUERY_ORDER_BY {
    let ordering = { ..base, row: output + row, }
    for k, order in select.orders {
      if CAP_QUERY_COMPOUND && select.compound is Some(_) {
        ignore(
          compound_order_index(
            select,
            ordering_expression(order.expression),
            output.length(),
          ),
        )
      } else if order_position(k, order, output.length()) is Some(_) {
        ()
      } else {
        prepare_expression(
          ordering_expression(order.expression),
          ordering,
          true,
          true,
        )
      }
    }
  }
  if CAP_QUERY_LIMIT_OFFSET {
    let scope = limit_scope(select, context, base)
    prepare_expression(select.limit, scope, false, false)
    prepare_expression(select.offset, scope, false, false)
  }
  output
}

///|
/// SQLite resolves LIMIT and OFFSET with no columns in scope, neither this
/// SELECT's nor an enclosing one's; their subqueries still see the CTEs. A
/// CTE is resolved where it is named, so the CTEs of this SELECT that the
/// subqueries reach are prepared again without the enclosing rows.
fn limit_scope(
  select : Selection,
  context : Evaluation,
  base : Evaluation,
) -> Evaluation raise SqlError {
  let scope = { ..base, row: [], outer: [], }
  guard CAP_QUERY_CTE &&
    !select.ctes.is_empty() &&
    (has_subquery(select.limit) || has_subquery(select.offset)) else {
    return scope
  }
  let wanted : Map[String, Bool] = Map([])
  expression_source_names(select.limit, wanted, shadow=true)
  expression_source_names(select.offset, wanted, shadow=true)
  let mut grown = true
  while grown {
    grown = false
    for c in select.ctes {
      let name = identifier(c.0)
      if wanted.contains(name) {
        let names : Map[String, Bool] = Map([])
        selection_source_names(c.1, names, shadow=true)
        for n, _ in names {
          if !wanted.contains(n) {
            wanted[n] = true
            grown = true
          }
        }
      }
    }
  }
  let ctes : Map[String, Relation] = Map(context.ctes.to_array())
  for c in select.ctes {
    let name = identifier(c.0)
    ctes[name] = if wanted.contains(name) {
      prepare_cte(select, c.0, c.1, { ..scope, ctes, })
    } else {
      base.ctes[name]
    }
  }
  { ..scope, ctes, }
}

///|
/// A compound SELECT returns the first arm's labels, but SQLite's scalar
/// expression metadata comes from the rightmost arm. Carry its WITH scope.
fn subquery_metadata_selection(select : Selection) -> Selection {
  if !CAP_QUERY_COMPOUND {
    return select
  }
  let mut current = select
  while current.compound is Some(arms) && !arms.is_empty() {
    let last = arms[arms.length() - 1].1
    let names = current.cte_names.unwrap_or([]) + last.cte_names.unwrap_or([])
    current = {
      ..last,
      ctes: current.ctes + last.ctes,
      recursive: if current.recursive == Some(true) ||
        last.recursive == Some(true) {
        Some(true)
      } else {
        None
      },
      cte_names: if names.is_empty() {
        None
      } else {
        Some(names)
      },
    }
  }
  current
}
