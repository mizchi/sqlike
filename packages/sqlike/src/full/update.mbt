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
  prepare_foreign_table(store, table)
  let columns = match prepared_update {
    Some(plan) => plan.columns
    None => setters.map(p => p.0)
  }
  prepare_trigger_event(store, table, "update", columns)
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
      [predicate] + evaluated_setter_expressions(table, setters),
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
  for candidate in candidates {
    let matches = match prepared_update {
      Some(plan) => evaluate_bound(plan.predicate, bound_input(candidate))
      None => evaluate(predicate, bound_input(candidate).environment())
    }
    if truth(matches) == 1 {
      matched.push(candidate)
    }
  }
  // A row a trigger changed is still updated from its current values; a row a
  // trigger deleted is skipped. WHERE is not tested again.
  for candidate in matched {
    let row = if rereads {
      guard reread_target_row(store, table, candidate) is Some(current) else {
        continue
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
  rows
}
