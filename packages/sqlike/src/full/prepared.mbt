///|
#derive(ToJson)
priv struct CompiledQuery {
  name : String
  parameters : Int32
  names : Array[String]
  statement : DataStatement
}

///|
#derive(ToJson, FromJson)
priv struct CompiledProgram {
  format : String
  schema : Store
  queries : Array[CompiledQuery]
  storage : StoragePlan?
}

///|
struct Program {
  schema : Store
  queries : Map[String, CompiledQuery]
  selections : Map[String, PreparedSelection]
  updates : Map[String, PreparedUpdatePlan]
  id : String
  storage : StoragePlan?
}

///|
struct Query {
  program_id : String
  plan : CompiledQuery
  selection : PreparedSelection?
  update : PreparedUpdatePlan?
}

///|
/// Derived from the validated fixed schema, never serialized into moon-aot@1.
/// No Store, Table, row, parameter, clock or connection state is retained.
priv struct PreparedSelection {
  output : Environment
  simple : PreparedProjection?
  point : PreparedPoint?
  row_metadata : Array[PreparedRowMetadata]
  in_lists : Array[PreparedInList]
  in_selects : Array[PreparedInSelect]
  representative : AggregateRepresentativePlan?
  /// What a top-level run of the SELECT this plan was prepared from computes
  /// before reading a row. None for a plan of a SELECT already resolved.
  resolution : PreparedResolution?
}

///|
/// The SELECT with its result names resolved (`resolve_result_names`), its
/// order judge (`select_judge`) and whether it may call random()
/// (`selection_random`). They read only the SELECT and the fixed schema.
priv struct PreparedResolution {
  source : Selection
  resolved : Selection
  judge : OrderJudge
  random : Bool
}

///|
priv struct PreparedProjection {
  layout : Environment
  columns : Array[RowProjection]
}

///|
/// Runtime-only metadata from the validated fixed schema. Like PreparedSelection,
/// this contains no Store/Table, live row, bindings or connection state.
priv struct PreparedUpdatePlan {
  table_slot : Int32
  /// RETURNING reads the target under its table name.
  layout : Environment
  /// WHERE and SET read it under its target_alias, when it has one.
  alias_layout : Environment
  columns : Array[String]
  setters : Array[PreparedSetter]
  integer_primary : Int32
  predicate : BoundExpression
  access : BoundAccess
  returning : BoundProjection
  from_plan : PreparedUpdateFromPlan?
  in_lists : Array[PreparedInList]
  /// The WHERE plan (`where_plan`), which reads only the fixed schema, with
  /// its row terms bound when SQLite tests them in order. None when planning
  /// failed here; execution then plans again and fails there.
  filter : PreparedWhere?
  /// WHERE and the SET expressions SQLite evaluates
  /// (`evaluated_setter_expressions`); None for UPDATE FROM.
  body : Array[Expr]?
}

///|
priv struct PreparedWhere {
  plan : WherePlan
  ordered : Array[BoundExpression]?
}

///|
priv struct PreparedSetter {
  column : Int32
  affinity : String
  expression : BoundExpression
}

///|
fn prepare_update(
  store : Store,
  name : String,
  setters : Array[(String, Expr)],
  predicate : Expr,
  returning : Array[Projection],
  parameters : Int32,
  layouts~ : Map[String, Environment] = Map([]),
) -> (PreparedUpdatePlan, Array[String]) raise SqlError {
  guard CAP_STATEMENT_UPDATE else {
    fail("catalog capability disabled: update")
  }
  let table = dml_table(store, name)
  let write = update_write(store, table, setters.map(p => p.0))
  let layout = match layouts.get(table.name) {
    Some(layout) => layout
    None => {
      let layout = row_environment(
        table,
        { id: 0L, values: Array::make(table.columns.length(), Null), },
        table.name,
      )
      layouts[table.name] = layout
      layout
    }
  }
  let (with_clause, inner) = update_with_parts(predicate)
  if FEATURE_UPDATE_FROM && update_from_expression(predicate) {
    let prepared = prepare_update_from(
      store, table, layout, setters, inner, returning, parameters,
    )
    if with_clause is Some(w) {
      // SET and WHERE are computed before the first write.
      validate_statement_once(
        store,
        table.name,
        Array::make(parameters, Null),
        layout,
        [],
        returning.map(p => p.expression),
        before_writes=0,
        statement_with=Some(w),
      )
    }
    prepare_foreign_write(store, table, write)
    return prepared
  }
  let (target_alias, predicate) = update_target(predicate)
  let alias_layout = if target_alias == "" {
    layout
  } else {
    layout.map(b => { ..b, qualifier: target_alias, })
  }
  let params : Array[Value] = Array::make(parameters, Null)
  let context = evaluation(store, params, alias_layout)
  let returning_context = evaluation(store, params, layout)
  let live = surviving_setters(
    validate_update(
      table,
      setters,
      predicate,
      returning,
      context,
      returning_context=Some(returning_context),
    ),
    p => p.0,
  )
  let resolved = live.map(pair => {
    let (column, expression) = pair
    {
      column,
      affinity: column_affinity(table, table.columns[column]),
      expression: bind_expression(expression, context),
    }
  })
  validate_statement_once(
    store,
    table.name,
    params,
    alias_layout,
    [predicate] + live.map(p => p.1),
    returning.map(p => p.expression),
    before_writes=1,
    returning_row=Some(layout),
    statement_with=with_clause,
  )
  // After the names, as SQLite compiles the foreign key checks.
  prepare_foreign_write(store, table, write)
  let in_lists = update_in_lists(
    [predicate] + setters.map(p => p.1),
    context,
    returning.map(p => p.expression),
    returning_context,
  )
  let returning = bind_projection(returning, returning_context)
  let filter = Some(prepared_where(predicate, context, table)) catch {
    _ => None
  }
  (
    {
      table_slot: prepared_table_slot(store, table),
      layout,
      alias_layout,
      columns: setters.map(p => p.0),
      setters: resolved,
      integer_primary: integer_primary(table),
      predicate: bind_expression(predicate, context),
      access: bind_access(table, predicate, alias_layout),
      returning,
      from_plan: None,
      in_lists,
      filter,
      body: Some([predicate] + live.map(p => p.1)),
    },
    returning.output.map(b => b.name),
  )
}

///|
fn prepared_where(
  predicate : Expr,
  context : Evaluation,
  table : Table,
) -> PreparedWhere raise SqlError {
  let plan = where_plan(predicate, context, Some(table))
  {
    plan,
    ordered: if plan.ordered {
      Some(plan.terms.map(t => bind_expression(t, context)))
    } else {
      None
    },
  }
}

///|
/// Semantic validation also serves trigger bodies with live OLD/NEW scopes.
/// Executable slot binding is a separate step for fixed-schema top-level plans.
fn validate_update(
  table : Table,
  setters : Array[(String, Expr)],
  predicate : Expr,
  returning : Array[Projection],
  context : Evaluation,
  returning_context~ : Evaluation? = None,
) -> Array[(Int32, Expr)] raise SqlError {
  prepare_expression(predicate, context, false, false)
  let resolved = setters.map(pair => {
    let (name, expression) = pair
    let column = writable_column(table, name)
    prepare_expression(expression, context, false, false)
    (column, expression)
  })
  prepare_returning(returning, returning_context.unwrap_or(context))
  resolved
}

///|
fn prepare_selection(
  store : Store,
  select : Selection,
  parameters : Int32,
  output~ : Environment? = None,
  resolved~ : Bool = false,
) -> PreparedSelection raise SqlError {
  let parts = Ref(None)
  let source = select
  let select = if resolved {
    select
  } else {
    resolve_result_names(
      select,
      evaluation(store, Array::make(parameters, Null), []),
      keep=parts,
    )
  }
  let output = match output {
    Some(output) => output
    None =>
      selection_template(
        select,
        evaluation(store, Array::make(parameters, Null), []),
        resolved=true,
        parts=parts.val,
      )
  }
  let mut simple : PreparedProjection? = None
  let mut point : PreparedPoint? = None
  let row_metadata : Array[PreparedRowMetadata] = []
  let in_lists : Array[PreparedInList] = []
  let in_selects : Array[PreparedInSelect] = []
  if CAP_QUERY_SOURCE && select.sources.length() == 1 {
    let source = select.sources[0]
    let key = identifier(source.name)
    for slot, table in store.tables {
      if matches_identifier(table.name, key) {
        let layout = row_environment(
          table,
          { id: 0L, values: Array::make(table.columns.length(), Null), },
          source.qualifier,
        )
        let columns = simple_projection(select, table, source.qualifier)
        if columns is Some(columns) && columns.length() == output.length() {
          simple = Some({ layout, columns, })
        }
        point = prepare_point(
          store, select, table, slot, layout, columns, parameters,
        )
        if OPT_ROW_METADATA &&
          FEATURE_ROW_VALUES &&
          select.ctes.is_empty() &&
          select.compound is None {
          let context = evaluation(store, Array::make(parameters, Null), layout)
          if context.outer.is_empty() {
            prepare_row_metadata(select.predicate, context, row_metadata)
            for p in select.projections {
              prepare_row_metadata(p.expression, context, row_metadata)
            }
          }
        }
        break
      }
    }
  }
  if select.compound is None &&
    (
      (OPT_IN_LIST_LOOKUP && CAP_FUNCTION_IN_LIST) ||
      (OPT_IN_SELECT_LOOKUP && CAP_QUERY_IN_SELECT)
    ) &&
    ([select.predicate] + select.projections.map(p => p.expression)).any(
      lookup_expression,
    ) {
    let context = selection_source_context(
      select,
      evaluation(store, Array::make(parameters, Null), []),
    )
    for
      expression in [select.predicate] +
      select.projections.map(p => p.expression) {
      if OPT_IN_LIST_LOOKUP && CAP_FUNCTION_IN_LIST {
        prepare_in_lists(expression, context, in_lists)
      }
      if OPT_IN_SELECT_LOOKUP && CAP_QUERY_IN_SELECT {
        prepare_in_select(expression, context, in_selects)
      }
    }
  }
  {
    output,
    simple,
    point,
    row_metadata,
    in_lists,
    in_selects,
    representative: if CAP_QUERY_AGGREGATE_REPRESENTATIVE {
      aggregate_representative_plan(select)
    } else {
      None
    },
    resolution: if resolved {
      None
    } else {
      Some({
        source,
        resolved: select,
        judge: select_judge(select, !select.orders.is_empty(), false, false),
        random: CAP_FUNCTION_RANDOM && selection_random(store, source, 0),
      })
    },
  }
}

///|
/// The resolution `plan` holds for `select`, when this run is the top-level
/// one it was prepared for.
fn prepared_resolution(
  plan : PreparedSelection?,
  select : Selection,
  context : Evaluation,
) -> PreparedResolution? {
  match plan {
    Some({ resolution: Some(resolution), .. }) if physical_equal(
        resolution.source,
        select,
      ) &&
      context.depth == 0 &&
      context.outer.is_empty() &&
      context.row.is_empty() &&
      context.ctes.is_empty() => Some(resolution)
    _ => None
  }
}

///|
fn prepared_table_slot(store : Store, table : Table) -> Int32 raise SqlError {
  for i, candidate in store.tables {
    if candidate.name == table.name {
      return i
    }
  }
  fail("invalid prepared table")
}

///|
fn data_readonly(statement : DataStatement) -> Bool {
  match statement {
    PreparedSelect(_) | PreparedPragma(_, _) => true
    _ => false
  }
}

///|
fn prepared_names(
  store : Store,
  statement : DataStatement,
  count : Int32,
) -> Array[String] raise SqlError {
  let params = Array::make(count, Value::Null)
  match statement {
    PreparedTransaction(_, _) => {
      guard CAP_STATEMENT_TRANSACTION else {
        fail("catalog capability disabled: transaction")
      }
      []
    }
    PreparedSelect(select) => {
      guard CAP_STATEMENT_SELECT else {
        fail("catalog capability disabled: select")
      }
      selection_template(select, evaluation(store, params, [])).map(b => b.name)
    }
    PreparedPragma(name, table) => {
      guard CAP_STATEMENT_PRAGMA else {
        fail("catalog capability disabled: pragma")
      }
      ignore(execute_pragma(store, name, table, None, params))
      match name {
        "index_list" => ["seq", "name", "unique", "origin", "partial"]
        "index_info" => ["seqno", "cid", "name"]
        "index_xinfo" => ["seqno", "cid", "name", "desc", "coll", "key"]
        "table_info" => ["cid", "name", "type", "notnull", "dflt_value", "pk"]
        "table_xinfo" =>
          ["cid", "name", "type", "notnull", "dflt_value", "pk", "hidden"]
        "foreign_key_list" =>
          [
            "id", "seq", "table", "from", "to", "on_update", "on_delete", "match",
          ]
        "foreign_key_check" => ["table", "rowid", "parent", "fkid"]
        _ => [name]
      }
    }
    PreparedInsert(insertion) => {
      guard CAP_STATEMENT_INSERT else {
        fail("catalog capability disabled: insert")
      }
      let table = dml_table(store, insertion.table)
      let columns = if insertion.columns.is_empty() {
        insert_columns(table).map(i => table.columns[i].name)
      } else {
        insertion.columns
      }
      for name in columns {
        ignore(insertion_column(table, name, written=insertion.table))
      }
      if CAP_QUERY_INSERT_SELECT && insertion.selection is Some(select) {
        guard selection_template(select, evaluation(store, params, [])).length() ==
          columns.length() else {
          fail("INSERT SELECT column count mismatch")
        }
      }
      for row in insertion.values {
        guard row.is_empty() || row.length() == columns.length() else {
          fail("INSERT value count mismatch")
        }
        for value in row {
          prepare_expression(value, evaluation(store, params, []), false, false)
        }
      }
      let empty = { id: 0L, values: Array::make(table.columns.length(), Null), }
      let row = row_environment(table, empty, table.name)
      let excluded = row_environment(table, empty, "excluded")
      for (name, expression) in insertion.updates {
        ignore(writable_column(table, name))
        prepare_expression(
          expression,
          evaluation(store, params, row + excluded),
          false,
          false,
        )
      }
      prepare_expression(
        insertion.predicate,
        evaluation(store, params, row + excluded),
        false,
        false,
      )
      prepare_returning(insertion.returning, evaluation(store, params, row))
      prepare_insert_checks(store, table, insertion)
      validate_statement_once(
        store,
        table.name,
        params,
        row + excluded,
        evaluated_setter_expressions(table, insertion.updates) +
        [insertion.predicate],
        insertion.returning.map(p => p.expression),
        before_writes=0,
      )
      project_template(insertion.returning, evaluation(store, params, row)).map(b => {
          b.name
        },
      )
    }
    PreparedUpdate(name, setters, predicate, returning) => {
      guard CAP_STATEMENT_UPDATE else {
        fail("catalog capability disabled: update")
      }
      if FEATURE_UPDATE_FROM && update_from_expression(predicate) {
        let (_, names) = prepare_update(
          store, name, setters, predicate, returning, count,
        )
        names
      } else {
        let table = dml_table(store, name)
        let write = update_write(store, table, setters.map(p => p.0))
        let (with_clause, _) = update_with_parts(predicate)
        let (target_alias, predicate) = update_target(predicate)
        let layout = row_environment(
          table,
          { id: 0L, values: Array::make(table.columns.length(), Null), },
          table.name,
        )
        let returning_context = evaluation(store, params, layout)
        let context = if target_alias == "" {
          returning_context
        } else {
          evaluation(
            store,
            params,
            layout.map(b => { ..b, qualifier: target_alias, }),
          )
        }
        ignore(
          validate_update(
            table,
            setters,
            predicate,
            returning,
            context,
            returning_context=Some(returning_context),
          ),
        )
        prepare_foreign_write(store, table, write)
        validate_statement_once(
          store,
          table.name,
          params,
          context.row,
          [predicate] + evaluated_setter_expressions(table, setters),
          returning.map(p => p.expression),
          before_writes=1,
          returning_row=Some(layout),
          statement_with=with_clause,
        )
        project_template(returning, returning_context).map(b => b.name)
      }
    }
    PreparedDelete(name, predicate, returning) => {
      guard CAP_STATEMENT_DELETE else {
        fail("catalog capability disabled: delete")
      }
      let table = dml_table(store, name)
      let context = evaluation(
        store,
        params,
        row_environment(
          table,
          { id: 0L, values: Array::make(table.columns.length(), Null), },
          name,
        ),
      )
      prepare_expression(predicate, context, false, false)
      prepare_returning(returning, context)
      prepare_foreign_write(store, table, DeleteRows)
      validate_statement_once(
        store,
        table.name,
        params,
        context.row,
        [predicate],
        returning.map(p => p.expression),
        before_writes=1,
      )
      project_template(returning, context).map(b => b.name)
    }
  }
}

///|
fn program_id(input : String) -> String {
  let mut value = 14695981039346656037UL
  for byte in @utf8.encode(input) {
    value = (value ^ byte.to_uint64()) * 1099511628211UL
  }
  value.to_string()
}

///|
// Shared semantic validation has no dependency on a particular wire decoder.
fn prepare_compiled_program(
  program : CompiledProgram,
  id : String,
) -> Program raise SqlError {
  guard program.format == "moon-aot@1" &&
    program.queries.length() <= 1000 &&
    program.schema.encoding.unwrap_or(1) == 1 else {
    fail("unsupported compiled program")
  }
  sequence_restore(program.schema, saved=true)
  validate_catalog_store(program.schema)
  for object in program.schema.objects {
    if object.kind == "view" {
      guard object.selection is Some(select) else {
        fail("view has no compiled query")
      }
      ignore(selection_template(select, evaluation(program.schema, [], [])))
    }
  }
  let queries : Map[String, CompiledQuery] = Map([])
  let selections : Map[String, PreparedSelection] = Map([])
  let updates : Map[String, PreparedUpdatePlan] = Map([])
  // Share a table's null-valued layout rather than retaining it per UPDATE.
  let update_layouts : Map[String, Environment] = Map([])
  for query in program.queries {
    validate_optional_features(query)
    guard query.name != "" &&
      !queries.contains(query.name) &&
      query.parameters >= 0 &&
      query.parameters <= 10000 else {
      fail("invalid compiled query catalog")
    }
    let names = match query.statement {
      PreparedSelect(select) => {
        guard CAP_STATEMENT_SELECT else {
          fail("catalog capability disabled: select")
        }
        let prepared = prepare_selection(
          program.schema,
          select,
          query.parameters,
        )
        selections[query.name] = prepared
        prepared.output.map(b => b.name)
      }
      PreparedUpdate(name, setters, predicate, returning) => {
        guard CAP_STATEMENT_UPDATE else {
          fail("catalog capability disabled: update")
        }
        let (prepared, names) = prepare_update(
          program.schema,
          name,
          setters,
          predicate,
          returning,
          query.parameters,
          layouts=update_layouts,
        )
        updates[query.name] = prepared
        names
      }
      _ => prepared_names(program.schema, query.statement, query.parameters)
    }
    guard names == query.names else {
      fail("invalid compiled query result metadata")
    }
    queries[query.name] = query
  }
  {
    schema: program.schema,
    queries,
    selections,
    updates,
    id,
    storage: program.storage,
  }
}

///|
/// Load an application build artifact once. It is not an untrusted SQL endpoint.
pub fn Program::load(input : String) -> Program raise SqliteError {
  try {
    guard input.length() <= 1048576 else {
      fail("compiled program resource limit")
    }
    let program : CompiledProgram = @json.from_json(@json.parse(input))
    let added = sequence_table(program.schema) is None
    let validated = prepare_compiled_program(program, "")
    let id = sequence_unrestored(program.schema, added, () => {
      program_id(@json.to_json(program).stringify())
    })
    { ..validated, id, }
  } catch {
    error =>
      raise interface_error(
        match error {
          SqlError(message) => message
          _ => error.to_string()
        },
      )
  }
}

///|
pub fn Program::query(self : Program, name : String) -> Query raise SqliteError {
  guard self.queries.get(name) is Some(plan) else {
    raise sqlite_misuse("unknown query in compiled catalog: " + name)
  }
  {
    program_id: self.id,
    plan,
    selection: self.selections.get(name),
    update: self.updates.get(name),
  }
}

///|
pub fn Connection::from_program(program : Program) -> Connection {
  {
    database: {
      store: copy_store(program.schema),
      serial: 0,
      schema_epoch: 0L,
    },
    program: Some(program),
    closed: false,
    statements: 0,
  }
}

///|
pub fn Connection::prepare_compiled(
  self : Connection,
  query : Query,
) -> Statement raise SqliteError {
  self.healthy()
  guard self.program is Some(program) && program.id == query.program_id else {
    raise sqlite_misuse("compiled query belongs to a different program")
  }
  let plan = query.plan
  statement_new(
    self,
    plan.parameters,
    plan.names,
    data_readonly(plan.statement),
    params => {
      execute_data_statement(
        self.database.store,
        plan.statement,
        params,
        prepared_selection=query.selection,
        prepared_update=query.update,
      )
    },
    tracks_changes=!data_readonly(plan.statement),
  )
}
