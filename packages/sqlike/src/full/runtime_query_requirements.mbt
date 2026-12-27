///|
/// Shared typed-IR facts for build-time inference and load-time validation.
/// These helpers must not depend on the SQL or SQL JSON parsers.
fn runtime_selection_parts(select : Selection) -> Array[String] {
  let parts : Array[String] = []
  if !select.sources.is_empty() {
    parts.push("source")
  }
  if !select.orders.is_empty() {
    parts.push("orderBy")
  }
  if select.distinct {
    parts.push("distinct")
  }
  if !(select.limit is Literal(Integer(-1L))) ||
    !(select.offset is Literal(Integer(0L))) {
    parts.push("limitOffset")
  }
  if !select.groups.is_empty() {
    parts.push("groupBy")
  }
  if select.projections.any(p => extremum_aggregate(p.expression)) ||
    extremum_aggregate(select.having) ||
    select.orders.any(o => extremum_aggregate(o.expression)) {
    parts.push("aggregateRepresentative")
  }
  if select.sources.any(s => s.on is Call("$json-table", _)) {
    parts.push("jsonSubtype")
  }
  if !select.ctes.is_empty() {
    parts.push("cte")
    if select.ctes.any(p => recursive_cte(select, p.0, p.1)) {
      parts.push("recursiveCte")
    }
  }
  if select.compound is Some(_) {
    parts.push("compound")
  }
  if runtime_selection_result_names(select) {
    parts.push("resultNames")
  }
  if select.sources.length() > 1 ||
    select.sources.any(s => {
      s.left ||
      s.right == Some(true) ||
      s.natural == Some(true) ||
      !s.using_columns.unwrap_or([]).is_empty() ||
      !(s.on is Literal(Integer(1L)))
    }) {
    parts.push("join")
  }
  parts
}

///|
/// `resolve_result_names` rewrites the SELECT: its GROUP BY numbers a result
/// column, or ON, WHERE, HAVING or GROUP BY names one of its AS names outside
/// a subquery. Lifting AS names into subqueries leaves these clauses as they
/// are outside subqueries, so the original SELECT decides.
fn runtime_selection_result_names(select : Selection) -> Bool {
  if select.groups.iter().any(g => order_integer(skip_collations(g)) is Some(_)) {
    return true
  }
  let aliases = result_aliases(select)
  !aliases.is_empty() &&
  (
    select.sources.iter().any(s => names_alias(s.on, aliases)) ||
    names_alias(select.predicate, aliases) ||
    names_alias(select.having, aliases) ||
    select.groups.iter().any(g => names_alias(g, aliases))
  )
}

///|
/// The table has an index but the rowid's (a WITHOUT ROWID PRIMARY KEY, a
/// UNIQUE or other PRIMARY KEY constraint), whose order a scan may read.
fn runtime_table_index_order(table : Table) -> Bool {
  table.without_rowid ||
  table.unique_keys.any(key => {
    key.length() != 1 || key[0] != integer_primary(table)
  })
}

///|
/// Parts an INSERT needs beyond its statement kind: `insertSelect` for one
/// whose rows come from a SELECT, `upsert` for one with an ON CONFLICT clause.
fn runtime_insertion_parts(insertion : Insertion) -> Array[String] {
  let parts : Array[String] = []
  if insertion.selection is Some(_) {
    parts.push("insertSelect")
  }
  if insertion.conflict == "update" ||
    insertion.conflict == "nothing" ||
    !insertion.target.is_empty() {
    parts.push("upsert")
  }
  parts
}

///|
fn runtime_json_may_have_subtype(expr : Expr) -> Bool {
  match expr {
    Call("$filter", [input, _])
    | Call("$aggregate-order", [input, ..])
    | Call("$distinct", [input]) => runtime_json_may_have_subtype(input)
    Call("$outer", [_, _, e]) if CAP_EXPRESSION_SUBQUERY =>
      runtime_json_may_have_subtype(e)
    Call("coalesce", args)
    | Call("ifnull", args)
    | Call("iif", args)
    | Call("if", args)
    | Call("nullif", args)
    | Call("likely", args)
    | Call("unlikely", args)
    | Call("likelihood", args)
    | Call("min", args)
    | Call("max", args) => args.any(runtime_json_may_have_subtype)
    Call(name, _) =>
      [
        "json", "json_quote", "json_array", "json_object", "json_extract", "json_set",
        "json_insert", "json_replace", "json_remove", "json_patch", "->", "json_group_array",
        "json_group_object",
      ].contains(name)
    Collate(e, _) | Unary("+", e) | Cast(e, "text") =>
      runtime_json_may_have_subtype(e)
    Case(_, arms, other) =>
      arms.any(p => runtime_json_may_have_subtype(p.1)) ||
      runtime_json_may_have_subtype(other)
    ScalarSelect(select) => runtime_json_selection_subtype(select)
    _ => false
  }
}

///|
fn runtime_json_selection_subtype(select : Selection) -> Bool {
  select.sources.any(s => s.on is Call("$json-table", _)) ||
  select.projections.any(p => runtime_json_may_have_subtype(p.expression)) ||
  select.compound.unwrap_or([]).any(p => runtime_json_selection_subtype(p.1))
}

///|
fn runtime_json_unsupported_subtype(expr : Expr) -> Bool {
  match expr {
    ScalarSelect(select) => runtime_json_selection_subtype(select)
    Collate(e, _) | Unary("+", e) | Cast(e, "text") =>
      runtime_json_unsupported_subtype(e)
    Call("min", args) | Call("max", args) =>
      args.any(runtime_json_may_have_subtype)
    // A copy of an AS name holds what the result column does.
    Call("$outer", [_, _, e]) if CAP_EXPRESSION_SUBQUERY =>
      runtime_json_unsupported_subtype(e)
    Call("coalesce", args)
    | Call("ifnull", args)
    | Call("iif", args)
    | Call("if", args)
    | Call("nullif", args)
    | Call("likely", args)
    | Call("unlikely", args)
    | Call("likelihood", args) => args.any(runtime_json_unsupported_subtype)
    Case(_, arms, other) =>
      arms.any(p => runtime_json_unsupported_subtype(p.1)) ||
      runtime_json_unsupported_subtype(other)
    _ => false
  }
}

///|
/// Only JSON VALUE positions propagate subtype. Labels and raw JSON inputs do not.
fn runtime_json_values(name : String, args : Array[Expr]) -> Array[Expr] {
  match name {
    "json_array" | "json_quote" => args
    "json_object" | "json_set" | "json_insert" | "json_replace" => {
      let values = []
      let start = if name == "json_object" { 1 } else { 2 }
      for i = start; i < args.length(); i = i + 2 {
        values.push(args[i])
      }
      values
    }
    "json_group_array" =>
      args.map(e => {
        let input = filter_input(e)
        match input {
          Call("$distinct", [inner]) => inner
          Call("$aggregate-order", [inner, ..]) =>
            match inner {
              Call("$distinct", [value]) => value
              _ => inner
            }
          _ => input
        }
      })
    "json_group_object" => if args.length() == 2 { [args[1]] } else { [] }
    _ => []
  }
}

///|
fn runtime_json_value_subtype(name : String, args : Array[Expr]) -> Bool {
  runtime_json_values(name, args).any(runtime_json_may_have_subtype)
}

///|
fn validate_runtime_json_values(
  name : String,
  args : Array[Expr],
) -> Unit raise SqlError {
  if FEATURE_SQL_JSON {
    let values = runtime_json_values(name, args)
    guard !values.any(runtime_json_unsupported_subtype) else {
      fail(
        "unsupported JSON subtype propagation through scalar subquery or extrema",
      )
    }
    if values.any(runtime_json_may_have_subtype) {
      validate_runtime_query_part("jsonSubtype")
    }
  }
}

///|
/// The table counts its rowids in `sqlite_sequence` (an AUTOINCREMENT table, or
/// `sqlite_sequence` itself), which only `autoincrement` runtimes keep.
fn runtime_table_autoincrement(table : Table) -> Bool {
  table.autoincrement || identifier(table.name) == "sqlite_sequence"
}

///|
/// Parts a table needs: `indexOrder`, `autoincrement`, and `check` for one
/// with CHECK constraints.
fn runtime_table_parts(table : Table) -> Array[String] {
  let parts : Array[String] = []
  if runtime_table_index_order(table) {
    parts.push("indexOrder")
  }
  if runtime_table_autoincrement(table) {
    parts.push("autoincrement")
  }
  if !table.checks.is_empty() {
    parts.push("check")
  }
  parts
}
