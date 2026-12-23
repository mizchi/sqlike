///|
/// Derived fixed-schema metadata only. Bindings, joined rows and SET values are
/// owned by each execution, never retained by an AOT/SQL prepared statement.
priv struct PreparedUpdateFromPlan {
  source : Selection
  target_layout : Environment
  source_layout : Environment
  setters : Array[UpdateFromSetter]
  lookup : UpdateFromLookup?
  slots : UpdateFromSlots?
  hash : UpdateFromHash?
  in_lists : Array[PreparedInList]
}

///|
/// `target` locates the source row of a rowid lookup; a materialized source
/// has none and reads each candidate's values by position.
priv struct UpdateFromSlots {
  layout : Environment
  columns : Array[BoundRowSlot]
  target : BoundExpression?
  predicate : BoundExpression
  setters : Array[BoundExpression]
}

///|
/// A `target = source` column conjunct of a WHERE that cannot raise. Each side
/// gets the affinity and the collation of that comparison, so equal keys are
/// exactly the pairs whose `=` is true. Every candidate still tests the WHERE.
priv struct UpdateFromHash {
  target : BoundExpression
  source : Int32
  target_affinity : String
  source_affinity : String
  collation : String
}

///|
priv struct UpdateFromSetter {
  target_column : Int32
  target_affinity : String
  expression : Expr
}

///|
priv struct UpdateFromLookup {
  table_slot : Int32
  qualifier : String
  target : Expr
}

///|
/// The matched row keeps its original key: stored rows are replaced, never
/// changed in place, so it also locates the row again after a trigger.
priv struct PendingFromUpdate {
  row : StoredRow
  assignments : Array[Value]
}

///|
/// UPDATE ... FROM: a `$update-from` marker with sources, behind any WITH.
fn update_from_expression(e : Expr) -> Bool {
  let (_, inner) = update_with_parts(e)
  inner is Call("$update-from", [_, ScalarSelect(source)]) &&
  !source.sources.is_empty()
}

///|
/// The alias of an ordinary UPDATE target ("" when it has none) and its WHERE.
/// `UPDATE t AS a` without FROM keeps the ordinary plan and its per-row SET.
fn update_target(e : Expr) -> (String, Expr) raise SqlError {
  let (_, inner) = update_with_parts(e)
  if FEATURE_UPDATE_FROM && inner is Call("$update-from", args) {
    guard args is [Literal(Text(target_alias)), ScalarSelect(source)] &&
      target_alias != "" &&
      source.sources.is_empty() &&
      source.ctes.is_empty() &&
      source.projections.is_empty() &&
      source.compound is None else {
      fail("invalid UPDATE alias metadata")
    }
    return (target_alias, source.predicate)
  }
  ("", inner)
}

///|
fn prepare_update_from(
  store : Store,
  table : Table,
  layout : Environment,
  setters : Array[(String, Expr)],
  predicate : Expr,
  returning : Array[Projection],
  parameters : Int32,
) -> (PreparedUpdatePlan, Array[String]) raise SqlError {
  guard FEATURE_UPDATE_FROM else { fail("feature disabled: updateFrom") }
  guard store.triggers.active.is_empty() else {
    fail("unsupported UPDATE FROM in trigger body")
  }
  // A statement WITH may give the FROM its CTEs, RECURSIVE and column names.
  guard predicate
    is Call("$update-from", [Literal(Text(qualifier)), ScalarSelect(source)]) &&
    qualifier != "" &&
    !source.sources.is_empty() &&
    source.projections.is_empty() &&
    source.groups.is_empty() &&
    source.having is Literal(Integer(1L)) &&
    source.orders.is_empty() &&
    source.limit is Literal(Integer(-1L)) &&
    source.offset is Literal(Integer(0L)) &&
    !source.distinct &&
    source.compound is None else {
    fail("invalid UPDATE FROM metadata")
  }
  let scopes : Map[String, Bool] = Map([(identifier(qualifier), true)])
  for i, s in source.sources {
    let name = identifier(s.qualifier)
    guard !scopes.contains(name) else {
      fail("unsupported UPDATE FROM duplicate target/source alias")
    }
    scopes[name] = true
    if i == 0 {
      let condition = if FEATURE_JSON_TABLE && json_table_source(s) {
        let (_, _, _, condition) = json_table_parts(s)
        condition
      } else {
        s.on
      }
      guard !s.left &&
        s.right != Some(true) &&
        s.natural != Some(true) &&
        s.using_columns is None &&
        condition is Literal(Integer(1L)) else {
        fail("invalid leading UPDATE FROM source")
      }
    }
  }
  let params : Array[Value] = Array::make(parameters, Null)
  let source_layout = selection_template(
    source,
    evaluation(store, params, []),
    source_only=true,
  )
  let target_layout = layout.map(b => { ..b, qualifier, })
  let joined = evaluation(store, params, target_layout + source_layout)
  prepare_expression(source.predicate, joined, false, false)
  // SQLite reads UPDATE FROM through a SELECT of every assignment, so all of
  // them are evaluated and the last one to a column is written.
  let resolved = setters.map(p => {
    let column = writable_column(table, p.0)
    prepare_expression(p.1, joined, false, false)
    {
      target_column: column,
      target_affinity: column_affinity(table, table.columns[column]),
      expression: p.1,
    }
  })
  for p in returning {
    guard !(p.expression is Star(q) && q != "") else {
      fail("RETURNING may not use TABLE.* wildcards")
    }
  }
  let target_context = evaluation(store, params, layout)
  prepare_returning(returning, target_context)
  let result = bind_projection(returning, target_context)
  let lookup = update_from_lookup(
    store,
    source,
    target_layout,
    source_layout,
    source.predicate,
  )
  // A materialized source is read by position only when no merged USING /
  // NATURAL column needs the generic resolver; rows are checked again at run.
  let slots = if OPT_UPDATE_FROM_LOOKUP &&
    (lookup is Some(_) || !source_layout.any(b => b.join_column is Some(_))) {
    Some(
      prepare_update_from_slots(
        lookup,
        store,
        params,
        target_layout,
        source_layout,
        source.predicate,
        setters,
      ),
    )
  } else {
    None
  }
  let hash = if OPT_UPDATE_FROM_LOOKUP && lookup is None {
    update_from_hash(
      source.predicate,
      evaluation(store, params, target_layout),
      source_layout,
      joined,
    )
  } else {
    None
  }
  let in_lists = statement_in_lists(
    [source.predicate] + setters.map(p => p.1),
    joined,
  )
  let returning_in_lists = statement_in_lists(
    returning.map(p => p.expression),
    target_context,
  )
  let plan = {
    table_slot: prepared_table_slot(store, table),
    layout,
    alias_layout: layout,
    columns: setters.map(p => p.0),
    setters: [],
    integer_primary: integer_primary(table),
    predicate: BoundLiteral(Integer(1L)),
    access: BoundScan,
    returning: result,
    in_lists: returning_in_lists,
    from_plan: Some({
      source,
      target_layout,
      source_layout,
      setters: resolved,
      lookup,
      slots,
      hash,
      in_lists,
    }),
    filter: None,
    body: None,
  }
  (plan, result.output.map(b => b.name))
}

///|
/// A source physical rowid/IPK equality is unique and can use the existing ordered
/// rowid cache. Other joins retain a bounded snapshot scan and full predicate.
fn update_from_lookup(
  store : Store,
  source : Selection,
  target_layout : Environment,
  source_layout : Environment,
  predicate : Expr,
) -> UpdateFromLookup? raise SqlError {
  guard OPT_UPDATE_FROM_LOOKUP &&
    source.ctes.is_empty() &&
    source.sources.length() == 1 else {
    return None
  }
  let s = source.sources[0]
  let slot = store.tables.search_by(t => {
    matches_identifier(t.name, identifier(s.name))
  })
  guard slot is Some(slot) && !store.tables[slot].without_rowid else {
    return None
  }
  let table = store.tables[slot]
  if predicate is Binary("and", a, b) {
    if update_from_lookup(store, source, target_layout, source_layout, a)
      is Some(lookup) {
      return Some(lookup)
    }
    return update_from_lookup(store, source, target_layout, source_layout, b)
  }
  guard predicate is Binary(op, left, right) && (op == "=" || op == "==") else {
    return None
  }
  for (rhs, target) in [(left, right), (right, left)] {
    guard rhs is Column(rq, rn) && target is Column(tq, tn) else { continue }
    guard find_binding(source_layout, rq, rn) is Some(_) &&
      find_binding(target_layout, tq, tn) is Some(_) else {
      continue
    }
    guard index_column(table, rhs, s.qualifier) is Some(column) &&
      (
        column == -1 ||
        (integer_primary(table) >= 0 && column == integer_primary(table))
      ) else {
      continue
    }
    return Some({ table_slot: slot, qualifier: s.qualifier, target, })
  }
  None
}

///|
fn update_from_source_rows(
  store : Store,
  params : Array[Value],
  lookup : UpdateFromLookup,
  rows : IndexRows,
  target : Environment,
) -> Array[Environment] raise SqlError {
  guard bound_rowid(evaluate(lookup.target, evaluation(store, params, target)))
    is Some(id) else {
    return []
  }
  match update_from_source_row(rows, id) {
    Some(row) =>
      [row_environment(store.tables[lookup.table_slot], row, lookup.qualifier)]
    None => []
  }
}

///|
fn update_from_source_row(rows : IndexRows, id : Int64) -> StoredRow? {
  // The rowid order cache compares bare int64 ids; no Value is built per probe.
  let at = rows.bound(row => row.id < id)
  guard at < rows.length() && rows[at].id == id else { return None }
  Some(rows[at])
}

///|
fn execute_update_from(
  store : Store,
  plan : PreparedUpdatePlan,
  params : Array[Value],
  returning : Array[Projection],
  with_clause : Selection?,
) -> Array[Environment] raise SqlError {
  guard FEATURE_UPDATE_FROM && plan.from_plan is Some(from) else {
    fail("invalid UPDATE FROM plan")
  }
  guard store.triggers.active.is_empty() else {
    fail("unsupported UPDATE FROM in trigger body")
  }
  let table = store.tables[plan.table_slot]
  let write = update_write(store, table, plan.columns)
  prepare_program_once(
    store,
    "u\u{0}\{table.name}\u{0}" + plan.columns.join("\u{0}"),
    () => {
      prepare_foreign_write(store, table, write)
      prepare_write_program(store, table, write, plan.columns, [])
    },
  )
  let with_triggers = store.objects.any(o => {
    o.kind == "trigger" && matches_identifier(o.table, identifier(table.name))
  })
  // Only a trigger or a foreign key action can change or delete a matched row
  // before its own write; SQLite then reads it again by its original key.
  let rereads = with_triggers || foreign_actions_possible(store, table, true)
  store.changes = 0
  let budget = in_cache_budget()
  let in_lists = in_list_frames(from.in_lists, budget~)
  let returning_in_lists = in_list_frames(plan.in_lists, budget~)
  let context = { ..evaluation(store, params, []), in_lists, }
  let lookup_rows = match from.lookup {
    Some(lookup) =>
      Some(ordered_rowid_rows(store, store.tables[lookup.table_slot]))
    None => None
  }
  // SQLite joins the FROM items into one SELECT with the SET and RETURNING
  // expressions, whose subqueries that name no outer column run once.
  if CAP_FUNCTION_RANDOM {
    let setters = from.setters.map(s => s.expression)
    if selection_random(store, from.source, 0) {
      check_random_selection(
        store,
        from.source,
        [],
        0,
        extra=setters + returning.map(p => p.expression),
      )
      if CAP_EXPRESSION_SUBQUERY {
        let frames = store.triggers.frames
        store.triggers.frames = {
          ..frames,
          onces: frames.onces + random_select_frames(store, params, from.source),
        }
      }
    }
    // Every assignment is computed before the first write. Its subqueries
    // resolve names against the joined target and FROM row.
    if setters.any(e => expression_random(store, e, 0)) {
      let frames = store.triggers.frames
      let once = data_statement_frames(
        store,
        params,
        from.target_layout + from.source_layout,
        setters,
        [],
        table.name,
        budget,
        before_writes=setters.length(),
        statement_with=with_clause,
      )
      store.triggers.frames = { ..frames, onces: frames.onces + once.onces, }
    }
  }
  let sources = if lookup_rows is None {
    select_relation_in(from.source, context, false, source_only=true).rows
  } else {
    []
  }
  // Position reads and keys use the prepared source layout. Rows whose merged,
  // JSON or per-row affinity metadata differ from it use the generic resolver.
  let uniform = OPT_UPDATE_FROM_LOOKUP &&
    lookup_rows is None &&
    update_from_uniform(from.source_layout, sources)
  let slot_rows = match from.slots {
    Some(_) if uniform => Some(sources.map(row => update_from_values(row)))
    _ => None
  }
  // Kept non-optional: an Option whose only Some is behind a disabled
  // optimizer flag crashes the wasm-gc linker (moonc 0.10.21).
  let hashed = uniform && store.encoding.unwrap_or(1) == 1
  let integers : Map[Int64, Array[Int32]] = Map([])
  let keys : Map[String, Array[Int32]] = Map([])
  if from.hash is Some(hash) && hashed {
    update_from_buckets(hash, sources, integers, keys)
  }
  let targets = scan_rows(store, table)
  let pending : Array[PendingFromUpdate] = []
  let mut visits = 0
  for previous in targets {
    let target_input : BoundInput = {
      store,
      params,
      row: previous,
      layout: from.target_layout,
      context: None,
      in_lists,
      joined: None,
    }
    if OPT_UPDATE_FROM_LOOKUP &&
      from.slots is Some(slots) &&
      slots.target is Some(target) &&
      lookup_rows is Some(source_rows) {
      let id = bound_rowid(evaluate_bound(target, target_input))
      if id is Some(id) {
        if update_from_source_row(source_rows, id) is Some(source) {
          let input : BoundInput = {
            store,
            params,
            row: previous,
            layout: slots.layout,
            context: None,
            in_lists,
            joined: Some({ source, slots: slots.columns, }),
          }
          if bound_where_holds(slots.predicate, input) {
            pending.push({
              row: previous,
              assignments: slots.setters.map(e => evaluate_bound(e, input)),
            })
          }
        }
      }
      continue
    }
    if OPT_UPDATE_FROM_LOOKUP &&
      from.slots is Some(slots) &&
      slot_rows is Some(slot_rows) {
      let candidates = match from.hash {
        Some(hash) if hashed =>
          Some(update_from_candidates(hash, integers, keys, target_input))
        _ => None
      }
      let count = match candidates {
        Some(candidates) => candidates.length()
        None => slot_rows.length()
      }
      let mut matched : BoundInput? = None
      for c in 0..<count {
        visits += 1
        guard visits <= 1000000 else { fail("UPDATE FROM join resource limit") }
        let source = match candidates {
          Some(candidates) => slot_rows[candidates[c]]
          None => slot_rows[c]
        }
        let input : BoundInput = {
          store,
          params,
          row: previous,
          layout: slots.layout,
          context: None,
          in_lists,
          joined: Some({ source, slots: slots.columns, }),
        }
        if !bound_where_holds(slots.predicate, input) {
          continue
        }
        guard matched is None else {
          fail("unsupported UPDATE FROM: multiple source rows match target row")
        }
        matched = Some(input)
      }
      if matched is Some(input) {
        pending.push({
          row: previous,
          assignments: slots.setters.map(e => evaluate_bound(e, input)),
        })
      }
      continue
    }
    let target = row_environment_from(from.target_layout, previous)
    let source_rows = match (from.lookup, lookup_rows) {
      (Some(lookup), Some(rows)) =>
        update_from_source_rows(store, params, lookup, rows, target)
      _ => sources
    }
    let mut matched : Environment? = None
    for row in source_rows {
      visits += 1
      guard visits <= 1000000 else { fail("UPDATE FROM join resource limit") }
      let joined = target + row
      if !where_holds(from.source.predicate, { ..context, row: joined, }) {
        continue
      }
      guard matched is None else {
        fail("unsupported UPDATE FROM: multiple source rows match target row")
      }
      matched = Some(joined)
    }
    if matched is Some(row) {
      pending.push({
        row: previous,
        assignments: from.setters.map(s => {
          evaluate(s.expression, { ..context, row, })
        }),
      })
    }
  }
  let output : Array[Environment] = []
  // Assignments above were computed before any write; RETURNING subqueries
  // that do not read the target run once, at first use.
  if CAP_EXPRESSION_SUBQUERY {
    store.triggers.frames = data_statement_frames(
      store,
      params,
      plan.layout,
      [],
      returning.map(p => p.expression),
      table.name,
      budget,
      statement_with=with_clause,
    )
  }
  for update in pending {
    // SQLite's temporary update table is keyed by the original physical key.
    // WITHOUT ROWID keys may move or be deleted/reinserted by an earlier trigger.
    let current = if rereads {
      reread_target_row(store, table, update.row)
    } else {
      Some(update.row)
    }
    guard current is Some(previous) else { continue }
    let values = previous.values.copy()
    for i, setter in from.setters {
      values[setter.target_column] = apply_affinity(
        update.assignments[i],
        setter.target_affinity,
      )
    }
    let next = finish_updated_row(previous, values, plan.integer_primary)
    if apply_update_row(
        store,
        table,
        previous,
        next,
        plan.columns,
        params,
        returning,
        plan.layout,
        Some(plan.returning),
        with_triggers,
        in_lists=returning_in_lists,
      )
      is Some(row) {
      output.push(row)
    }
  }
  output
}

///|
/// The relation is materialized before the first write, so its values are
/// read by position through the same slot IR as the rowid lookup.
fn update_from_values(row : Environment) -> StoredRow {
  { id: 0L, values: row.map(b => b.value), }
}

///|
fn update_from_uniform(layout : Environment, rows : Array[Environment]) -> Bool {
  for row in rows {
    guard row.length() == layout.length() else { return false }
    for i, b in row {
      let t = layout[i]
      guard b.name == t.name &&
        b.qualifier == t.qualifier &&
        b.affinity == t.affinity &&
        b.collation == t.collation &&
        b.hidden == t.hidden &&
        b.readable &&
        b.join_column is None &&
        b.json_value == 0 &&
        t.json_value == 0 else {
        return false
      }
    }
  }
  true
}

///|
fn update_from_buckets(
  hash : UpdateFromHash,
  sources : Array[Environment],
  integers : Map[Int64, Array[Int32]],
  keys : Map[String, Array[Int32]],
) -> Unit {
  for j, row in sources {
    let value = apply_affinity(row[hash.source].value, hash.source_affinity)
    match in_list_integer_key(value) {
      Some(n) =>
        match integers.get(n) {
          Some(bucket) => bucket.push(j)
          None => integers[n] = [j]
        }
      None =>
        if primary_part_key(value, "", hash.collation) is Some(key) {
          let key = key.stringify()
          match keys.get(key) {
            Some(bucket) => bucket.push(j)
            None => keys[key] = [j]
          }
        }
    }
  }
}

///|
fn update_from_candidates(
  hash : UpdateFromHash,
  integers : Map[Int64, Array[Int32]],
  keys : Map[String, Array[Int32]],
  target : BoundInput,
) -> Array[Int32] raise SqlError {
  let value = apply_affinity(
    evaluate_bound(hash.target, target),
    hash.target_affinity,
  )
  let found = match in_list_integer_key(value) {
    Some(n) => integers.get(n)
    None =>
      match primary_part_key(value, "", hash.collation) {
        Some(key) => keys.get(key.stringify())
        None => None
      }
  }
  found.unwrap_or([])
}

///|
/// Find a hashable conjunct. The whole WHERE must be free of operations that
/// can raise, because pairs outside the bucket are no longer evaluated.
fn update_from_hash(
  predicate : Expr,
  target : Evaluation,
  source_layout : Environment,
  joined : Evaluation,
) -> UpdateFromHash? raise SqlError {
  guard update_from_pure(predicate) else { return None }
  update_from_hash_conjunct(predicate, target, source_layout, joined)
}

///|
/// The first conjunct of a pure WHERE that `update_from_hash` can hash.
fn update_from_hash_conjunct(
  conjunct : Expr,
  target : Evaluation,
  source_layout : Environment,
  joined : Evaluation,
) -> UpdateFromHash? raise SqlError {
  if conjunct is Binary("and", a, b) {
    if update_from_hash_conjunct(a, target, source_layout, joined) is Some(hash) {
      return Some(hash)
    }
    return update_from_hash_conjunct(b, target, source_layout, joined)
  }
  guard conjunct is Binary(op, left, right) && (op == "=" || op == "==") else {
    return None
  }
  for (target_side, source_side) in [(left, right), (right, left)] {
    guard update_from_column(target_side) is Some((tq, tn)) &&
      update_from_column(source_side) is Some((sq, sn)) &&
      find_binding(target.row, tq, tn) is Some(_) &&
      find_binding(source_layout, tq, tn) is None &&
      find_binding(source_layout, sq, sn) is Some(found) &&
      find_binding(target.row, sq, sn) is None &&
      found.join_column is None else {
      continue
    }
    let mut source = -1
    for i, b in source_layout {
      if b.name == found.name && b.qualifier == found.qualifier {
        source = i
        break
      }
    }
    guard source >= 0 else { continue }
    let collation = comparison_collation(left, right, joined)
    guard ["binary", "nocase", "rtrim"].contains(collation) else { continue }
    let target_affinity = expression_affinity(target_side, joined)
    let source_affinity = expression_affinity(source_side, joined)
    return Some({
      target: bind_expression(target_side, target),
      source,
      target_affinity: comparison_side_affinity(
        target_affinity, source_affinity,
      ),
      source_affinity: comparison_side_affinity(
        source_affinity, target_affinity,
      ),
      collation,
    })
  }
  None
}

///|
fn update_from_column(e : Expr) -> (String, String)? {
  match e {
    Column(q, n) => Some((q, n))
    Collate(e, _) => update_from_column(e)
    _ => None
  }
}

///|
/// The operand conversion `compare_nonnull` applies before comparing.
fn comparison_side_affinity(own : String, other : String) -> String {
  let numbers = ["integer", "numeric", "real"]
  if numbers.contains(other) && !numbers.contains(own) {
    "numeric"
  } else if other == "text" && own == "" {
    "text"
  } else {
    ""
  }
}

///|
/// Expressions whose evaluation cannot raise in a UTF-8 database once the
/// statement prepared: columns, bindings and operators without text decoding.
fn update_from_pure(e : Expr) -> Bool {
  match e {
    Literal(_) | TruthLiteral(_) | Parameter(_) | Column(_, _) => true
    Collate(e, _) | Unary(_, e) => update_from_pure(e)
    Binary(op, a, b) =>
      [
        "and", "or", "+", "-", "*", "/", "%", "<<", ">>", "&", "|", "=", "==", "<>",
        "!=", "<", ">", "<=", ">=", "is", "is not",
      ].contains(op) &&
      update_from_pure(a) &&
      update_from_pure(b)
    Between(e, low, high) =>
      update_from_pure(e) && update_from_pure(low) && update_from_pure(high)
    Case(base, arms, otherwise) =>
      base.map(update_from_pure).unwrap_or(true) &&
      arms.all(arm => update_from_pure(arm.0) && update_from_pure(arm.1)) &&
      update_from_pure(otherwise)
    _ => false
  }
}

///|
fn prepare_update_from_slots(
  lookup : UpdateFromLookup?,
  store : Store,
  params : Array[Value],
  target_layout : Environment,
  source_layout : Environment,
  predicate : Expr,
  setters : Array[(String, Expr)],
) -> UpdateFromSlots raise SqlError {
  let columns = target_layout.mapi((i, b) => {
      if b.hidden {
        TargetRowid
      } else {
        TargetSlot(i)
      }
    }) +
    source_layout.mapi((i, b) => {
      if b.hidden && lookup is Some(_) {
        SourceRowid
      } else {
        SourceSlot(i)
      }
    })
  let layout = (target_layout + source_layout).map(b => { ..b, hidden: false, })
  let context = evaluation(store, params, layout)
  {
    layout,
    columns,
    target: match lookup {
      Some(lookup) =>
        Some(
          bind_expression(
            lookup.target,
            evaluation(store, params, target_layout),
          ),
        )
      None => None
    },
    predicate: bind_expression(predicate, context),
    setters: setters.map(p => bind_expression(p.1, context)),
  }
}
