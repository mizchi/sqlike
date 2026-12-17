///|
/// A WITH clause in front of UPDATE. SQLite resolves a CTE where a FROM names
/// it: its columns see the scope of that FROM (the UPDATE's row included), and
/// it is evaluated again each time that SELECT is. Each SELECT of the statement
/// that names statement CTEs therefore gets them, with the statement CTEs their
/// bodies name, at the front of its own WITH. A CTE that nothing names is never
/// resolved or evaluated, as in SQLite. Bodies are shared, never rewritten.
priv struct StatementCtes {
  ctes : Array[(String, Selection)]
  index : Map[String, Int32]
  /// For each CTE, itself and the statement CTEs its body names, transitively.
  closure : Array[Array[Int32]]
  /// Position in a dependency order: a CTE comes after those it names.
  rank : Array[Int32]
  recursive : Array[Bool]
  names : Array[(String, Array[String])]
  /// What a nested WITH may not declare: the statement CTE names and every
  /// name their bodies read, so that a copied CTE resolves as written.
  reserved : Map[String, Bool]
  /// Subquery nodes already rewritten; one row-value SET shares its subquery.
  memo : Array[(Expr, Expr)]
}

///|
fn statement_ctes(w : ParsedWith) -> StatementCtes raise SqlError {
  let index : Map[String, Int32] = Map([])
  let reserved : Map[String, Bool] = Map([])
  for i, c in w.ctes {
    let name = identifier(c.0)
    guard !index.contains(name) else {
      fail("duplicate WITH table name: " + c.0)
    }
    index[name] = i
    reserved[name] = true
  }
  let deps : Array[Array[Int32]] = []
  let recursive : Array[Bool] = []
  for i, c in w.ctes {
    let names : Map[String, Bool] = Map([])
    selection_source_names(c.1, names)
    for name, _ in names {
      reserved[name] = true
    }
    let own = identifier(c.0)
    let shaped = recursive_cte({ ..c.1, recursive: Some(true), }, c.0, c.1)
    if names.contains(own) {
      // SQLite needs no RECURSIVE keyword for a compound that names itself in
      // the FROM of a later arm; any other self reference is an error.
      guard shaped && !recursive_reference_elsewhere(c.1, own) else {
        fail("circular reference: " + c.0)
      }
    }
    recursive.push(shaped)
    let edges : Array[Int32] = []
    for name, _ in names {
      if index.get(name) is Some(j) && j != i {
        edges.push(j)
      }
    }
    deps.push(edges)
  }
  // Depth-first order with cycle detection: 0 unvisited, 1 open, 2 done.
  let state = Array::make(w.ctes.length(), 0)
  let order : Array[Int32] = []
  fn visit(i : Int32) -> Unit raise SqlError {
    if state[i] == 2 {
      return
    }
    guard state[i] == 0 else { fail("circular reference: " + w.ctes[i].0) }
    state[i] = 1
    for j in deps[i] {
      visit(j)
    }
    state[i] = 2
    order.push(i)
  }

  for i in 0..<w.ctes.length() {
    visit(i)
  }
  let rank = Array::make(w.ctes.length(), 0)
  for position, i in order {
    rank[i] = position
  }
  let closure = w.ctes.mapi((i, _) => {
    let seen = Array::make(w.ctes.length(), false)
    let stack = [i]
    while stack.pop() is Some(j) {
      if !seen[j] {
        seen[j] = true
        for k in deps[j] {
          stack.push(k)
        }
      }
    }
    let members : Array[Int32] = []
    for j in 0..<w.ctes.length() {
      if seen[j] {
        members.push(j)
      }
    }
    members
  })
  {
    ctes: w.ctes,
    index,
    closure,
    rank,
    recursive,
    names: w.names,
    reserved,
    memo: [],
  }
}

///|
/// Whether a recursive CTE names itself anywhere but the FROM of a compound
/// arm after the first: SQLite rejects those references.
fn recursive_reference_elsewhere(body : Selection, own : String) -> Bool {
  let names : Map[String, Bool] = Map([])
  selection_source_names({ ..body, compound: None, }, names)
  for arm in body.compound.unwrap_or([]) {
    selection_source_names({ ..arm.1, sources: [], }, names)
    for source in arm.1.sources {
      expression_source_names(source.on, names)
    }
  }
  names.contains(own)
}

///|
/// Every name a FROM reads in `select`, through its CTEs, compound arms,
/// FROM subqueries and expression subqueries. Views are not followed.
fn selection_source_names(
  select : Selection,
  names : Map[String, Bool],
) -> Unit {
  for c in select.ctes {
    selection_source_names(c.1, names)
  }
  for source in select.sources {
    names[identifier(source.name)] = true
    expression_source_names(source.on, names)
  }
  for
    e in select.projections.map(p => p.expression) +
    [select.predicate] +
    select.groups +
    [select.having, select.limit, select.offset] +
    select.orders.map(o => o.expression) {
    expression_source_names(e, names)
  }
  for arm in select.compound.unwrap_or([]) {
    selection_source_names(arm.1, names)
  }
}

///|
fn expression_source_names(e : Expr, names : Map[String, Bool]) -> Unit {
  fn visit(x : Expr) {
    expression_source_names(x, names)
  }

  match e {
    InSelect(left, select) => {
      visit(left)
      selection_source_names(select, names)
    }
    ScalarSelect(select) | Exists(select) =>
      selection_source_names(select, names)
    Unary(_, a) | Cast(a, _) | Collate(a, _) => visit(a)
    Binary(_, a, b) => {
      visit(a)
      visit(b)
    }
    Call(_, args) =>
      for x in args {
        visit(x)
      }
    Between(a, b, c) => {
      visit(a)
      visit(b)
      visit(c)
    }
    Case(base, arms, other) => {
      if base is Some(x) {
        visit(x)
      }
      for arm in arms {
        visit(arm.0)
        visit(arm.1)
      }
      visit(other)
    }
    Window(_, args, partitions, orders, _) => {
      for x in args + partitions {
        visit(x)
      }
      for o in orders {
        visit(o.expression)
      }
    }
    RowNumber(orders) =>
      for o in orders {
        visit(o.expression)
      }
    _ => ()
  }
}

///|
fn StatementCtes::exprs(
  self : StatementCtes,
  items : Array[Expr],
) -> (Array[Expr], Bool) raise SqlError {
  let mut changed = false
  let result = items.map(x => {
    let y = self.expr(x)
    if !physical_equal(x, y) {
      changed = true
    }
    y
  })
  (result, changed)
}

///|
fn StatementCtes::orders(
  self : StatementCtes,
  items : Array[Ordering],
) -> (Array[Ordering], Bool) raise SqlError {
  let mut changed = false
  let result = items.map(o => {
    let e = self.expr(o.expression)
    if physical_equal(e, o.expression) {
      o
    } else {
      changed = true
      { ..o, expression: e, }
    }
  })
  (result, changed)
}

///|
/// The expression with statement CTEs given to each subquery that names them.
/// Unchanged nodes are returned as they are.
fn StatementCtes::expr(self : StatementCtes, e : Expr) -> Expr raise SqlError {
  match e {
    InSelect(_, _) | ScalarSelect(_) | Exists(_) => {
      for entry in self.memo {
        if physical_equal(entry.0, e) {
          return entry.1
        }
      }
      let result = match e {
        InSelect(left, select) => {
          let l = self.expr(left)
          let s = self.selection(select)
          if physical_equal(l, left) && physical_equal(s, select) {
            e
          } else {
            InSelect(l, s)
          }
        }
        ScalarSelect(select) => {
          let s = self.selection(select)
          if physical_equal(s, select) {
            e
          } else {
            ScalarSelect(s)
          }
        }
        Exists(select) => {
          let s = self.selection(select)
          if physical_equal(s, select) {
            e
          } else {
            Exists(s)
          }
        }
        _ => e
      }
      self.memo.push((e, result))
      result
    }
    Unary(op, a) => {
      let x = self.expr(a)
      if physical_equal(x, a) {
        e
      } else {
        Unary(op, x)
      }
    }
    Cast(a, name) => {
      let x = self.expr(a)
      if physical_equal(x, a) {
        e
      } else {
        Cast(x, name)
      }
    }
    Collate(a, name) => {
      let x = self.expr(a)
      if physical_equal(x, a) {
        e
      } else {
        Collate(x, name)
      }
    }
    Binary(op, a, b) => {
      let x = self.expr(a)
      let y = self.expr(b)
      if physical_equal(x, a) && physical_equal(y, b) {
        e
      } else {
        Binary(op, x, y)
      }
    }
    Call(name, args) => {
      let (items, changed) = self.exprs(args)
      if changed {
        Call(name, items)
      } else {
        e
      }
    }
    Between(a, b, c) => {
      let x = self.expr(a)
      let y = self.expr(b)
      let z = self.expr(c)
      if physical_equal(x, a) && physical_equal(y, b) && physical_equal(z, c) {
        e
      } else {
        Between(x, y, z)
      }
    }
    Case(base, arms, other) => {
      let mut changed = false
      let b = match base {
        Some(x) => {
          let y = self.expr(x)
          if !physical_equal(x, y) {
            changed = true
          }
          Some(y)
        }
        None => None
      }
      let pairs = arms.map(arm => {
        let w = self.expr(arm.0)
        let t = self.expr(arm.1)
        if !physical_equal(w, arm.0) || !physical_equal(t, arm.1) {
          changed = true
        }
        (w, t)
      })
      let o = self.expr(other)
      if changed || !physical_equal(o, other) {
        Case(b, pairs, o)
      } else {
        e
      }
    }
    Window(name, args, partitions, orders, frame) => {
      let (a, changed_args) = self.exprs(args)
      let (p, changed_partitions) = self.exprs(partitions)
      let (o, changed_orders) = self.orders(orders)
      if changed_args || changed_partitions || changed_orders {
        Window(name, a, p, o, frame)
      } else {
        e
      }
    }
    RowNumber(orders) => {
      let (o, changed) = self.orders(orders)
      if changed {
        RowNumber(o)
      } else {
        e
      }
    }
    _ => e
  }
}

///|
fn StatementCtes::selection(
  self : StatementCtes,
  select : Selection,
) -> Selection raise SqlError {
  for c in select.ctes {
    guard c.0.has_prefix("\u{0}") || !self.reserved.contains(identifier(c.0)) else {
      fail("unsupported WITH UPDATE: a nested WITH redefines " + c.0)
    }
  }
  let mut changed = false
  let ctes = select.ctes.map(c => {
    let body = self.selection(c.1)
    if !physical_equal(body, c.1) {
      changed = true
    }
    (c.0, body)
  })
  let projections = select.projections.map(p => {
    let e = self.expr(p.expression)
    if physical_equal(e, p.expression) {
      p
    } else {
      changed = true
      { ..p, expression: e, }
    }
  })
  let sources = select.sources.map(s => {
    let on = self.expr(s.on)
    if physical_equal(on, s.on) {
      s
    } else {
      changed = true
      { ..s, on, }
    }
  })
  let (clauses, changed_clauses) = self.exprs([
    select.predicate,
    select.having,
    select.limit,
    select.offset,
  ])
  let (groups, changed_groups) = self.exprs(select.groups)
  let (orders, changed_orders) = self.orders(select.orders)
  let compound = match select.compound {
    Some(arms) =>
      Some(
        arms.map(arm => {
          let body = self.selection(arm.1)
          if !physical_equal(body, arm.1) {
            changed = true
          }
          (arm.0, body)
        }),
      )
    None => None
  }
  let seen = Array::make(self.ctes.length(), false)
  for s in select.sources {
    if self.index.get(identifier(s.name)) is Some(i) {
      for j in self.closure[i] {
        seen[j] = true
      }
    }
  }
  let needed : Array[Int32] = []
  for i in 0..<self.ctes.length() {
    if seen[i] {
      needed.push(i)
    }
  }
  guard !needed.is_empty() ||
    changed ||
    changed_clauses ||
    changed_groups ||
    changed_orders else {
    return select
  }
  needed.sort_by((a, b) => self.rank[a].compare(self.rank[b]))
  let named : Array[(String, Array[String])] = []
  for i in needed {
    let name = identifier(self.ctes[i].0)
    for entry in self.names {
      if identifier(entry.0) == name {
        named.push(entry)
        break
      }
    }
  }
  let cte_names = match select.cte_names {
    Some(own) => named + own
    None => named
  }
  {
    ..select,
    ctes: needed.map(i => self.ctes[i]) + ctes,
    projections,
    sources,
    predicate: clauses[0],
    having: clauses[1],
    limit: clauses[2],
    offset: clauses[3],
    groups,
    orders,
    compound,
    recursive: if needed.any(i => self.recursive[i]) {
      Some(true)
    } else {
      select.recursive
    },
    cte_names: if cte_names.is_empty() {
      None
    } else {
      Some(cte_names)
    },
  }
}

///|
fn empty_selection() -> Selection {
  {
    ctes: [],
    projections: [],
    sources: [],
    predicate: yes(),
    groups: [],
    having: yes(),
    orders: [],
    limit: Literal(Integer(-1L)),
    offset: Literal(Integer(0L)),
    distinct: false,
    compound: None,
    recursive: None,
    cte_names: None,
  }
}

///|
/// The statement WITH of an UPDATE predicate, and the predicate without it.
fn update_with_parts(predicate : Expr) -> (Selection?, Expr) {
  match predicate {
    Call("$update-with", [ScalarSelect(with_clause), inner]) =>
      (Some(with_clause), inner)
    _ => (None, predicate)
  }
}

///|
/// The statement CTEs a SELECT inside `e` received, and the statement CTE
/// references counted where they are written: in the statement and once in
/// the body of each CTE that is evaluated at all.
fn statement_cte_uses(
  e : Expr,
  names : Map[String, Int32],
  given : Array[Bool],
  references : Array[Int32]?,
) -> Unit {
  fn selection(select : Selection) {
    for c in select.ctes {
      match names.get(identifier(c.0)) {
        Some(i) => given[i] = true
        None => selection_cte_uses(c.1, names, given, references)
      }
    }
    for source in select.sources {
      if names.get(identifier(source.name)) is Some(i) &&
        references is Some(counts) {
        counts[i] += 1
      }
      statement_cte_uses(source.on, names, given, references)
    }
    for
      x in selection_expressions(select) + select.orders.map(o => o.expression) {
      statement_cte_uses(x, names, given, references)
    }
    for arm in select.compound.unwrap_or([]) {
      selection_cte_uses(arm.1, names, given, references)
    }
  }

  fn visit(x : Expr) {
    statement_cte_uses(x, names, given, references)
  }

  match e {
    InSelect(left, select) => {
      visit(left)
      selection(select)
    }
    ScalarSelect(select) | Exists(select) => selection(select)
    Unary(_, a) | Cast(a, _) | Collate(a, _) => visit(a)
    Binary(_, a, b) => {
      visit(a)
      visit(b)
    }
    Call(_, args) =>
      for x in args {
        visit(x)
      }
    Between(a, b, c) => {
      visit(a)
      visit(b)
      visit(c)
    }
    Case(base, arms, other) => {
      if base is Some(x) {
        visit(x)
      }
      for arm in arms {
        visit(arm.0)
        visit(arm.1)
      }
      visit(other)
    }
    Window(_, args, partitions, orders, _) => {
      for x in args + partitions {
        visit(x)
      }
      for o in orders {
        visit(o.expression)
      }
    }
    RowNumber(orders) =>
      for o in orders {
        visit(o.expression)
      }
    _ => ()
  }
}

///|
fn selection_cte_uses(
  select : Selection,
  names : Map[String, Int32],
  given : Array[Bool],
  references : Array[Int32]?,
) -> Unit {
  statement_cte_uses(ScalarSelect(select), names, given, references)
}

///|
/// SQLite evaluates a CTE again each time the SELECT that names it runs, but a
/// CTE named more than once, or a recursive one, may instead be computed once
/// for the statement, at its first use. SET of an ordinary UPDATE and
/// RETURNING run between writes, so a CTE they reach that may read a table the
/// statement changes is accepted only when it is named once and is not
/// recursive; SQLike then evaluates it at each use, as SQLite does. WHERE,
/// FROM and the SET of UPDATE FROM finish before the first write.
fn validate_update_with(
  store : Store,
  table : Table,
  with_clause : Selection,
  statement : Array[Expr],
  per_row : Array[Expr],
) -> Unit raise SqlError {
  guard CAP_QUERY_CTE else { fail("catalog capability disabled: query cte") }
  let count = with_clause.ctes.length()
  let names : Map[String, Int32] = Map([])
  for i, c in with_clause.ctes {
    names[identifier(c.0)] = i
  }
  let row_given = Array::make(count, false)
  for e in per_row {
    statement_cte_uses(e, names, row_given, None)
  }
  guard row_given.any(x => x) else { return }
  let given = Array::make(count, false)
  let references = Array::make(count, 0)
  for e in statement {
    statement_cte_uses(e, names, given, Some(references))
  }
  for i, c in with_clause.ctes {
    if given[i] {
      selection_cte_uses(
        c.1,
        names,
        Array::make(count, false),
        Some(references),
      )
    }
  }
  let every_table = store.objects.any(o => {
      o.kind == "trigger" && matches_identifier(o.table, identifier(table.name))
    }) ||
    foreign_actions_possible(store, table, true)
  let stops = with_clause.ctes.map(c => (c.0, Stop))
  let unstable = with_clause.ctes.map(c => {
    if every_table {
      store.tables.any(t => {
        selection_reads_table(store, c.1, Some(t.name), stops, 0, [])
      })
    } else {
      selection_reads_table(store, c.1, Some(table.name), stops, 0, [])
    }
  })
  // A CTE that names a changing CTE changes as well.
  let mut grown = true
  while grown {
    grown = false
    for i, c in with_clause.ctes {
      if !unstable[i] {
        let read : Map[String, Bool] = Map([])
        selection_source_names(c.1, read)
        for name, _ in read {
          if names.get(name) is Some(j) && unstable[j] {
            unstable[i] = true
            grown = true
            break
          }
        }
      }
    }
  }
  for i, c in with_clause.ctes {
    let recursive = recursive_cte({ ..c.1, recursive: Some(true), }, c.0, c.1)
    if row_given[i] && unstable[i] && (references[i] >= 2 || recursive) {
      fail(
        "unsupported WITH UPDATE: SET or RETURNING reads CTE " +
        c.0 +
        ", which may read a changed table and be computed once",
      )
    }
  }
}
