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
  /// For each CTE, the statement CTEs its body names directly.
  deps : Array[Array[Int32]]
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
    let shaped = cte_recursion(c.1, c.0) >= 0
    recursive.push(shaped)
    // A name that a WITH inside the body binds there is not a statement CTE.
    let bound : Map[String, Bool] = Map([])
    selection_source_names(c.1, bound, shadow=true)
    let edges : Array[Int32] = []
    for name, _ in bound {
      if index.get(name) is Some(j) && j != i {
        edges.push(j)
      }
    }
    deps.push(edges)
  }
  // Depth-first dependency order: 0 unvisited, 1 open, 2 done. A cycle is
  // reported only where a SELECT names a CTE that reaches it, because SQLite
  // resolves a CTE only where it is used (StatementCtes::check_cycle).
  let state = Array::make(w.ctes.length(), 0)
  let order : Array[Int32] = []
  fn visit(i : Int32) -> Unit {
    guard state[i] == 0 else { return }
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
    deps,
    rank,
    recursive,
    names: w.names,
    reserved,
    memo: [],
  }
}

///|
/// SQLite's error for resolving the CTE `root` when its body reaches itself
/// through other statement CTEs; a recursive CTE's own reference is no cycle.
fn StatementCtes::check_cycle(
  self : StatementCtes,
  root : Int32,
) -> Unit raise SqlError {
  let state = Array::make(self.ctes.length(), 0)
  fn visit(i : Int32) -> Unit raise SqlError {
    if state[i] == 2 {
      return
    }
    guard state[i] == 0 else { fail("circular reference: " + self.ctes[i].0) }
    state[i] = 1
    for j in self.deps[i] {
      visit(j)
    }
    state[i] = 2
  }

  visit(root)
}

///|
/// Every name a FROM reads in `select`, through its CTEs, compound arms,
/// FROM subqueries and expression subqueries. Views are not followed. With
/// shadow, a name that a WITH inside `select` defines is left out where that
/// WITH is in scope.
fn selection_source_names(
  select : Selection,
  names : Map[String, Bool],
  shadow~ : Bool = false,
) -> Unit {
  let scoped = shadow && !select.ctes.is_empty()
  let found : Map[String, Bool] = if scoped { Map([]) } else { names }
  // Names in the order SQLite meets them, which decides its cycle message:
  // the compound arms from the last to the first, a compound's ORDER BY and
  // LIMIT with the last arm; in each SELECT its FROM items, reading a WITH or
  // FROM subquery body where its name appears, then the result columns, WHERE
  // and the ON terms that SQLite joins to it, GROUP BY, HAVING, ORDER BY and
  // LIMIT / OFFSET.
  let read = Array::make(select.ctes.length(), false)
  fn body(name : String) -> Unit {
    for i, c in select.ctes {
      if !read[i] && identifier(c.0) == name {
        read[i] = true
        selection_source_names(c.1, found, shadow~)
      }
    }
  }

  let arms = select.compound.unwrap_or([])
  let tail = select.orders.map(o => o.expression) +
    [select.limit, select.offset]
  for k = arms.length() - 1; k >= 0; k = k - 1 {
    selection_source_names(arms[k].1, found, shadow~)
    if k == arms.length() - 1 {
      for e in tail {
        expression_source_names(e, found, shadow~)
      }
    }
  }
  for source in select.sources {
    let name = identifier(source.name)
    found[name] = true
    body(name)
  }
  for
    e in select.projections.map(p => p.expression) +
    [select.predicate] +
    select.sources.map(s => s.on) +
    select.groups +
    [select.having] +
    (if arms.is_empty() { tail } else { [] }) {
    expression_source_names(e, found, shadow~)
  }
  for i, c in select.ctes {
    if !read[i] {
      read[i] = true
      selection_source_names(c.1, found, shadow~)
    }
  }
  if scoped {
    let bound = select.ctes.map(c => identifier(c.0))
    for name, _ in found {
      if !bound.contains(name) {
        names[name] = true
      }
    }
  }
}

///|
fn expression_source_names(
  e : Expr,
  names : Map[String, Bool],
  shadow~ : Bool = false,
) -> Unit {
  fn visit(x : Expr) {
    expression_source_names(x, names, shadow~)
  }

  match e {
    InSelect(left, select) => {
      visit(left)
      selection_source_names(select, names, shadow~)
    }
    ScalarSelect(select) | Exists(select) =>
      selection_source_names(select, names, shadow~)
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
  // SQLite reports the first cycle its walk of the SELECT meets
  // (selection_source_names), before the rewrite below visits the parts.
  let walk : Map[String, Bool] = Map([])
  selection_source_names(select, walk, shadow=true)
  for name, _ in walk {
    if self.index.get(name) is Some(i) {
      self.check_cycle(i)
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
      self.check_cycle(i)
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
/// SQLite computes a CTE, FROM subquery or view once for the statement in
/// some places (`statement_once_plan`). One computed once at a time SQLike
/// cannot follow, that may read a table the statement changes between rows,
/// is refused here, before the statement runs, so that a catalog build stops
/// on it too. Executing the statement checks again against the schema then.
/// `statement_with` is an UPDATE's leading WITH.
fn validate_statement_once(
  store : Store,
  target : String,
  params : Array[Value],
  row : Environment,
  body : Array[Expr],
  returning : Array[Expr],
  before_writes~ : Int32,
  returning_row~ : Environment? = None,
  statement_with~ : Selection? = None,
) -> Unit raise SqlError {
  if statement_with is Some(_) {
    guard CAP_QUERY_CTE else { fail("catalog capability disabled: query cte") }
  }
  guard CAP_EXPRESSION_SUBQUERY &&
    (body.any(has_subquery) || returning.any(has_subquery)) else {
    return
  }
  let plan = statement_once_plan(
    store,
    params,
    row,
    body,
    returning,
    target,
    returning_row~,
    before_writes~,
    statement_with~,
  )
  if plan.rejection is Some(message) {
    fail(message)
  }
}

///|
/// A compiled program decodes a statement CTE once for each SELECT that names
/// it, where the parser gave them one body. Give each that body again, so that
/// a CTE computed once for the statement is found from every SELECT. A nested
/// WITH may not reuse a statement CTE name, so the name finds the copy; the
/// statement CTE bodies themselves are not rewritten and are not entered.
fn relink_statement_ctes(with_clause : Selection, items : Array[Expr]) -> Unit {
  let shared : Map[String, (String, Selection)] = Map([])
  for c in with_clause.ctes {
    shared[identifier(c.0)] = c
  }
  guard !shared.is_empty() else { return }
  for e in items {
    expression_each_selection(e, select => relink_selection(shared, select))
  }
}

///|
fn relink_selection(
  shared : Map[String, (String, Selection)],
  select : Selection,
) -> Unit {
  for i, c in select.ctes {
    match shared.get(identifier(c.0)) {
      Some(entry) => if !physical_equal(entry.1, c.1) { select.ctes[i] = entry }
      None => relink_selection(shared, c.1)
    }
  }
  let visit = (e : Expr) => {
    expression_each_selection(e, inner => relink_selection(shared, inner))
  }
  for p in select.projections {
    visit(p.expression)
  }
  for source in select.sources {
    visit(source.on)
  }
  for
    e in [select.predicate, select.having, select.limit, select.offset] +
    select.groups {
    visit(e)
  }
  for o in select.orders {
    visit(o.expression)
  }
  for arm in select.compound.unwrap_or([]) {
    relink_selection(shared, arm.1)
  }
}
