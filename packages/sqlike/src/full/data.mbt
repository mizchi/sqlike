///|
/// Parser-free data execution shared by SQL and precompiled entry points.
fn execute_data_statement(
  store : Store,
  statement : DataStatement,
  params : Array[Value],
  prepared_selection~ : PreparedSelection? = None,
  prepared_update~ : PreparedUpdatePlan? = None,
) -> Array[Environment] raise SqlError {
  let previous = store.triggers.prior_changes
  store.triggers.prior_changes = connection_changes(store)
  store.triggers.data_depth += 1
  let top_write = !data_readonly(statement) && store.triggers.active.is_empty()
  if !data_readonly(statement) {
    store.triggers.failed_statement = false
  }
  if top_write {
    store.transactions.foreign_statement = 0
    sequence_begin(store, statement)
  }
  // Each INSERT / UPDATE / DELETE installs its own once-evaluated subqueries;
  // a trigger body statement must not replace the firing statement's.
  let previous_frames = store.triggers.frames
  defer {
    store.triggers.prior_changes = previous
    store.triggers.data_depth -= 1
    store.triggers.frames = previous_frames
  }
  let result = match statement {
    PreparedTransaction(op, name) => {
      guard CAP_STATEMENT_TRANSACTION else {
        fail("catalog capability disabled: transaction")
      }
      return execute_transaction(store, op, name)
    }
    PreparedSelect(select) => {
      guard CAP_STATEMENT_SELECT else {
        fail("catalog capability disabled: select")
      }
      if CAP_QUERY_SOURCE &&
        prepared_selection is Some(metadata) &&
        metadata.point is Some(plan) &&
        execute_bound_point(plan, store, params) is Some(rows) {
        return rows
      }
      return select_rows(store, select, params, 0, prepared=prepared_selection)
    }
    PreparedPragma(name, table) => {
      guard CAP_STATEMENT_PRAGMA else {
        fail("catalog capability disabled: pragma")
      }
      return execute_pragma(store, name, table, None, params)
    }
    PreparedInsert(insertion) => {
      guard CAP_STATEMENT_INSERT else {
        fail("catalog capability disabled: insert")
      }
      insert_rows(store, insertion, params)
    }
    PreparedUpdate(name, setters, predicate, returning) => {
      guard CAP_STATEMENT_UPDATE else {
        fail("catalog capability disabled: update")
      }
      if FEATURE_UPDATE_FROM && update_from_expression(predicate) {
        let plan = match prepared_update {
          Some(plan) => plan
          None => {
            let (plan, _) = prepare_update(
              store,
              name,
              setters,
              predicate,
              returning,
              params.length(),
            )
            plan
          }
        }
        let (with_clause, _) = update_with_parts(predicate)
        execute_update_from(store, plan, params, returning, with_clause)
      } else {
        execute_update(
          store, name, setters, predicate, returning, params, prepared_update,
        )
      }
    }
    PreparedDelete(name, predicate, returning) => {
      guard CAP_STATEMENT_DELETE else {
        fail("catalog capability disabled: delete")
      }
      let table = get_table(store, name)
      let with_triggers = store.objects.any(o => {
        o.kind == "trigger" &&
        matches_identifier(o.table, identifier(table.name))
      })
      let rereads = with_triggers ||
        foreign_actions_possible(store, table, false)
      let rows : Array[Environment] = []
      store.changes = 0
      let template = row_environment(
        table,
        { id: 0L, values: Array::make(table.columns.length(), Null), },
        table.name,
      )
      prepare_expression(
        predicate,
        evaluation(store, params, template),
        false,
        false,
      )
      prepare_returning(returning, evaluation(store, params, template))
      prepare_program_once(store, "d\u{0}\{table.name}", () => {
        prepare_foreign_write(store, table, DeleteRows)
        prepare_write_program(store, table, DeleteRows, [], [])
      })
      let budget = in_cache_budget()
      let in_lists = in_list_frames(
        statement_in_lists(
          [predicate] + returning.map(p => p.expression),
          evaluation(store, params, template),
        ),
        budget~,
      )
      if CAP_EXPRESSION_SUBQUERY {
        store.triggers.frames = data_statement_frames(
          store,
          params,
          template,
          [predicate],
          returning.map(p => p.expression),
          table.name,
          budget,
          before_writes=1,
        )
      }
      let row_context = (row : StoredRow) => {
        ..evaluation(store, params, row_environment_from(template, row)),
        in_lists,
      }
      // As in UPDATE, every row is tested before the first delete.
      let matched : Array[StoredRow] = []
      let scope = { ..evaluation(store, params, template), in_lists, }
      let filter = where_plan(predicate, scope, Some(table))
      let hoisted = filter.constants_hold(scope)
      for
        candidate in primary_candidates(store, table, predicate, params, name).unwrap_or_else(() => {
            candidate_rows(
              store,
              table,
              rowid_equality(table, predicate, params, name),
            )
          },
        ) {
        if !hoisted {
          break
        }
        if filter.row_holds(row_context(candidate)) {
          matched.push(candidate)
        }
      }
      // In scan order, as in UPDATE. Without RETURNING, triggers and foreign
      // keys nothing sees the order: a delete fails only for a foreign key,
      // with the same message for every row. The foreign key counters see it.
      let targets = if rereads ||
        !returning.is_empty() ||
        foreign_keys_involved(store, table) {
        scan_order(store, table, matched)
      } else {
        matched
      }
      for candidate in targets {
        let row = if rereads {
          guard reread_target_row(store, table, candidate) is Some(current) else {
            continue
          }
          current
        } else {
          candidate
        }
        if remove_row(store, table, row, 0, true) {
          // SQLite computes RETURNING after the row's foreign key actions and
          // before its AFTER triggers.
          if !returning.is_empty() {
            rows.push(project(returning, row_context(row)))
          }
          after_delete_triggers(store, table, row, true)
          store.changes += 1
        }
      }
      rows
    }
  }
  if top_write {
    sequence_end(store)
    foreign_statement_end(store)
  }
  result
}

///|
fn updated_row_from_plan(
  plan : PreparedUpdatePlan,
  previous : StoredRow,
  input : BoundInput,
) -> StoredRow raise SqlError {
  let values = previous.values.copy()
  for setter in plan.setters {
    values[setter.column] = apply_affinity(
      evaluate_bound(setter.expression, input),
      setter.affinity,
    )
  }
  finish_updated_row(previous, values, plan.integer_primary)
}
