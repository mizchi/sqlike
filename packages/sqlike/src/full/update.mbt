///|
fn execute_update(
  store : Store,
  name : String,
  setters : Array[(String, Expr)],
  predicate : Expr,
  returning : Array[Projection],
  params : Array[Value],
  prepared_update : PreparedUpdatePlan?,
) -> Array[Environment] raise SqlError {
  guard CAP_STATEMENT_UPDATE else {
    fail("catalog capability disabled: update")
  }
  let table = match prepared_update {
    Some(plan) => store.tables[plan.table_slot]
    None => get_table(store, name)
  }
  let columns = match prepared_update {
    Some(plan) => plan.columns
    None => setters.map(p => p.0)
  }
  let write = update_write(store, table, columns)
  // An target_alias names the target in WHERE and SET; RETURNING keeps the table name.
  let (with_clause, _) = update_with_parts(predicate)
  let (target_alias, predicate) = update_target(predicate)
  let qualifier = if target_alias == "" { table.name } else { target_alias }
  let with_triggers = store.objects.any(o => {
    o.kind == "trigger" && matches_identifier(o.table, identifier(table.name))
  })
  // Triggers and foreign key actions can change or delete a matched row before
  // its own turn; SQLite then reads the row again by its rowid.
  let rereads = with_triggers || foreign_actions_possible(store, table, true)
  let rows : Array[Environment] = []
  store.changes = 0
  let (template, returning_layout) = match prepared_update {
    Some(plan) => (plan.alias_layout, plan.layout)
    None => {
      let returning_layout = row_environment(
        table,
        { id: 0L, values: Array::make(table.columns.length(), Null), },
        table.name,
      )
      let template = if target_alias == "" {
        returning_layout
      } else {
        returning_layout.map(b => { ..b, qualifier, })
      }
      let context = evaluation(store, params, template)
      prepare_expression(predicate, context, false, false)
      prepare_returning(returning, evaluation(store, params, returning_layout))
      for (n, e) in setters {
        ignore(writable_column(table, n))
        prepare_expression(e, context, false, false)
      }
      if with_clause is Some(_) {
        validate_statement_once(
          store,
          table.name,
          params,
          template,
          [predicate] + evaluated_setter_expressions(table, setters),
          returning.map(p => p.expression),
          before_writes=1,
          returning_row=Some(returning_layout),
          statement_with=with_clause,
        )
      }
      (template, returning_layout)
    }
  }
  // SQLite resolves the statement's names before it compiles the foreign key
  // checks, actions and triggers.
  prepare_program_once(store, "u\u{0}\{table.name}\u{0}" + columns.join("\u{0}"), () => {
    prepare_foreign_write(store, table, write)
    prepare_write_program(store, table, write, columns, [])
  })
  let access_qualifier = if target_alias == "" { name } else { target_alias }
  let candidates = match prepared_update {
    Some(plan) => bound_candidates(plan.access, store, table, params)
    None =>
      primary_candidates(store, table, predicate, params, access_qualifier).unwrap_or_else(() => {
          candidate_rows(
            store,
            table,
            rowid_equality(table, predicate, params, access_qualifier),
          )
        },
      )
  }
  let budget = in_cache_budget()
  let in_lists = in_list_frames(
    match prepared_update {
      Some(plan) => plan.in_lists
      None =>
        update_in_lists(
          [predicate] + setters.map(p => p.1),
          evaluation(store, params, template),
          returning.map(p => p.expression),
          evaluation(store, params, returning_layout),
        )
    },
    budget~,
  )
  if CAP_EXPRESSION_SUBQUERY {
    store.triggers.frames = data_statement_frames(
      store,
      params,
      template,
      match prepared_update {
        Some({ body: Some(body), .. }) => body
        _ => [predicate] + evaluated_setter_expressions(table, setters)
      },
      returning.map(p => p.expression),
      table.name,
      budget,
      returning_row=Some(returning_layout),
      before_writes=1,
      statement_with=with_clause,
    )
  }
  let bound_input = (row : StoredRow) => {
    let input : BoundInput = {
      store,
      params,
      row,
      layout: template,
      context: None,
      joined: None,
      in_lists,
    }
    input
  }
  // SQLite evaluates the whole WHERE before the first write, so its subqueries
  // and the rows it tests are never the ones this statement or a trigger wrote.
  let matched : Array[StoredRow] = []
  // A prepared plan binds against this layout alone; inside a trigger the
  // terms read NEW/OLD and stay generic.
  let (filter, ordered) = match prepared_update {
    Some({ filter: Some(prepared), .. }) => (prepared.plan, prepared.ordered)
    _ => {
      let scope = evaluation(store, params, template)
      let filter = where_plan(predicate, scope, Some(table))
      let ordered = if filter.ordered && prepared_update is Some(_) {
        Some(filter.terms.map(t => bind_expression(t, scope)))
      } else {
        None
      }
      (filter, ordered)
    }
  }
  let hoisted = filter.constants.is_empty() ||
    filter.constants_hold(evaluation(store, params, template))
  for candidate in (if hoisted { candidates } else { [] }) {
    let matches = match (ordered, prepared_update) {
      (Some(terms), _) =>
        terms.all(t => bound_where_holds(t, bound_input(candidate)))
      (None, Some(plan)) =>
        bound_where_holds(plan.predicate, bound_input(candidate))
      (None, None) => filter.row_holds(bound_input(candidate).environment())
    }
    if matches {
      matched.push(candidate)
    }
  }
  // A row a trigger changed is still updated from its current values; a row a
  // trigger deleted is skipped. WHERE is not tested again.
  let write = (candidate : StoredRow) => {
    let row = if rereads {
      guard reread_target_row(store, table, candidate) is Some(current) else {
        return
      }
      current
    } else {
      candidate
    }
    let input = bound_input(row)
    let next = match prepared_update {
      Some(plan) => updated_row_from_plan(plan, row, input)
      None =>
        updated_row(
          store,
          table,
          row,
          setters,
          [],
          params,
          generated=false,
          in_lists~,
          qualifier=Some(qualifier),
        )
    }
    if apply_update_row(
        store,
        table,
        row,
        next,
        columns,
        params,
        returning,
        returning_layout,
        prepared_update.map(p => p.returning),
        with_triggers,
        in_lists~,
      )
      is Some(result) {
      rows.push(result)
    }
  }
  // SQLite writes the targets in scan order (rowid, or the PRIMARY KEY index
  // of a WITHOUT ROWID table), which RETURNING, triggers, foreign key actions
  // and each row's UNIQUE checks follow.
  // One row has one order.
  write_targets(
    store,
    table,
    if matched.length() > 1 &&
      update_order_seen(store, table, columns, setters, returning, rereads) {
      scan_order(store, table, matched)
    } else {
      matched
    },
    write,
  )
  rows
}

///|
/// Whether the order UPDATE writes its targets in can show in more than which
/// failure it reports. RETURNING, triggers and foreign key actions see it. A
/// conflict clause, a SET subquery (which sees the rows written before it) or a
/// UNIQUE key that may change (also through a generated column, an expression
/// or a partial index) makes one row's outcome depend on the rows before it.
/// RAISE(IGNORE) in a trigger body's SET ends the trigger program at the first
/// row in scan order that reaches it and keeps the rows written before it.
fn update_order_seen(
  store : Store,
  table : Table,
  columns : Array[String],
  setters : Array[(String, Expr)],
  returning : Array[Projection],
  rereads : Bool,
) -> Bool raise SqlError {
  if rereads ||
    !returning.is_empty() ||
    store.triggers.conflict_override is Some(_) ||
    (
      store.foreign_keys &&
      update_write(store, table, columns) is UpdateColumns(changed) &&
      foreign_update_required(store, table, changed)
    ) ||
    setters.length() != columns.length() ||
    setters.any(setter => {
      has_subquery(setter.1) || (CAP_FUNCTION_RAISE && has_raise(setter.1))
    }) {
    return true
  }
  let changed = table.columns.map(column => {
    FEATURE_GENERATED_COLUMNS && generated_column(column)
  })
  for name in columns {
    let key = identifier(name)
    // The rowid is a key of its own.
    guard table.columns.search_by(c => identifier(c.name) == key) is Some(i) else {
      return true
    }
    changed[i] = true
  }
  unique_indexes(store, table).any(index => {
    index.predicate is Some(_) ||
    index.parts.any(part => part.column < 0 || changed[part.column])
  })
}

///|
fn has_raise(e : Expr) -> Bool {
  match e {
    Call(name, args) => name == "raise" || args.any(has_raise)
    Unary(_, e) | Collate(e, _) | Cast(e, _) => has_raise(e)
    Binary(_, a, b) => has_raise(a) || has_raise(b)
    Between(e, a, b) => has_raise(e) || has_raise(a) || has_raise(b)
    Case(base, arms, otherwise) =>
      base.map(has_raise).unwrap_or(false) ||
      arms.any(arm => has_raise(arm.0) || has_raise(arm.1)) ||
      has_raise(otherwise)
    _ => false
  }
}
