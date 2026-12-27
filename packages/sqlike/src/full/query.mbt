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
  judge~ : OrderJudge? = None,
) -> Array[Environment] raise SqlError {
  guard depth <= 16 else { fail("SQL view/CTE recursion limit") }
  let name = source.name
  if ctes.get(identifier(name)) is Some(relation) {
    let key = match judge {
      Some(judge) if judge_drops(judge) &&
        ctes.contains(unordered_cte_key(name)) => unordered_cte_key(name)
      Some(judge) if judge.noop &&
        flatten_allows(judge, source, true) &&
        ctes.contains(flattened_cte_key(name)) => flattened_cte_key(name)
      _ => identifier(name)
    }
    if ctes.get(failed_cte_key(key)) is Some(failure) {
      fail(failure.template[0].name)
    }
    return source_column_rows(ctes.get(key).unwrap_or(relation).rows)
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
      // A view reads as a FROM subquery of its body.
      let (evaluated, scope) = match judge {
        Some(judge) => derived_order(judge, selection, source)
        None => (selection, None)
      }
      return source_column_rows(
        select_rows(store, evaluated, params, depth + 1, scope~),
      )
    }
  }
  let table = get_table(store, name)
  let rows = scan_rows(store, table)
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
  group_order~ : Array[Bool]? = None,
  scope~ : OrderJudge? = None,
  noop~ : Bool = false,
  arm~ : Bool = false,
) -> Relation raise SqlError {
  // A streamed INSERT SELECT takes each row as it is computed
  // (`stream_selection_rows`), so no plan may produce the rows at once.
  let streamed = CAP_QUERY_INSERT_SELECT && each is Some(_)
  if CAP_QUERY_COMPOUND && select.compound is Some(_) {
    if CAP_QUERY_INSERT_SELECT && each is Some(stream) {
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
  let parts = Ref(None)
  let original = select
  let reused = prepared_resolution(prepared, select, context)
  let select = match reused {
    Some(resolution) => resolution.resolved
    None => resolve_result_names(select, context, keep=parts)
  }
  // An aggregate SQLite gives this SELECT from a subquery makes its rows wait
  // for the whole input.
  if CAP_QUERY_INSERT_SELECT &&
    CAP_EXPRESSION_SUBQUERY &&
    each is Some(stream) &&
    !selection_lifted_aggregates(select).is_empty() {
    let relation = select_relation_in(
      original,
      context,
      existence,
      prepared~,
      source_only~,
      group_order~,
      scope~,
      noop~,
      arm~,
    )
    for row in relation.rows {
      if !stream.offer(row) {
        break
      }
    }
    return { rows: [], template: relation.template, }
  }
  let output_template = if FEATURE_UPDATE_FROM && source_only {
    []
  } else {
    match prepared {
      Some(plan) => plan.output
      None =>
        selection_template(select, context, resolved=true, parts=parts.val)
    }
  }
  // SQLite computes LIMIT, and OFFSET unless LIMIT is 0, before it reads a
  // row (computeLimitRegisters). A LIMIT that holds a subquery waits for the
  // CTEs it may read.
  let mut limits = if (CAP_QUERY_LIMIT_OFFSET || CAP_EXPRESSION_SUBQUERY) &&
    !has_subquery(select.limit) &&
    !has_subquery(select.offset) {
    Some(query_limit(select, context))
  } else {
    None
  }
  // LIMIT 0 reads nothing but the CTEs SQLite computes as the SELECT starts.
  if limits is Some((0L, _)) &&
    (!CAP_QUERY_CTE || !select.ctes.any(c => early_cte(select, c.0))) {
    return { rows: [], template: output_template, }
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
      resolved=true,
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
  // The index SQLite scans the one table with, where its order shows: in the
  // rows, the ties an ORDER BY leaves and the groups (scan_plan.mbt). A
  // compound's arm, an EXISTS and a FROM subquery keep the rowid's order. A
  // catalog without an index but the rowid's needs none (`indexOrder`).
  let planned = if CAP_QUERY_INDEX_ORDER &&
    CAP_QUERY_SOURCE &&
    !existence &&
    !noop &&
    !arm &&
    group_order is None &&
    scope is None &&
    (!FEATURE_UPDATE_FROM || !source_only) {
    plan_select_scan(select, original, execution)
  } else {
    None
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
      planned~,
    )
    is Some(result) {
    return result
  }
  let ctes : Map[String, Relation] = if CAP_QUERY_CTE {
    Map(context.ctes.to_array())
  } else {
    context.ctes
  }
  // An EXISTS ignores its ORDER BY (IgnorableOrderby), as does an arm of
  // an EXISTS compound (`noop`).
  let judge = match (scope, reused) {
    (Some(judge), _) => judge
    (None, Some(resolution)) if !existence &&
      group_order is None &&
      !(FEATURE_UPDATE_FROM && source_only) &&
      !noop => resolution.judge
    (None, _) =>
      select_judge(
        select,
        !existence && (!select.orders.is_empty() || group_order is Some(_)),
        FEATURE_UPDATE_FROM && source_only,
        existence || noop,
      )
  }
  if CAP_QUERY_CTE {
    bind_select_ctes(select, ctes, context, judge)
  }
  if (CAP_QUERY_LIMIT_OFFSET || CAP_EXPRESSION_SUBQUERY) && limits is None {
    limits = Some(query_limit(select, { ..context, ctes, }))
  }
  if limits is Some((0L, _)) {
    return { rows: [], template: output_template, }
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
          let rows = match planned {
            Some(plan) => planned_source_rows(store, source, plan)
            None =>
              source_rows(store, source, params, ctes, depth, judge=Some(judge))
          }
          input = rows.map(row => {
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
        let right = match planned {
          Some(plan) => planned_source_rows(store, source, plan)
          None =>
            source_rows(store, source, params, ctes, depth, judge=Some(judge))
        }
        let right = right.map(row => {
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
        // SQLite folds no literal operand of an outer join's ON.
        let outer_on = source.left || track_right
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
            if where_holds(
                source.on,
                { ..context, ctes, row: joined, },
                literals=!outer_on,
              ) &&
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
  if CAP_QUERY_INSERT_SELECT && each is Some(stream) {
    stream_selection_rows(select, base, input, stream)
    return { rows: [], template: output_template, }
  }
  let select = if CAP_QUERY_GROUP_BY {
    having_to_where(select, base)
  } else {
    select
  }
  let scan = scanned_table(select, base)
  let filter = where_plan(select.predicate, base, scan, propagate=true)
  input = if !filter.constants_hold(base) {
    []
  } else if (CAP_QUERY_LIMIT_OFFSET || CAP_EXPRESSION_SUBQUERY) &&
    limits is Some((count, start)) &&
    (count >= 0L || start > 0L) &&
    (match planned {
      Some(plan) => plan_stops(select, plan)
      None => scan_stops(select, scan, store)
    })
    is Some(reverse) {
    // SQLite stops reading rows at the LIMIT and computes nothing of a row
    // the OFFSET skips; the rows left are output as they are.
    let kept = []
    let mut skipped = 0L
    for i in 0..<input.length() {
      if count >= 0L && kept.length().to_int64() >= count {
        break
      }
      let row = input[if reverse { input.length() - 1 - i } else { i }]
      if !filter.row_holds({ ..base, row, }) {
        continue
      }
      if skipped < start {
        skipped += 1L
        continue
      }
      kept.push(row)
    }
    limits = Some((-1L, 0L))
    kept
  } else {
    input.filter(row => filter.row_holds({ ..base, row, }))
  }
  // min() or max() read off an index in its order: the first row is the
  // value (the minMax optimization), whatever the rows after it hold, or the
  // first row of each IN value the index seeks.
  if planned is Some(plan) && plan.first_only && input.length() > 1 {
    input = plan_first_rows(plan, input, base)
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
  // SQLite reads the groups in key order off its sorter and can stop at the
  // LIMIT, but it may read them in an index's or a WITHOUT ROWID key's order
  // instead. An EXISTS drops ORDER BY and DISTINCT (IgnorableOrderby).
  let certain = (CAP_QUERY_LIMIT_OFFSET || CAP_EXPRESSION_SUBQUERY) &&
    scan is Some(table) &&
    !table.without_rowid &&
    !secondary_indexed(store, table)
  let exists_stops = existence &&
    certain &&
    group_stops({ ..select, orders: [], distinct: false, })
  let groups : Array[Array[Environment]] = []
  if CAP_QUERY_GROUP_BY && !select.groups.is_empty() {
    let collations = select.groups.map(e => expression_collation(e, base))
    // Keys compare like `compare_stored`: integral REAL joins INTEGER,
    // NOCASE / RTRIM fold text, NULLs are equal.
    let keys : Map[String, Int32] = Map([])
    let firsts : Array[Array[Value]] = []
    let found : Array[Array[Environment]] = []
    for row in input {
      let values = select.groups.map(e => evaluate(e, { ..base, row, }))
      let key = Json::array(
        values.mapi((j, v) => {
          primary_part_key(v, "", collations[j]).unwrap_or(value_json(Null))
        }),
      ).stringify()
      match keys.get(key) {
        Some(at) => found[at].push(row)
        None => {
          keys[key] = found.length()
          found.push([row])
          firsts.push(values)
        }
      }
    }
    // SQLite sorts the rows by the GROUP BY key, ascending in the key's
    // collation, and reads each group off the sorter; the rows of a group
    // keep their input order. An EXISTS sorts them only to stop at its LIMIT.
    let ordering = if found.length() < 2 || (existence && !exists_stops) {
      []
    } else if planned is Some(plan) && plan.grouped {
      // The index gives the groups in its order: SQLite does not sort them.
      []
    } else if existence {
      group_by_ordering({ ..select, orders: [], }, expressions, [], None, base)
    } else {
      group_by_ordering(select, expressions, orders, group_order, base)
    }
    let positions = found.mapi((i, _) => i)
    if !ordering.is_empty() {
      positions.sort_by((a, b) => {
        for j, o in ordering {
          let c = ordering_compare(
            store,
            o,
            firsts[a][j],
            firsts[b][j],
            collations[j],
          )
          if c != 0 {
            return c
          }
        }
        a - b
      })
    }
    for i in positions {
      groups.push(found[i])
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
  let grouped = (CAP_QUERY_GROUP_BY && !select.groups.is_empty()) ||
    select.projections.any(p => aggregate(p.expression))
  // It stops at the LIMIT when no other ORDER BY sorts the groups again.
  let stops = certain &&
    limits is Some((count, start)) &&
    grouped &&
    (count >= 0L || start > 0L) &&
    (if existence { exists_stops } else { group_stops(select) })
  // It accumulates every aggregate of a group, also of one that HAVING drops
  // or the OFFSET skips, and one that HAVING or a result column skips. An
  // EXISTS computes no result column, but its groups still compute theirs.
  // A build without aggregates has no aggregate call.
  let calls = if (
      CAP_FUNCTION_AGGREGATES ||
      CAP_FUNCTION_GROUP_CONCAT ||
      CAP_FUNCTION_JSON_AGGREGATE
    ) &&
    grouped &&
    (existence || stops || !(select.having is Literal(Integer(1L)))) {
    aggregate_calls(select, orders=!existence)
  } else {
    []
  }
  let skippable = if (
      CAP_FUNCTION_AGGREGATES ||
      CAP_FUNCTION_GROUP_CONCAT ||
      CAP_FUNCTION_JSON_AGGREGATE
    ) &&
    grouped {
    aggregate_calls(select, lazy=true, orders=!existence)
  } else {
    []
  }
  let calls = calls.filter(c => !skippable.any(x => physical_equal(x, c)))
  let (count, start) = limits.unwrap_or((-1L, 0L))
  let mut skipped = 0L
  for i in 0..<groups.length() {
    if stops && count >= 0L && contexts.length().to_int64() >= count {
      break
    }
    let group = groups[i]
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
    for call in skippable {
      ignore(evaluate(call, ctx))
    }
    let kept = holds(select.having, ctx)
    if kept && !(stops && skipped < start) {
      contexts.push(ctx)
      // The result columns compute the aggregates of the groups kept.
      if !existence {
        continue
      }
    } else if kept {
      skipped += 1L
    }
    for call in calls {
      ignore(evaluate(call, ctx))
    }
  }
  if stops {
    limits = Some((-1L, 0L))
  }
  if existence {
    let rows = if limits is Some((count, start)) {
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
  let first_row = if contexts.is_empty() { base.row } else { contexts[0].row }
  let offsets = projection_offsets(select.projections, first_row)
  // Without ORDER BY there is no term to resolve.
  let references = if CAP_QUERY_ORDER_BY {
    order_references(select, expressions, offsets, first_row, base)
  } else {
    []
  }
  let slots = order_name_slots(select, offsets, base)
  // Result columns with windows whose copy an ORDER BY term uses.
  let (instances, copied) = if FEATURE_WINDOWS {
    window_instances(select, expressions, orders, references, base)
  } else {
    ([], [])
  }
  let contexts = if FEATURE_WINDOWS {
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
  let rows = if limits is Some((count, start)) {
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
/// Whether SQLite outputs the rows of `select` over the table it scans in
/// the order it reads them, so that LIMIT stops the scan: no aggregate,
/// window, GROUP BY or DISTINCT, no index it could scan instead, and no ORDER
/// BY but the rowid's or a WITHOUT ROWID key prefix, which reverses the scan
/// when it runs the other way (the Some value). A SELECT without FROM has its
/// one row.
fn scan_stops(select : Selection, scan : Table?, store : Store) -> Bool? {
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
  guard windows.is_empty() else { return None }
  // Without FROM there is one row, whatever the ORDER BY.
  guard scan is Some(table) else {
    if select.sources.is_empty() {
      return Some(false)
    }
    return None
  }
  guard !secondary_indexed(store, table) else { return None }
  // An unqualified name reads a result column of that name first.
  let column = (e : Expr) => {
    match e {
      Column(q, name) if q != "" ||
        !select.projections.any(p => {
          p.explicit_label && identifier(p.label) == identifier(name)
        }) => Some(identifier(name))
      _ => None
    }
  }
  match select.orders {
    [] => Some(false)
    [{ expression, descending, }] if !table.without_rowid &&
      column(expression) is Some(name) &&
      rowid_name(table, name) => Some(descending)
    // A WITHOUT ROWID table is scanned in its key order, which ORDER BY a
    // prefix of the key in one direction (relative to the key's) reads.
    orders if table.without_rowid => {
      let key = primary_key(table)
      guard orders.length() <= key.length() else { return None }
      let directions = primary_directions(table)
      let mut reverse = None
      for i, o in orders {
        guard column(o.expression) is Some(name) &&
          identifier(table.columns[key[i]].name) == name else {
          return None
        }
        let r = o.descending != directions[i]
        guard reverse is None || reverse == Some(r) else { return None }
        reverse = Some(r)
      }
      reverse
    }
    _ => None
  }
}

///|
/// Whether SQLite outputs the groups of an aggregate `select` in the order it
/// reads them: no window or DISTINCT, and no ORDER BY but the GROUP BY terms,
/// all ASC. A DESC one can make SQLite sort the groups again.
fn group_stops(select : Selection) -> Bool {
  guard !select.distinct else { return false }
  let windows = []
  for
    e in select.projections.map(p => p.expression) +
    select.orders.map(o => o.expression) +
    [select.having] {
    if e is RowNumber(_) {
      return false
    }
    collect_windows(e, windows)
  }
  guard windows.is_empty() else { return false }
  select.orders.is_empty() ||
  (
    select.orders.length() == select.groups.length() &&
    select.orders
    .mapi((i, o) => {
      !o.descending &&
      @json.to_json(o.expression) == @json.to_json(select.groups[i])
    })
    .all(same => same)
  )
}

///|
/// The aggregate calls of `select`'s result columns, ORDER BY and HAVING that
/// can fail, with those lifted from their scalar and IN subqueries; SQLite
/// accumulates each of them for every group. With `lazy`, only those that an
/// AND/OR, CASE, coalesce, ifnull, iif, IN list, BETWEEN bound or a subquery
/// may leave uncomputed.
/// Without `orders`, not those of the ORDER BY, which SQLite drops in an
/// EXISTS (IgnorableOrderby).
fn aggregate_calls(
  select : Selection,
  lazy~ : Bool = false,
  orders~ : Bool = true,
) -> Array[Expr] {
  let calls = []
  fn visit(e : Expr, skippable : Bool) -> Unit {
    match e {
      Call(name, args) =>
        if aggregate_name(name, args.length()) {
          // Those of columns and literals that cannot fail are left out.
          if (!lazy || skippable) &&
            (
              !["count", "min", "max", "avg", "total"].contains(name) ||
              !args.all(a => a is (Column(_, _) | Literal(_)))
            ) {
            calls.push(e)
          }
        } else if !name.has_prefix("$") {
          let skippable = skippable ||
            ["coalesce", "ifnull", "iif", "if", "in"].contains(name)
          for x in args {
            visit(x, skippable)
          }
        }
      Unary(_, x) | Cast(x, _) | Collate(x, _) => visit(x, skippable)
      Binary(op, a, b) => {
        let skippable = skippable || op == "and" || op == "or"
        visit(a, skippable)
        visit(b, skippable)
      }
      Between(x, a, b) => {
        visit(x, skippable)
        visit(a, true)
        visit(b, true)
      }
      Case(base, arms, otherwise) => {
        if base is Some(x) {
          visit(x, skippable)
        }
        for arm in arms {
          visit(arm.0, true)
          visit(arm.1, true)
        }
        visit(otherwise, true)
      }
      // The result columns of a scalar or IN subquery compute the aggregates
      // lifted into them. An EXISTS reads none, and SQLite drops the one that
      // `0 AND` folds away or that a constant HAVING term moved to WHERE
      // stops, so those are left to the subquery.
      ScalarSelect(_) | InSelect(_, _) if CAP_EXPRESSION_SUBQUERY => {
        if e is InSelect(x, _) {
          visit(x, skippable)
        }
        for x in subquery_lifted_aggregates(e) {
          visit(x, true)
        }
      }
      _ => ()
    }
  }

  for p in select.projections {
    visit(p.expression, false)
  }
  if orders {
    for o in select.orders {
      visit(o.expression, false)
    }
  }
  visit(select.having, false)
  calls
}

///|
/// Whether `name` reads the rowid of `table`: its INTEGER PRIMARY KEY, or
/// rowid/oid/_rowid_ that no column takes.
fn rowid_name(table : Table, name : String) -> Bool {
  let ipk = integer_primary(table)
  if ipk >= 0 && identifier(table.columns[ipk].name) == name {
    return true
  }
  ["rowid", "oid", "_rowid_"].contains(name) &&
  !table.columns.any(c => identifier(c.name) == name)
}

///|
/// Whether SQLite computes the CTE `name` as the SELECT starts, before its
/// LIMIT stops it: a named CTE read other than once in this FROM. Counting a
/// flattened one that SQLite computes later reads more, never less.
fn early_cte(select : Selection, name : String) -> Bool {
  guard !name.has_prefix("\u{0}derived:") else { return false }
  let key = identifier(name)
  select.sources.filter(s => identifier(s.name) == key).length() != 1 ||
  cte_read_beyond_from(select, key)
}

///|
fn query_limit(
  select : Selection,
  base : Evaluation,
) -> (Int64, Int64) raise SqlError {
  // A scalar subquery and EXISTS have a LIMIT without the limitOffset part.
  if CAP_QUERY_LIMIT_OFFSET || CAP_EXPRESSION_SUBQUERY {
    let limit = if CAP_EXPRESSION_SUBQUERY &&
      select.limit is Call("$nonzero", [limit]) {
      limit_nonzero(evaluate(limit, base))
    } else {
      evaluate(select.limit, base)
    }
    guard apply_affinity(limit, "integer") is Integer(count) else {
      fail("datatype mismatch")
    }
    if count == 0L {
      return (0L, 0L)
    }
    guard apply_affinity(evaluate(select.offset, base), "integer")
      is Integer(start) else {
      fail("datatype mismatch")
    }
    (count, start)
  } else {
    (-1L, 0L)
  }
}

///|
/// `X <> 0` for a subquery's LIMIT X, where SQLite gives the 0 NUMERIC
/// affinity (sqlite3CodeSubselect): text that looks like a number is compared
/// as one, other text and a BLOB are never equal to 0, and NULL stays NULL.
fn limit_nonzero(value : Value) -> Value {
  let value = if value is Text(_) {
    apply_affinity(value, "numeric")
  } else {
    value
  }
  match value {
    Null => Null
    Integer(0L) => Integer(0L)
    Real(r) if r == 0.0 => Integer(0L)
    _ => Integer(1L)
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
/// The order SQLite's GROUP BY sorter gives a select's groups: each key
/// ascending, unless the ORDER BY the sorter matches has as many terms as
/// GROUP BY, when each key takes the DESC of its term at the same place,
/// whatever the term is (sqlite3Select). A select with windows matches the
/// sort of its deepest window level, an empty one ascending; a compound arm
/// matches the ORDER BY copy SQLite gives it (`group_order`).
fn group_by_ordering(
  select : Selection,
  expressions : Array[Expr],
  orders : Array[Ordering],
  group_order : Array[Bool]?,
  base : Evaluation,
) -> Array[Ordering] raise SqlError {
  let instances = if FEATURE_WINDOWS {
    let offsets = projection_offsets(select.projections, base.row)
    let references = order_references(
      select,
      expressions,
      offsets,
      base.row,
      base,
    )
    window_instances(select, expressions, orders, references, base).0
  } else {
    []
  }
  let descending : Array[Bool] = if !instances.is_empty() {
    match innermost_window_sort(instances, base) {
      Some(sort) => sort.map(o => o.descending)
      None => []
    }
  } else {
    match group_order {
      Some(flags) => flags
      None => select.orders.map(o => o.descending)
    }
  }
  let copy = descending.length() == select.groups.length()
  select.groups.mapi((j, e) => {
    expression: e,
    descending: copy && descending[j],
  })
}

///|
/// The windows a select computes: each window of its result columns, linked
/// to its column, and the unlinked copies its ORDER BY terms read. Also the
/// result columns whose copy an ORDER BY term uses.
fn window_instances(
  select : Selection,
  expressions : Array[Expr],
  orders : Array[Ordering],
  references : Array[(Int32, Int32)],
  base : Evaluation,
) -> (Array[(Expr, Bool)], Array[Int32]) {
  let instances : Array[(Expr, Bool)] = []
  let copied : Array[Int32] = []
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
  (instances, copied)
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
/// The AS names of a SELECT's result columns, lowercased, each with the
/// result column it names: the first column of equal names (lookupName).
fn result_aliases(select : Selection) -> Array[(String, Projection)] {
  let aliases : Array[(String, Projection)] = []
  for p in select.projections {
    if p.explicit_label && !(p.expression is Star(_)) {
      let key = identifier(p.label)
      if !aliases.iter().any(a => a.0 == key) {
        aliases.push((key, p))
      }
    }
  }
  aliases
}

///|
/// The AS names a SELECT shows its WHERE, ON, GROUP BY and HAVING
/// subqueries, keyed by the SELECT's nesting level (`Evaluation::nested`).
fn result_name_scope(select : Selection, context : Evaluation) -> Evaluation {
  if !select.projections.iter().any(p => p.explicit_label) {
    return context
  }
  let names = result_aliases(select).map(a => a.0)
  if names.is_empty() {
    context
  } else {
    {
      ..context,
      result_names: [(context.outer.length(), names)] + context.result_names,
    }
  }
}

///|
/// SQLite resolves a name in a subquery of WHERE, ON, GROUP BY or HAVING to
/// the AS name of an enclosing SELECT when no FROM clause between has the
/// name (lookupName). Such a name is rejected rather than read from a FROM
/// clause further out.
fn check_result_name_scope(
  ctx : Evaluation,
  name : String,
) -> Unit raise SqlError {
  if row_has_column(ctx.row, name) {
    return
  }
  let depth = ctx.outer.length()
  let mut found = depth
  for i, row in ctx.outer {
    if row_has_column(row, name) {
      found = i
      break
    }
  }
  let key = identifier(name)
  for entry in ctx.result_names {
    let index = depth - 1 - entry.0
    if index >= 0 && index < found && entry.1.contains(key) {
      fail("unsupported SQL: result alias in subquery: " + name)
    }
  }
}

///|
/// Whether `e`, outside its subqueries, names one of `aliases` unqualified.
fn names_alias(e : Expr, aliases : Array[(String, Projection)]) -> Bool {
  fn go(x : Expr) -> Bool {
    names_alias(x, aliases)
  }

  match e {
    Column("", name) => {
      let key = identifier(name)
      aliases.iter().any(a => a.0 == key)
    }
    TruthLiteral(v) => {
      let key = if v { "true" } else { "false" }
      aliases.iter().any(a => a.0 == key)
    }
    Unary(_, x) | Cast(x, _) | Collate(x, _) | InSelect(x, _) => go(x)
    Binary(_, a, b) => go(a) || go(b)
    Between(a, b, c) => go(a) || go(b) || go(c)
    // Resolved already, in the scope it is evaluated in.
    Call("$outer", _) => false
    Call(_, args) => args.iter().any(go)
    Case(base, arms, other) =>
      base.map(go).unwrap_or(false) ||
      arms.iter().any(arm => go(arm.0) || go(arm.1)) ||
      go(other)
    _ => false
  }
}

///|
/// The name of the first window function of `e` outside its subqueries.
fn first_window_name(e : Expr) -> String? {
  let name : Ref[String?] = { val: None, }
  walk_windows(
    e,
    w => {
      if name.val is None && w is Window(n, _, _, _, _) {
        name.val = Some(n)
      }
    },
    _ => (),
  )
  name.val
}

///|
/// `e` with each unqualified name that no column of `row` has and an AS name
/// has replaced by that result column, outside subqueries (lookupName). An
/// expression without such a name is returned as it is, so that plans keyed
/// by expression identity still find it. None of these clauses may read a
/// window function through its AS name.
fn substitute_aliases(
  e : Expr,
  aliases : Array[(String, Projection)],
  row : Environment,
) -> Expr raise SqlError {
  fn go(x : Expr) -> Expr raise SqlError {
    substitute_aliases(x, aliases, row)
  }

  fn aliased(name : String) -> Expr raise SqlError {
    let key = identifier(name)
    if row_has_column(row, name) {
      return e
    }
    match aliases.iter().find_first(a => a.0 == key) {
      Some((_, target)) => {
        if FEATURE_WINDOWS && first_window_name(target.expression) is Some(_) {
          fail("misuse of aliased window function " + target.label)
        }
        // A subquery of the copy resolves where the result column stands,
        // where this SELECT's AS names are not visible.
        if CAP_EXPRESSION_SUBQUERY &&
          has_subquery(target.expression) &&
          !(FEATURE_ROW_VALUES && row_value_expression(target.expression)) {
          outer_call(0, -1, target.expression)
        } else {
          target.expression
        }
      }
      None => e
    }
  }

  if !names_alias(e, aliases) {
    return e
  }
  match e {
    Column("", name) => aliased(name)
    // TRUE and FALSE are names first (sqlite3ExprIdToTrueFalse).
    TruthLiteral(v) => aliased(if v { "true" } else { "false" })
    Unary(op, x) => Unary(op, go(x))
    Cast(x, t) => Cast(go(x), t)
    Collate(x, c) => Collate(go(x), c)
    InSelect(x, s) => InSelect(go(x), s)
    Binary(op, a, b) => Binary(op, go(a), go(b))
    Between(a, b, c) => Between(go(a), go(b), go(c))
    Call(name, args) => {
      let copied : Array[Expr] = []
      for x in args {
        copied.push(go(x))
      }
      Call(name, copied)
    }
    Case(base, arms, other) => {
      let base = match base {
        Some(x) => Some(go(x))
        None => None
      }
      let copied : Array[(Expr, Expr)] = []
      for arm in arms {
        copied.push((go(arm.0), go(arm.1)))
      }
      Case(base, copied, go(other))
    }
    _ => e
  }
}

///|
/// `e` without the COLLATE clauses around it.
fn skip_collations(e : Expr) -> Expr {
  let mut bare = e
  while bare is Collate(inner, _) {
    bare = inner
  }
  bare
}

///|
/// The expression the `slot`th result column of a SELECT computes, a column
/// of `*` included.
fn result_column_expression(
  select : Selection,
  offsets : Array[Int32],
  row : Environment,
  slot : Int32,
) -> Expr {
  let mut j = select.projections.length() - 1
  while j > 0 && offsets[j] > slot {
    j -= 1
  }
  match select.projections[j].expression {
    Star(q) => {
      let b = star_columns(q, row)[slot - offsets[j]]
      if b.qualifier == "" || b.join_column is Some(MergedJoinColumn(_, _, _)) {
        Column("", b.name)
      } else {
        Column(b.qualifier, b.name)
      }
    }
    e => e
  }
}

///|
/// A SELECT with its result names resolved as SQLite resolves them before
/// running it (resolveSelectStep): a GROUP BY term that is a column number
/// (sqlite3ExprIsInteger, under COLLATE) becomes a copy of the result column
/// it numbers with the term's outermost COLLATE (resolveOrderGroupBy), and an
/// unqualified name in WHERE, ON, GROUP BY or HAVING that no FROM column of
/// the SELECT has becomes a copy of the result column with that AS name
/// (lookupName). Names in subqueries keep their spelling; one that would
/// reach an AS name is rejected (`check_result_name_scope`).
///
/// A resolved SELECT must not be resolved again: a copied integer would read
/// as a column number.
fn resolve_result_names(
  select : Selection,
  context : Evaluation,
  keep~ : Ref[SourceParts?] = Ref(None),
) -> Selection raise SqlError {
  let select = if CAP_EXPRESSION_SUBQUERY && may_lift_outer_names(select) {
    lift_outer_names(
      select,
      selection_source_context(select, context, conditions=false, keep~),
    )
  } else {
    select
  }
  let numbered = select.groups
    .iter()
    .any(g => order_integer(skip_collations(g)) is Some(_))
  // Catalogs whose SELECTs `runtime_selection_result_names` passes over have
  // no `resultNames`; the runtimes for them leave the rest out.
  guard CAP_QUERY_RESULT_NAMES &&
    (numbered || select.projections.iter().any(p => p.explicit_label)) else {
    return select
  }
  let aliases = result_aliases(select)
  let joined = !aliases.is_empty() &&
    select.sources
    .iter()
    .any(s => {
      !(FEATURE_JSON_TABLE && json_table_source(s)) &&
      names_alias(s.on, aliases)
    })
  let named = !aliases.is_empty() &&
    (
      joined ||
      names_alias(select.predicate, aliases) ||
      names_alias(select.having, aliases) ||
      select.groups.iter().any(g => names_alias(g, aliases))
    )
  guard numbered || named else { return select }
  let row = selection_source_context(
      select,
      context,
      conditions=false,
      parts=keep.val,
      keep~,
    ).row
  fn copy(e : Expr) -> Expr raise SqlError {
    substitute_aliases(e, aliases, row)
  }

  // An AS name of a window fails where resolveSelectStep meets it: after the
  // result columns and the clauses it resolves first.
  fn deferred(e : Expr, error : Ref[SqlError?]) -> Expr {
    copy(e) catch {
      failure => {
        error.val = Some(failure)
        e
      }
    }
  }

  // resolveSelectStep resolves HAVING, then WHERE, which holds ON after its
  // own terms.
  let having_error : Ref[SqlError?] = Ref(None)
  let predicate_error : Ref[SqlError?] = Ref(None)
  let on_errors : Array[Ref[SqlError?]] = []
  let having = deferred(select.having, having_error)
  let predicate = deferred(select.predicate, predicate_error)
  let sources = if joined {
    let sources : Array[Source] = []
    for s in select.sources {
      let error = Ref(None)
      on_errors.push(error)
      sources.push(
        if FEATURE_JSON_TABLE && json_table_source(s) {
          s
        } else {
          { ..s, on: deferred(s.on, error), }
        },
      )
    }
    sources
  } else {
    select.sources
  }
  let offsets = projection_offsets(select.projections, row)
  let width = offsets[select.projections.length()]
  // SQLite rejects a number outside 1..65535 as it meets the term, and one
  // past the result columns once every term is resolved.
  let mut early : String? = None
  let mut late : String? = None
  let mut before = select.groups.length()
  let groups : Array[Expr] = []
  let group_errors : Array[Ref[SqlError?]] = []
  for i, g in select.groups {
    group_errors.push(Ref(None))
    // The terms after one out of 1..65535 are never resolved.
    if early is Some(_) {
      groups.push(g)
      continue
    }
    guard order_integer(skip_collations(g)) is Some(n) else {
      groups.push(deferred(g, group_errors[i]))
      continue
    }
    let message = sql_ordinal(i + 1) +
      " GROUP BY term out of range - should be between 1 and " +
      width.to_string()
    if n < 1L || n > 65535L {
      if early is None {
        early = Some(message)
        before = i
      }
      groups.push(g)
    } else if n > width.to_int64() {
      if late is None {
        late = Some(message)
      }
      groups.push(g)
    } else {
      let column = result_column_expression(
        select,
        offsets,
        row,
        n.to_int() - 1,
      )
      groups.push(
        match g {
          Collate(_, c) => Collate(column, c)
          _ => column
        },
      )
    }
  }
  let resolved = { ..select, sources, predicate, groups, having, }
  let failure = match early {
    Some(_) => early
    None => late
  }
  let failed_on = on_errors.search_by(e => e.val is Some(_))
  let copy_failed = having_error.val is Some(_) ||
    predicate_error.val is Some(_) ||
    failed_on is Some(_) ||
    group_errors.iter().any(e => e.val is Some(_))
  guard failure is Some(_) || copy_failed else { return resolved }
  // The result columns, HAVING, WHERE, ON, ORDER BY and the GROUP BY terms
  // SQLite resolves before a failing term or number fail first.
  let base = selection_source_context(
    resolved,
    context,
    conditions=false,
    parts=keep.val,
  )
  let output = project_template(resolved.projections, base)
  let scope = { ..result_name_scope(resolved, base), forbid_json_inputs: true, }
  if having_error.val is Some(error) {
    raise error
  }
  prepare_expression(resolved.having, scope, true, false)
  if predicate_error.val is Some(error) {
    raise error
  }
  prepare_expression(resolved.predicate, scope, false, false)
  ignore(
    selection_source_context(
      resolved,
      context,
      conditions_before=failed_on,
      parts=keep.val,
    ),
  )
  if failed_on is Some(i) && on_errors[i].val is Some(error) {
    raise error
  }
  if select.compound is None {
    for k, o in select.orders {
      if order_position(k, o, width) is None {
        prepare_expression(
          ordering_expression(o.expression),
          { ..base, row: output + base.row, },
          true,
          true,
        )
      }
    }
  }
  for i, g in groups {
    if group_errors[i].val is Some(error) {
      raise error
    }
    if i < before && order_integer(skip_collations(g)) is None {
      prepare_group_term(g, result_name_scope(resolved, base))
    }
  }
  match failure {
    Some(message) => fail(message)
    None => resolved
  }
}

///|
/// Resolve a GROUP BY term as resolveOrderGroupBy does: a window function is
/// misused, an aggregate is allowed until every term is resolved.
fn prepare_group_term(e : Expr, scope : Evaluation) -> Unit raise SqlError {
  if FEATURE_WINDOWS && first_window_name(e) is Some(name) {
    fail("misuse of window function " + name + "()")
  }
  prepare_expression(e, scope, true, false)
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
    // TRUE and FALSE are names here too (sqlite3ExprIdToTrueFalse).
    let name = match bare {
      Column("", name) => Some(name)
      TruthLiteral(v) => Some(if v { "true" } else { "false" })
      _ => None
    }
    if name is Some(name) &&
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
  scope~ : OrderJudge? = None,
) -> Array[Environment] raise SqlError {
  // The constant comes first, so that Wasm builds drop the check without it.
  if CAP_FUNCTION_RANDOM &&
    depth == 0 &&
    (match prepared {
      Some({ resolution: Some(r), .. }) if physical_equal(r.source, select) =>
        r.random
      _ => selection_random(store, select, 0)
    }) {
    return random_select_rows(store, select, params, prepared, scope)
  }
  select_relation_in(
    select,
    { ..evaluation(store, params, []), depth, },
    false,
    prepared~,
    scope~,
  ).rows
}

///|
/// What `selection_source_context` builds from a SELECT's CTEs and FROM
/// sources: the CTE templates and each source's empty row. Resolving the
/// result names does not change them, so the scope of the resolved SELECT
/// reuses them rather than prepare every view and CTE again.
priv struct SourceParts {
  ctes : Map[String, Relation]
  rights : Array[Environment]
}

///|
/// Validate source scopes without evaluating rows or retaining source data.
/// `parts`, kept (`keep`) from the same SELECT and context, replaces the CTE
/// and source templates; the ON conditions are still checked.
fn selection_source_context(
  select : Selection,
  context : Evaluation,
  conditions~ : Bool = true,
  conditions_before~ : Int32? = None,
  parts~ : SourceParts? = None,
  keep~ : Ref[SourceParts?] = Ref(None),
) -> Evaluation raise SqlError {
  let outer = prepare_isolate()
  defer prepare_restore(outer)
  guard context.depth <= 16 else { fail("SQL query recursion limit") }
  let ctes : Map[String, Relation] = match parts {
    Some(parts) => parts.ctes
    None if CAP_QUERY_CTE => {
      let ctes = Map(context.ctes.to_array())
      for (name, selection) in select.ctes {
        set_cte(
          ctes,
          name,
          prepare_cte(select, name, selection, { ..context, ctes, }),
        )
      }
      ctes
    }
    None => context.ctes
  }
  if FEATURE_JSON_TABLE && parts is None {
    json_table_joins(select.sources)
  }
  let rights : Array[Environment] = []
  let mut row : Environment = []
  if CAP_QUERY_SOURCE {
    for i, source in select.sources {
      if source.right == Some(true) && !FEATURE_OUTER_JOIN {
        fail("feature disabled: rightFullJoin")
      }
      if FEATURE_JSON_TABLE && json_table_source(source) && parts is None {
        prepare_json_table(source, { ..context, ctes, row, })
      }
      let right = match parts {
        Some(parts) => parts.rights[i]
        None =>
          empty_source(
            context.store,
            source,
            ctes,
            context.params,
            context.depth,
          )
      }
      rights.push(right)
      let condition = if FEATURE_JSON_TABLE && json_table_source(source) {
        let (_, _, _, condition) = json_table_parts(source)
        condition
      } else {
        source.on
      }
      let checked = match conditions_before {
        Some(n) => i < n
        None => true
      }
      if conditions && checked {
        prepare_expression(
          condition,
          {
            ..result_name_scope(select, context),
            ctes,
            row: row + right,
            forbid_json_inputs: true,
          },
          false,
          false,
        )
      }
      row = if CAP_QUERY_JOIN {
        using_row(source, row, right, using_pairs(source, row, right))
      } else {
        right
      }
    }
  }
  keep.val = Some({ ctes, rights, })
  { ..context, ctes, row, }
}

///|
/// Resolve SELECT output and correlated scopes without evaluating any values.
fn selection_template(
  select : Selection,
  context : Evaluation,
  source_only~ : Bool = false,
  resolved~ : Bool = false,
  parts~ : SourceParts? = None,
) -> Environment raise SqlError {
  // A subquery's expressions resolve apart from the expression holding it.
  let outer = prepare_isolate()
  defer prepare_restore(outer)
  let keep = Ref(parts)
  let select = if resolved {
    select
  } else {
    resolve_result_names(select, context, keep~)
  }
  let only_sources = FEATURE_UPDATE_FROM && source_only
  let base = selection_source_context(
    select,
    context,
    conditions=only_sources,
    parts=keep.val,
    keep~,
  )
  let ctes = base.ctes
  let row = base.row
  if only_sources {
    return row
  }
  // resolveSelectStep resolves the result columns, HAVING, WHERE, ORDER BY
  // and GROUP BY in turn; the aggregate output is checked once every name is.
  let named = result_name_scope(select, base)
  let mut output = project_template(select.projections, base)
  let projected = output
  prepare_expression(
    select.having,
    { ..named, forbid_json_inputs: true, },
    true,
    false,
  )
  prepare_expression(
    select.predicate,
    { ..named, forbid_json_inputs: true, },
    false,
    false,
  )
  // SQLite resolves ON as terms of WHERE, after its own.
  ignore(selection_source_context(select, context, parts=keep.val))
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
  // resolveOrderGroupBy resolves every term, aggregates allowed, before
  // rejecting one with an aggregate.
  for e in select.groups {
    prepare_group_term(e, named)
  }
  for e in select.groups {
    if aggregate(e) {
      fail("aggregate functions are not allowed in the GROUP BY clause")
    }
  }
  validate_aggregate_output(select, base, projected)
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
  // LIMIT and OFFSET see no enclosing query, nor its AS names.
  let scope = {
    ..base,
    row: [],
    outer: [],
    outer_scopes: [],
    result_names: [],
  }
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
    if wanted.contains(name) {
      set_cte(ctes, name, prepare_cte(select, c.0, c.1, { ..scope, ctes, }))
    } else {
      clear_cte_forms(ctes, name)
      for key in [name, ..cte_form_keys(name)] {
        if base.ctes.get(key) is Some(relation) {
          ctes[key] = relation
        }
      }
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

///|
/// What sqlite3Select knows of a select when it decides whether the ORDER BY
/// of a FROM subquery, view or CTE it scans does anything. A FROM subquery or
/// view that SQLite flattens into the select runs its own FROM items under
/// what the select knows (`flatten_judge`).
priv struct OrderJudge {
  // The select has ORDER BY, or a compound arm the copy of one.
  ordered : Bool
  // FROM items.
  sources : Int32
  // SF_OrderByReqd: a window, an aggregate other than count(), min() and
  // max(), or UPDATE FROM's FROM keeps the ORDER BY below.
  keep : Bool
  aggregate : Bool
  windows : Bool
  distinct : Bool
  // A RIGHT or FULL JOIN in the select.
  right_join : Bool
  // The flattened item stands to the right of a LEFT JOIN.
  left : Bool
  // SF_NoopOrderBy: the select's order does not matter, as in an EXISTS.
  // SQLite discards the ORDER BY of a FROM item it flattens into it.
  noop : Bool
}

///|
fn select_judge(
  select : Selection,
  ordered : Bool,
  source_only : Bool,
  noop : Bool,
) -> OrderJudge {
  let windows = selection_windows(select)
  let terms = select.projections.map(p => p.expression) +
    [select.having] +
    select.orders.map(o => o.expression)
  {
    ordered,
    sources: select.sources.length(),
    keep: windows ||
    (
      (
        CAP_FUNCTION_AGGREGATES ||
        CAP_FUNCTION_GROUP_CONCAT ||
        CAP_FUNCTION_JSON_AGGREGATE
      ) &&
      terms.any(order_aggregate)
    ) ||
    source_only,
    aggregate: selection_aggregate(select),
    windows,
    distinct: select.distinct,
    right_join: select.sources.any(s => s.right == Some(true)),
    left: false,
    noop,
  }
}

///|
/// Whether SQLite drops the ORDER BY of a FROM item of the select `judge`
/// describes: the select has ORDER BY or more than one FROM item, and
/// nothing keeps the ORDER BY.
fn judge_drops(judge : OrderJudge) -> Bool {
  !judge.keep && (judge.ordered || judge.sources > 1)
}

///|
/// Whether a FROM subquery, view or CTE body has an ORDER BY SQLite may drop:
/// one without LIMIT on a SELECT, or on a compound whose last arm, that holds
/// it, is no aggregate. SQLite passes over an aggregate before it looks.
fn order_droppable(body : Selection) -> Bool {
  guard !body.orders.is_empty() && body.limit is Literal(Integer(-1L)) else {
    return false
  }
  let last = match body.compound {
    Some(arms) if !arms.is_empty() => arms[arms.length() - 1].1
    _ => body
  }
  !selection_aggregate(last)
}

///|
/// The judge a FROM subquery or view runs its FROM item under when SQLite
/// flattens it into the select `judge` describes (flattenSubquery): a plain
/// SELECT of one FROM item, without DISTINCT, aggregates, windows, LIMIT or
/// OFFSET, in a select without windows or RIGHT and FULL joins, not to the
/// right of a LEFT JOIN in a DISTINCT select, and without an ORDER BY when
/// the select has one or aggregates. The select takes its ORDER BY.
fn flatten_judge(
  judge : OrderJudge,
  body : Selection,
  source : Source,
) -> OrderJudge? {
  guard flattenable_body(body) &&
    flatten_allows(judge, source, !body.orders.is_empty()) else {
    return None
  }
  Some({
    ..judge,
    ordered: judge.ordered || (!body.orders.is_empty() && !judge.noop),
    left: judge.left || source.left,
  })
}

///|
/// The restrictions of flattenSubquery on the subquery `flatten_judge` names.
fn flattenable_body(body : Selection) -> Bool {
  body.compound is None &&
  !body.distinct &&
  body.sources.length() == 1 &&
  body.limit is Literal(Integer(-1L)) &&
  body.offset is Literal(Integer(0L)) &&
  !selection_aggregate(body) &&
  !selection_windows(body)
}

///|
/// The restrictions of flattenSubquery on the select `flatten_judge` names,
/// for a subquery at `source`, `ordered` when it has ORDER BY.
fn flatten_allows(judge : OrderJudge, source : Source, ordered : Bool) -> Bool {
  !judge.windows &&
  !judge.right_join &&
  !(ordered && (judge.ordered || judge.aggregate)) &&
  (!(judge.left || source.left) || !judge.distinct)
}

///|
/// A FROM subquery body as the select `judge` describes runs it, and the
/// judge of its own FROM item when SQLite flattens it.
fn derived_order(
  judge : OrderJudge,
  body : Selection,
  source : Source,
) -> (Selection, OrderJudge?) {
  let drops = judge_drops(judge) ||
    (judge.noop && flatten_judge(judge, body, source) is Some(_))
  let evaluated = if drops && order_droppable(body) {
    { ..body, orders: [], }
  } else {
    body
  }
  (evaluated, flatten_judge(judge, evaluated, source))
}

///|
/// Where a WITH CTE is bound without its ORDER BY, for a reference whose
/// select drops it. NUL cannot occur in user SQL identifiers.
fn unordered_cte_key(name : String) -> String {
  "\u{0}unordered:" + identifier(name)
}

///|
/// Where a WITH CTE whose body SQLite may flatten is bound without its ORDER
/// BY, for a reference whose select discards it (`OrderJudge::noop`).
fn flattened_cte_key(name : String) -> String {
  "\u{0}flattened:" + identifier(name)
}

///|
/// Where the failure of the CTE form bound at `key` waits for a reference
/// that reads the form. The marker's one column is named by the message.
fn failed_cte_key(key : String) -> String {
  "\u{0}failed:" + key
}

///|
/// The keys besides its own name that a binding of the CTE `name` may hold.
fn cte_form_keys(name : String) -> Array[String] {
  let unordered = unordered_cte_key(name)
  let flattened = flattened_cte_key(name)
  [
    unordered,
    flattened,
    failed_cte_key(identifier(name)),
    failed_cte_key(unordered),
    failed_cte_key(flattened),
  ]
}

///|
/// Removes the forms an outer binding of the CTE `name` left, so that a
/// binding that shadows it, such as a recursive CTE's working row, is read
/// as itself.
fn clear_cte_forms(ctes : Map[String, Relation], name : String) -> Unit {
  for key in cte_form_keys(name) {
    ctes.remove(key)
  }
}

///|
/// Binds `relation` as the CTE `name`, alone.
fn set_cte(
  ctes : Map[String, Relation],
  name : String,
  relation : Relation,
) -> Unit {
  clear_cte_forms(ctes, name)
  ctes[identifier(name)] = relation
}

///|
/// A CTE form computed before a reference reads it. SQLite computes only the
/// forms its references read, so a form's error is raised by the reference
/// that reads it (`source_rows`); the form is bound empty, with `template`.
fn cte_form(
  ctes : Map[String, Relation],
  key : String,
  result : Result[Relation, SqlError],
  template : Environment,
) -> Relation raise SqlError {
  match result {
    Ok(relation) => relation
    Err(SqlError(message)) => {
      ctes[failed_cte_key(key)] = {
        rows: [],
        template: [binding(message, Null)],
      }
      { rows: [], template, }
    }
    Err(e) => raise e
  }
}

///|
/// Binds a select's WITH CTEs and FROM subqueries in `ctes`, in order. A FROM
/// subquery runs as `derived_order` gives it. A WITH CTE whose ORDER BY a
/// reference may drop is also bound without it, under `unordered_cte_key`,
/// for each reference to choose (`source_rows`); SQLite decides per
/// reference. The error of a form waits for a reference that reads it.
fn bind_select_ctes(
  select : Selection,
  ctes : Map[String, Relation],
  context : Evaluation,
  judge : OrderJudge,
) -> Unit raise SqlError {
  for (name, selection) in select.ctes {
    let key = identifier(name)
    let ctx = { ..context, ctes, }
    if name.has_prefix("\u{0}derived:") {
      let (evaluated, scope) = match
        select.sources.search_by(s => s.name == name) {
        Some(i) => derived_order(judge, selection, select.sources[i])
        None => (selection, None)
      }
      set_cte(
        ctes,
        name,
        statement_cte(
          select,
          name,
          selection,
          ctx,
          evaluated=Some(evaluated),
          scope~,
        ),
      )
      continue
    }
    let droppable = order_droppable(selection) &&
      !(CAP_QUERY_RECURSIVE_CTE && recursive_cte(select, name, selection)) &&
      (
        !CAP_EXPRESSION_SUBQUERY ||
        cte_once_frame(context.store, selection) is None
      )
    let direct = select.sources.any(s => identifier(s.name) == key)
    let beyond = droppable && cte_read_beyond_from(select, key)
    if droppable && direct && !beyond && judge_drops(judge) {
      // Every reference drops the ORDER BY: only that form is read.
      set_cte(
        ctes,
        name,
        execute_cte(select, name, { ..selection, orders: [], }, ctx),
      )
      continue
    }
    if !(droppable && ((judge.noop && direct) || beyond)) {
      set_cte(ctes, name, statement_cte(select, name, selection, ctx))
      continue
    }
    let relation : Result[Relation, SqlError] = Ok(
      statement_cte(select, name, selection, ctx),
    ) catch {
      e => Err(e)
    }
    let unordered : Result[Relation, SqlError] = Ok(
      execute_cte(select, name, { ..selection, orders: [], }, ctx),
    ) catch {
      e => Err(e)
    }
    let template = match (relation, unordered) {
      (Ok(r), _) | (_, Ok(r)) => r.template
      (Err(e), Err(_)) => raise e
    }
    clear_cte_forms(ctes, name)
    ctes[key] = cte_form(ctes, key, relation, template)
    let unordered_key = unordered_cte_key(name)
    ctes[unordered_key] = cte_form(ctes, unordered_key, unordered, template)
    if flattenable_body(selection) {
      let flattened_key = flattened_cte_key(name)
      ctes[flattened_key] = cte_form(ctes, flattened_key, unordered, template)
    }
  }
}

///|
/// Whether a select may read its CTE `key` other than as one of its own FROM
/// items: in a FROM subquery, another CTE, an expression, an ON term or a
/// compound arm. Names an inner WITH binds count too.
fn cte_read_beyond_from(select : Selection, key : String) -> Bool {
  let names : Map[String, Bool] = Map([])
  selection_source_names({ ..select, ctes: [], sources: [], }, names)
  for source in select.sources {
    expression_source_names(source.on, names)
  }
  for c in select.ctes {
    if identifier(c.0) != key {
      selection_source_names(c.1, names)
    }
  }
  names.contains(key)
}

///|
fn selection_aggregate(select : Selection) -> Bool {
  !select.groups.is_empty() ||
  select.projections.any(p => aggregate(p.expression)) ||
  aggregate(select.having) ||
  select.orders.any(o => aggregate(o.expression))
}

///|
fn selection_windows(select : Selection) -> Bool {
  guard FEATURE_WINDOWS else { return false }
  let found = Ref(false)
  for p in select.projections {
    if p.expression is RowNumber(_) {
      found.val = true
    }
    walk_windows(p.expression, _ => found.val = true, _ => ())
  }
  for o in select.orders {
    walk_windows(o.expression, _ => found.val = true, _ => ())
  }
  found.val
}

///|
/// Whether `e` holds an aggregate whose result may follow its input order:
/// any but count(), min() and max() (SQLITE_FUNC_ANYORDER), with or without
/// DISTINCT or FILTER.
fn order_aggregate(e : Expr) -> Bool {
  match e {
    Call("$outer", [Literal(Integer(levels)), _, x]) =>
      levels == 0L && order_aggregate(x)
    Call(name, args) =>
      (
        aggregate_name(name, args.length()) &&
        !["count", "min", "max"].contains(name)
      ) ||
      args.any(order_aggregate)
    Binary(_, a, b) => order_aggregate(a) || order_aggregate(b)
    InSelect(x, _) =>
      order_aggregate(x) ||
      (
        CAP_EXPRESSION_SUBQUERY &&
        subquery_lifted_aggregates(e).any(order_aggregate)
      )
    ScalarSelect(_) | Exists(_) =>
      CAP_EXPRESSION_SUBQUERY &&
      subquery_lifted_aggregates(e).any(order_aggregate)
    Between(e, a, b) =>
      order_aggregate(e) || order_aggregate(a) || order_aggregate(b)
    Case(base, arms, otherwise) =>
      base.map(order_aggregate).unwrap_or(false) ||
      arms.any(arm => order_aggregate(arm.0) || order_aggregate(arm.1)) ||
      order_aggregate(otherwise)
    Unary(_, e) | Collate(e, _) | Cast(e, _) => order_aggregate(e)
    _ => false
  }
}
