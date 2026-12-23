///|
fn cte_names(
  owner : Selection,
  name : String,
  relation : Relation,
) -> Relation raise SqlError {
  if name.has_prefix("\u{0}derived:") {
    let seen : Map[String, Bool] = Map([])
    for binding in relation.template {
      let column = identifier(binding.name)
      guard !seen.contains(column) else {
        fail("unsupported derived-table duplicate column names")
      }
      seen[column] = true
    }
  }
  if owner.cte_names is Some(names) {
    for (n, columns) in names {
      if identifier(n) != identifier(name) {
        continue
      }
      guard columns.length() == relation.template.length() else {
        fail("CTE column count mismatch")
      }
      return {
        template: relation.template.mapi((i, b) => {
          ..b,
          name: columns[i],
          display_name: columns[i],
        }),
        rows: relation.rows.map(row => {
          row.mapi((i, b) => {
            ..b,
            name: columns[i],
            display_name: columns[i],
          })
        }),
      }
    }
  }
  relation
}

///|
fn recursive_cte(owner : Selection, name : String, query : Selection) -> Bool {
  owner.recursive == Some(true) &&
  query.compound
  .map(arms => {
    arms.any(p => p.1.sources.any(s => identifier(s.name) == identifier(name)))
  })
  .unwrap_or(false)
}

///|
fn prepare_cte(
  owner : Selection,
  name : String,
  query : Selection,
  ctx : Evaluation,
) -> Relation raise SqlError {
  if CAP_QUERY_RECURSIVE_CTE && recursive_cte(owner, name, query) {
    let seed = {
      ..query,
      compound: None,
      orders: [],
      limit: Literal(Integer(-1L)),
      offset: Literal(Integer(0L)),
    }
    let relation = cte_names(owner, name, {
      template: selection_template(seed, { ..ctx, depth: ctx.depth + 1, }),
      rows: [],
    })
    set_cte(ctx.ctes, name, relation)
  }
  cte_names(owner, name, {
    template: selection_template(query, { ..ctx, depth: ctx.depth + 1, }),
    rows: [],
  })
}

///|
fn execute_cte(
  owner : Selection,
  name : String,
  query : Selection,
  ctx : Evaluation,
  scope~ : OrderJudge? = None,
) -> Relation raise SqlError {
  if !CAP_QUERY_RECURSIVE_CTE || !recursive_cte(owner, name, query) {
    return cte_names(
      owner,
      name,
      select_relation_in(query, { ..ctx, depth: ctx.depth + 1, }, false, scope~),
    )
  }
  execute_recursive_cte(owner, name, query, ctx)
}

///|
fn execute_recursive_cte(
  owner : Selection,
  name : String,
  query : Selection,
  ctx : Evaluation,
) -> Relation raise SqlError {
  guard query.compound is Some(all_arms) && query.orders.is_empty() else {
    fail("unsupported recursive CTE ordering")
  }
  // The trailing arms with the last operator that read the CTE run per row;
  // the arms before them belong to the seed, as in SQLite.
  let own = identifier(name)
  let op = all_arms[all_arms.length() - 1].0
  let mut start = all_arms.length()
  while start > 0 &&
        all_arms[start - 1].0 == op &&
        cte_from_references(all_arms[start - 1].1, own) > 0 {
    start -= 1
  }
  guard (op == "union" || op == "union all") && start < all_arms.length() else {
    fail("recursive CTE requires UNION")
  }
  let arms = all_arms[start:].to_array()
  let template = prepare_cte(owner, name, query, ctx).template
  // The body's own WITH is seen by the seed, the recursive arms, LIMIT and
  // OFFSET, as in a compound SELECT. LIMIT first, then OFFSET, binds only the
  // CTEs it reads, each after the ones that CTE reads, so that LIMIT 0 stops
  // before the others and the seed; the rest are bound before the seed, all
  // in declaration order. The recursive arms read the working row under the
  // CTE's own name even where that WITH binds the same name, as in SQLite.
  let ctes : Map[String, Relation] = Map(ctx.ctes.to_array())
  let body = { ..ctx, ctes, }
  let bound = Array::make(query.ctes.length(), false)
  fn bind_reads(names : Map[String, Bool]) -> Unit raise SqlError {
    for i, c in query.ctes {
      if bound[i] || !names.contains(identifier(c.0)) {
        continue
      }
      bound[i] = true
      let reads : Map[String, Bool] = Map([])
      selection_source_names(c.1, reads, shadow=true)
      bind_reads(reads)
      set_cte(ctes, c.0, statement_cte(query, c.0, c.1, body))
    }
  }

  fn bind(e : Expr) -> Unit raise SqlError {
    if query.ctes.is_empty() {
      return
    }
    let names : Map[String, Bool] = Map([])
    expression_source_names(e, names, shadow=true)
    bind_reads(names)
  }

  // SQLite computes LIMIT, then OFFSET, before the seed; LIMIT 0 stops there.
  bind(query.limit)
  let limit = apply_affinity(evaluate(query.limit, body), "integer")
  guard limit is Integer(count) else { fail("datatype mismatch: LIMIT/OFFSET") }
  if count == 0L {
    return { template, rows: [], }
  }
  bind(query.offset)
  let offset = apply_affinity(evaluate(query.offset, body), "integer")
  guard offset is Integer(skip) else { fail("datatype mismatch: LIMIT/OFFSET") }
  let every : Map[String, Bool] = Map([])
  for c in query.ctes {
    every[identifier(c.0)] = true
  }
  bind_reads(every)
  let core = {
    ..query,
    ctes: [],
    compound: if start == 0 {
      None
    } else {
      Some(all_arms[0:start].to_array())
    },
    orders: [],
    limit: Literal(Integer(-1L)),
    offset: Literal(Integer(0L)),
  }
  let seed = cte_names(
    owner,
    name,
    select_relation_in(core, body, false, arm=true),
  )
  let queue : Array[Environment] = []
  let result : Array[Environment] = []
  let distinct = op == "union"
  fn enqueue(row : Environment) -> Unit {
    if !distinct ||
      !queue.any(r => {
        r
        .mapi((i, b) => {
          compare_stored(
            ctx.store,
            b.value,
            row[i].value,
            template[i].collation,
          ) ==
          0
        })
        .all(v => v)
      }) {
      queue.push(row)
    }
  }
  for row in seed.rows {
    enqueue(row)
  }
  let mut cursor = 0
  while cursor < queue.length() {
    guard cursor < 100000 && queue.length() <= 100000 else {
      fail("recursive CTE resource limit")
    }
    if count >= 0L && result.length().to_int64() >= count {
      break
    }
    let row = queue[cursor]
    if cursor.to_int64() >= skip.max(0L) {
      result.push(row)
    }
    set_cte(ctes, name, { template, rows: [row], })
    for (_, arm) in arms {
      let next = cte_names(
        owner,
        name,
        select_relation_in(arm, body, false, arm=true),
      )
      for r in next.rows {
        enqueue(r)
      }
    }
    cursor += 1
  }
  { template, rows: result, }
}

///|
/// How many FROM items of `arm` itself name `own`.
fn cte_from_references(arm : Selection, own : String) -> Int32 {
  arm.sources.filter(s => identifier(s.name) == own).length()
}

///|
/// Whether `own` appears in `arm` outside its own FROM item names: in ON,
/// FROM subqueries, expressions, CTEs or later compound arms.
fn cte_named_beyond_from(arm : Selection, own : String) -> Bool {
  let names : Map[String, Bool] = Map([])
  selection_source_names({ ..arm, sources: [], }, names, shadow=true)
  for source in arm.sources {
    expression_source_names(source.on, names, shadow=true)
  }
  names.contains(own)
}

///|
/// SQLite's rules for a CTE body that names its own CTE, with or without the
/// RECURSIVE keyword. The recursive arms are the trailing compound arms that
/// share the last operator, which must be UNION or UNION ALL, and name the
/// CTE in their own FROM; the arms before them are the seed. Returns the index
/// of the first recursive arm in `body.compound`, or -1 when the body does not
/// name itself. Every other self reference fails with SQLite's message.
fn cte_recursion(body : Selection, name : String) -> Int32 raise SqlError {
  let own = identifier(name)
  let names : Map[String, Bool] = Map([])
  selection_source_names(body, names, shadow=true)
  if !names.contains(own) {
    return -1
  }
  let arms = body.compound.unwrap_or([])
  let mut start = arms.length()
  if !arms.is_empty() {
    let op = arms[arms.length() - 1].0
    if op == "union" || op == "union all" {
      let mut k = arms.length() - 1
      while k >= 0 && arms[k].0 == op {
        let count = cte_from_references(arms[k].1, own)
        if count == 0 {
          break
        }
        guard count == 1 else {
          fail("multiple references to recursive table: " + name)
        }
        start = k
        k -= 1
      }
    }
  }
  guard start < arms.length() else { fail("circular reference: " + name) }
  let seed : Map[String, Bool] = Map([])
  selection_source_names(
    {
      ..body,
      compound: if start == 0 {
        None
      } else {
        Some(arms[0:start].to_array())
      },
    },
    seed,
    shadow=true,
  )
  guard !seed.contains(own) else { fail("circular reference: " + name) }
  for k in start..<arms.length() {
    guard !cte_named_beyond_from(arms[k].1, own) else {
      fail("multiple recursive references: " + name)
    }
  }
  start
}

///|
/// SQLite resolves a CTE name anywhere in its WITH clause and only for the
/// CTEs the statement reaches. `select` holds the WITH CTEs first (`count` of
/// them) and then its FROM subqueries. Unreached CTEs are dropped, a cycle
/// among reached ones fails as SQLite reports it, and the reached CTEs are
/// ordered so each follows the ones it reads, keeping declaration order where
/// possible, as SQLike evaluates them in order. A recursive shape makes the
/// clause recursive even without the RECURSIVE keyword.
fn resolve_with_clause(
  select : Selection,
  count : Int32,
) -> Selection raise SqlError {
  if count == 0 {
    return select
  }
  let withs = select.ctes[0:count].to_array()
  let index : Map[String, Int32] = Map([])
  for i, c in withs {
    let name = identifier(c.0)
    guard !index.contains(name) else {
      fail("duplicate WITH table name: " + c.0)
    }
    index[name] = i
  }
  fn reads(names : Map[String, Bool], skip : Int32) -> Array[Int32] {
    let out : Array[Int32] = []
    for name, _ in names {
      if index.get(name) is Some(j) && j != skip {
        out.push(j)
      }
    }
    out
  }

  let body : Map[String, Bool] = Map([])
  selection_source_names(
    { ..select, ctes: select.ctes[count:].to_array(), },
    body,
    shadow=true,
  )
  let roots = reads(body, -1)
  let deps : Array[Array[Int32]?] = Array::make(count, None)
  let mut recursive = select.recursive == Some(true)
  // Depth-first from the body's references, as SQLite expands them: 0 not
  // reached, 1 open, 2 done. A CTE found open again is a circular reference.
  let state = Array::make(count, 0)
  fn visit(i : Int32) -> Unit raise SqlError {
    if state[i] == 2 {
      return
    }
    guard state[i] == 0 else { fail("circular reference: " + withs[i].0) }
    state[i] = 1
    if cte_recursion(withs[i].1, withs[i].0) >= 0 {
      recursive = true
    }
    let names : Map[String, Bool] = Map([])
    selection_source_names(withs[i].1, names, shadow=true)
    let edges = reads(names, i)
    deps[i] = Some(edges)
    for j in edges {
      visit(j)
    }
    state[i] = 2
  }

  for i in roots {
    visit(i)
  }
  // Declaration order, moving each reached CTE after the ones it reads.
  let placed = Array::make(count, false)
  let order : Array[Int32] = []
  fn place(i : Int32) -> Unit {
    if placed[i] {
      return
    }
    placed[i] = true
    for j in deps[i].unwrap_or([]) {
      place(j)
    }
    order.push(i)
  }

  for i in 0..<count {
    if state[i] == 2 {
      place(i)
    }
  }
  if order.length() == count &&
    order.mapi((position, i) => position == i).all(same => same) &&
    recursive == (select.recursive == Some(true)) {
    return select
  }
  let kept = order.map(i => identifier(withs[i].0))
  {
    ..select,
    ctes: order.map(i => withs[i]) + select.ctes[count:].to_array(),
    recursive: if recursive {
      Some(true)
    } else {
      None
    },
    cte_names: match
      select.cte_names.map(names => {
        names.filter(n => kept.contains(identifier(n.0)))
      }) {
      Some([]) => None
      other => other
    },
  }
}
