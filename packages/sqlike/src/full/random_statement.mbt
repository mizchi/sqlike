///|
/// random() and randomblob() are the functions whose evaluation count a
/// statement can observe: any other gives one value for the same arguments
/// while a SELECT runs. SQLite computes such a call once for each place it is
/// written, and two of its rewrites move those places:
///
/// - a subquery that names no column outside itself runs once per statement
///   execution (OP_Once), so `(SELECT random())` gives every row one value;
/// - flattening a FROM subquery, view or CTE into the SELECT that reads it
///   (flattenSubquery) copies a result column's expression to each read, so
///   `SELECT r, r FROM (SELECT random() AS r)` may show two values.
///
/// The first is followed with the statement-once frames of data statements.
/// For the second, a SELECT that reads such a column more than once, where
/// SQLite may have flattened its FROM item, is refused instead.
fn random_function(name : String) -> Bool {
  name == "random" || name == "randomblob"
}

///|
/// Visits `e` and its operands depth first, a window's frame bounds included,
/// without entering subqueries; `f` returns false to skip a node's operands.
fn random_visit(e : Expr, f : (Expr) -> Bool) -> Unit {
  guard f(e) else { return }
  fn go(x : Expr) {
    random_visit(x, f)
  }

  match e {
    InSelect(x, _) | Unary(_, x) | Cast(x, _) | Collate(x, _) => go(x)
    Binary(_, a, b) => {
      go(a)
      go(b)
    }
    Between(a, b, c) => {
      go(a)
      go(b)
      go(c)
    }
    Case(base, arms, other) => {
      if base is Some(x) {
        go(x)
      }
      for arm in arms {
        go(arm.0)
        go(arm.1)
      }
      go(other)
    }
    Call(_, args) =>
      for x in args {
        go(x)
      }
    Window(_, args, partitions, orders, frame) => {
      for x in args + partitions {
        go(x)
      }
      for o in orders {
        go(o.expression)
      }
      for bound in [frame.start, frame.end] {
        if bound is (Preceding(x) | Following(x)) {
          go(x)
        }
      }
    }
    RowNumber(orders) =>
      for o in orders {
        go(o.expression)
      }
    _ => ()
  }
}

///|
/// The random() or randomblob() call in a CHECK constraint of `table`, if any.
/// SQLike checks stored rows again when it restores an image or replays a
/// delta, where a fresh draw could reject a row the constraint admitted, so
/// such a constraint is refused (SQLite accepts it and never checks again).
fn random_check(table : Table) -> String? {
  let found : Ref[String?] = Ref(None)
  for e in table.checks {
    random_visit(e, x => {
      if found.val is None && x is Call(name, _) && random_function(name) {
        found.val = Some(name)
      }
      found.val is None
    })
  }
  found.val
}

///|
/// The subqueries `e` runs directly.
fn random_subqueries(e : Expr) -> Array[Selection] {
  let out = []
  random_visit(e, x => {
    if x is (InSelect(_, select) | ScalarSelect(select) | Exists(select)) {
      out.push(select)
    }
    true
  })
  out
}

///|
/// Whether evaluating `e` may call random() or randomblob(), through its
/// subqueries and the views and CTEs they read.
fn expression_random(store : Store, e : Expr, depth : Int32) -> Bool {
  let found = Ref(false)
  random_visit(e, x => {
    found.val = found.val ||
      (x is Call(name, _) && random_function(name)) ||
      (
        x is (InSelect(_, select) | ScalarSelect(select) | Exists(select)) &&
        selection_random(store, select, depth + 1)
      )
    !found.val
  })
  found.val
}

///|
/// Whether running `select` may call random() or randomblob(): in a clause, a
/// CTE, a FROM subquery or a compound arm, or in a view it reads.
fn selection_random(store : Store, select : Selection, depth : Int32) -> Bool {
  guard depth <= 16 else { return true }
  fn go(x : Expr) -> Bool {
    expression_random(store, x, depth)
  }

  select.ctes.any(c => selection_random(store, c.1, depth + 1)) ||
  select.projections.any(p => go(p.expression)) ||
  select.sources.any(s => {
    go(s.on) ||
    (
      source_view(store, s) is Some(view) &&
      selection_random(store, view, depth + 1)
    )
  }) ||
  go(select.predicate) ||
  select.groups.any(go) ||
  go(select.having) ||
  select.orders.any(o => go(o.expression)) ||
  go(select.limit) ||
  go(select.offset) ||
  select.compound
  .unwrap_or([])
  .any(arm => selection_random(store, arm.1, depth))
}

///|
/// The body of the view a FROM item names, if it names one.
fn source_view(store : Store, source : Source) -> Selection? {
  guard !source.name.has_prefix("\u{0}") else { return None }
  let name = identifier(source.name)
  for object in store.objects {
    if object.kind == "view" && identifier(object.name) == name {
      return object.selection
    }
  }
  None
}

///|
/// Statement-once frames for a statement's SELECT that calls random() or
/// randomblob(); see `insert_select_frames`. A SELECT changes no table, so
/// none of its CTEs is refused for reading one.
fn random_select_frames(
  store : Store,
  params : Array[Value],
  select : Selection,
) -> Array[OnceFrame] {
  insert_select_frames(store, params, select, "")
}

///|
/// `select_rows` for a statement's SELECT that may call random() or
/// randomblob(): its reads are checked, and its independent subqueries run
/// once for the statement on top of the frames already installed.
fn random_select_rows(
  store : Store,
  select : Selection,
  params : Array[Value],
  prepared : PreparedSelection?,
  scope : OrderJudge?,
) -> Array[Environment] raise SqlError {
  check_random_selection(store, select, [], 0)
  let previous = store.triggers.frames
  if CAP_EXPRESSION_SUBQUERY {
    store.triggers.frames = {
      ..previous,
      onces: previous.onces + random_select_frames(store, params, select),
    }
  }
  defer {
    store.triggers.frames = previous
  }
  select_relation_in(
    select,
    { ..evaluation(store, params, []), depth: 0, },
    false,
    prepared~,
    scope~,
  ).rows
}

///|
/// The output columns of a FROM item that SQLite may compute again at each
/// read once it flattens the item: none, the named ones, or any of them.
priv enum RandomColumns {
  NoColumns
  Named(Array[String])
  AnyColumn
}

///|
fn RandomColumns::empty(self : RandomColumns) -> Bool {
  match self {
    NoColumns => true
    Named(names) => names.is_empty()
    AnyColumn => false
  }
}

///|
/// How many reads of SQLite each read of the column `name` stands for: a
/// column that the flattened item's ORDER BY names is read once more there.
fn RandomColumns::weight(self : RandomColumns, name : String) -> Int32 {
  match self {
    NoColumns => 0
    Named(names) => {
      let key = identifier(name)
      names.fold(init=0, (n, x) => if x == key { n + 1 } else { n })
    }
    AnyColumn => 1
  }
}

///|
/// A CTE visible to a SELECT, with whether SQLite always computes it apart
/// (a recursive CTE) and whether a column list renames its columns.
priv struct RandomCte {
  name : String
  body : Selection
  recursive : Bool
  renamed : Bool
}

///|
/// The CTEs `owner` declares (FROM subqueries included) after those of its
/// enclosing SELECTs, innermost last.
fn random_ctes(owner : Selection, scope : Array[RandomCte]) -> Array[RandomCte] {
  guard !owner.ctes.is_empty() else { return scope }
  let out = scope.copy()
  let renamed = owner.cte_names.unwrap_or([]).map(c => identifier(c.0))
  for cte in owner.ctes {
    let name = identifier(cte.0)
    out.push({
      name,
      body: cte.1,
      recursive: CAP_QUERY_RECURSIVE_CTE && recursive_cte(owner, cte.0, cte.1),
      renamed: renamed.contains(name),
    })
  }
  out
}

///|
/// A FROM item's body as a CTE, FROM subquery or view, and the CTEs it sees.
fn random_source_body(
  store : Store,
  source : Source,
  scope : Array[RandomCte],
) -> (RandomCte, Array[RandomCte])? {
  guard !(FEATURE_JSON_TABLE && json_table_source(source)) else { return None }
  let name = identifier(source.name)
  for i = scope.length() - 1; i >= 0; i = i - 1 {
    if scope[i].name == name {
      return Some((scope[i], scope))
    }
  }
  match source_view(store, source) {
    Some(body) => Some(({ name, body, recursive: false, renamed: false, }, []))
    None => None
  }
}

///|
/// Whether SQLite never flattens `body` into the SELECT that reads it: an
/// aggregate, DISTINCT or window SELECT, or a compound with an operator other
/// than UNION ALL. Anything else may be flattened.
fn random_body_kept(body : Selection) -> Bool {
  match body.compound {
    Some(arms) => arms.any(arm => arm.0 != "union all")
    None =>
      selection_aggregate(body) || body.distinct || selection_windows(body)
  }
}

///|
/// Each FROM item of `arm` with the columns SQLite may compute again at each
/// read.
fn random_source_columns(
  store : Store,
  arm : Selection,
  scope : Array[RandomCte],
  depth : Int32,
) -> Array[(Source, RandomColumns)] {
  arm.sources.map(source => {
    let columns = match random_source_body(store, source, scope) {
      Some((cte, visible)) if !cte.recursive && !random_body_kept(cte.body) => {
        let columns = random_columns(store, cte.body, visible, depth + 1)
        if cte.renamed && !columns.empty() {
          AnyColumn
        } else {
          columns
        }
      }
      _ => NoColumns
    }
    (source, columns)
  })
}

///|
/// The output columns of `body` whose expression calls random() or
/// randomblob(), directly or through such a column of a FROM item SQLite may
/// flatten into it. Any column of a UNION ALL that calls them anywhere counts.
fn random_columns(
  store : Store,
  body : Selection,
  scope : Array[RandomCte],
  depth : Int32,
) -> RandomColumns {
  guard depth <= 16 else { return AnyColumn }
  if body.compound is Some(_) {
    return if selection_random(store, body, depth) {
      AnyColumn
    } else {
      NoColumns
    }
  }
  let scope = random_ctes(body, scope)
  let sources = random_source_columns(store, body, scope, depth)
  let names : Array[String] = []
  for p in body.projections {
    match p.expression {
      Star(q) =>
        for entry in sources {
          guard random_qualifies(q, entry.0) else { continue }
          match entry.1 {
            NoColumns => ()
            Named(columns) => names.append(columns)
            AnyColumn => return AnyColumn
          }
        }
      e =>
        if projection_random(store, e, sources, depth) {
          names.push(identifier(p.label))
        }
    }
  }
  Named(random_sorted_columns(body, names, sources))
}

///|
/// `names` with each column that the ORDER BY of `body` names once more:
/// flattening moves that ORDER BY into the SELECT that reads the item, where
/// the sort key is the column's expression computed again, apart from the
/// result column that reads it.
fn random_sorted_columns(
  body : Selection,
  names : Array[String],
  sources : Array[(Source, RandomColumns)],
) -> Array[String] {
  guard !names.is_empty() && !body.orders.is_empty() else { return names }
  let out = names.copy()
  for o in body.orders {
    match random_order_projection(body, o.expression, sources) {
      Some(p) =>
        match (p.expression, o.expression) {
          (Star(_), Column(_, name)) =>
            if names.contains(identifier(name)) {
              out.push(identifier(name))
            }
          (Star(_), _) => out.append(names)
          _ =>
            if names.contains(identifier(p.label)) {
              out.push(identifier(p.label))
            }
        }
      None => ()
    }
  }
  out
}

///|
fn projection_random(
  store : Store,
  e : Expr,
  sources : Array[(Source, RandomColumns)],
  depth : Int32,
) -> Bool {
  expression_random(store, e, depth) ||
  (
    sources.any(entry => !entry.1.empty()) &&
    ({
      let reads = RandomReads::new(sources)
      reads.expression(e)
      reads.any()
    })
  )
}

///|
/// Whether a `*` or column qualifier `q` may name `source`.
fn random_qualifies(q : String, source : Source) -> Bool {
  q == "" || identifier(q) == identifier(source.qualifier)
}

///|
/// How many times one SELECT reads each column of its FROM items that SQLite
/// may compute again at each read. A name is counted against every FROM item
/// it may belong to; `stars` counts the `*` reads of an item whose columns are
/// not known. While `aliases` holds the arm's AS names, a bare name is also
/// counted as the result column it may name: ON, WHERE, GROUP BY, HAVING and
/// ORDER BY expressions resolve an AS name to a copy of its expression
/// (resolveAlias), their subqueries included.
priv struct RandomReads {
  sources : Array[(Source, RandomColumns)]
  counts : Array[Map[String, Int32]]
  stars : Array[Int32]
  mut aliases : Array[Projection]
}

///|
fn RandomReads::new(sources : Array[(Source, RandomColumns)]) -> RandomReads {
  {
    sources,
    counts: sources.map(_ => Map([])),
    stars: sources.map(_ => 0),
    aliases: [],
  }
}

///|
fn RandomReads::column(self : RandomReads, q : String, name : String) -> Unit {
  for i, entry in self.sources {
    let weight = entry.1.weight(name)
    if weight > 0 && random_qualifies(q, entry.0) {
      let key = identifier(name)
      self.counts[i].set(key, self.counts[i].get(key).unwrap_or(0) + weight)
    }
  }
  guard q == "" && !self.aliases.is_empty() else { return }
  let key = identifier(name)
  for p in self.aliases {
    if identifier(p.label) == key {
      // An AS name's expression names no other AS name.
      let aliases = self.aliases
      self.aliases = []
      self.expression(p.expression)
      self.aliases = aliases
      return
    }
  }
}

///|
/// A result `*` (or `q.*`) reads each column of the FROM items it covers.
fn RandomReads::star(self : RandomReads, q : String) -> Unit {
  for i, entry in self.sources {
    guard random_qualifies(q, entry.0) else { continue }
    match entry.1 {
      NoColumns => ()
      Named(names) =>
        for name in names {
          self.counts[i].set(name, self.counts[i].get(name).unwrap_or(0) + 1)
        }
      AnyColumn => self.stars[i] = self.stars[i] + 1
    }
  }
}

///|
fn RandomReads::expression(self : RandomReads, e : Expr) -> Unit {
  random_visit(e, x => {
    match x {
      Column(q, name) => self.column(q, name)
      InSelect(_, select) | ScalarSelect(select) | Exists(select) =>
        self.selection(select)
      _ => ()
    }
    true
  })
}

///|
/// The reads in a subquery: an outer column it names is read at each of its
/// runs, which SQLite flattening copies there as well.
fn RandomReads::selection(self : RandomReads, select : Selection) -> Unit {
  for cte in select.ctes {
    self.selection(cte.1)
  }
  for arm in [select] + select.compound.unwrap_or([]).map(a => a.1) {
    for e in selection_expressions(arm) {
      self.expression(e)
    }
    for o in arm.orders {
      self.expression(o.expression)
    }
  }
}

///|
fn RandomReads::any(self : RandomReads) -> Bool {
  self.stars.any(n => n > 0) ||
  self.counts.any(counts => counts.iter().any(entry => entry.1 > 0))
}

///|
/// The column read more than once, if any.
fn RandomReads::repeated(self : RandomReads) -> String? {
  for i, counts in self.counts {
    if self.stars[i] > 1 {
      return Some("*")
    }
    for entry in counts {
      if entry.1 + self.stars[i] > 1 {
        return Some(entry.0)
      }
    }
  }
  None
}

///|
/// The result column an ORDER BY term of `arm` names, as SQLite resolves it
/// to one (sqlite3ResolveOrderGroupBy): a column number, an AS name, the same
/// expression, or a column a `*` brings. The sorter then reads its value.
/// `sources` are the arm's FROM items with the columns that call random().
fn random_order_projection(
  arm : Selection,
  term : Expr,
  sources : Array[(Source, RandomColumns)],
) -> Projection? {
  let stars = arm.projections.any(p => p.expression is Star(_))
  match term {
    Literal(Integer(k)) if k >= 1L && k <= arm.projections.length().to_int64() =>
      return Some(arm.projections[k.to_int() - 1])
    Column("", name) =>
      for p in arm.projections {
        if p.explicit_label && identifier(p.label) == identifier(name) {
          return Some(p)
        }
      }
    _ => ()
  }
  let json = @json.to_json(term)
  for p in arm.projections {
    let same = match (term, p.expression) {
      // A qualifier names the same column as the bare name it resolves to.
      (Column(a, name), Column(b, other)) =>
        identifier(name) == identifier(other) &&
        (a == "" || b == "" || identifier(a) == identifier(b))
      _ => @json.to_json(p.expression) == json
    }
    if same {
      return Some(p)
    }
  }
  if stars {
    for p in arm.projections {
      guard p.expression is Star(star) else { continue }
      match term {
        Literal(Integer(_)) => return Some(p)
        // A `q.*` brings the columns of `q` alone.
        Column(q, _) if star == "" ||
          (q != "" && identifier(q) == identifier(star)) => return Some(p)
        // A bare name is a column `q.*` brings when `q` has a random() column
        // of that name: an ORDER BY name matches a column a `*` brings by its
        // name (resolveAsName) before any FROM column. Where the columns of
        // `q` are not known, no other FROM item may have one of that name.
        Column("", name) if sources.any(entry => {
            random_qualifies(star, entry.0) &&
            entry.1 is Named(names) &&
            names.contains(identifier(name))
          }) ||
          (
            sources.any(entry => {
              random_qualifies(star, entry.0) && entry.1.weight(name) > 0
            }) &&
            !sources.any(entry => {
              !random_qualifies(star, entry.0) && entry.1.weight(name) > 0
            })
          ) => return Some(p)
        _ => ()
      }
    }
  }
  None
}

///|
/// Whether a window of `arm` partitions, orders or frames its rows by random()
/// or randomblob(). sqlite3WindowRewrite then computes the result column that
/// reads the same call apart from the ORDER BY term that names it.
fn arm_window_random(store : Store, arm : Selection, depth : Int32) -> Bool {
  let found = Ref(false)
  fn window(e : Expr) {
    match e {
      Window(_, _, partitions, orders, frame) =>
        if partitions.any(x => expression_random(store, x, depth)) ||
          orders.any(o => expression_random(store, o.expression, depth)) ||
          [frame.start, frame.end].any(bound => {
            bound is (Preceding(x) | Following(x)) &&
            expression_random(store, x, depth)
          }) {
          found.val = true
        }
      _ => ()
    }
  }

  for
    e in arm.projections.map(p => p.expression) +
    arm.orders.map(o => o.expression) {
    match e {
      RowNumber(orders) =>
        if orders.any(o => expression_random(store, o.expression, depth)) {
          found.val = true
        }
      _ => walk_windows(e, window, _ => ())
    }
  }
  found.val
}

///|
fn[X] random_refusal(name : String) -> X raise SqlError {
  fail(
    "unsupported SQL: SQLite may compute random() again at each read of column " +
    name,
  )
}

///|
/// Refuse a SELECT arm whose result SQLite may compute differently than
/// SQLike: one that reads twice a column of a FROM item SQLite may flatten
/// into it, when the column calls random() or randomblob(), and a window
/// SELECT that orders a window by such a call while its ORDER BY names a
/// result column that makes one. `extra` are the expressions of an UPDATE
/// FROM that read the arm's FROM items.
fn check_random_arm(
  store : Store,
  arm : Selection,
  scope : Array[RandomCte],
  depth : Int32,
  extra : Array[Expr],
) -> Unit raise SqlError {
  let sources = random_source_columns(store, arm, scope, depth)
  let windows = selection_windows(arm)
  if windows && arm_window_random(store, arm, depth) {
    let stars = arm.projections.any(p => p.expression is Star(_))
    fn random_projection(p : Projection) -> Bool {
      match p.expression {
        Star(q) =>
          sources.any(entry => random_qualifies(q, entry.0) && !entry.1.empty())
        e => projection_random(store, e, sources, depth)
      }
    }

    for o in arm.orders {
      guard random_order_projection(arm, o.expression, sources) is Some(p) else {
        continue
      }
      // Past a `*`, a column number may name any result column.
      let random = if stars && o.expression is Literal(_) {
        arm.projections.any(random_projection)
      } else if p.expression is Star(_) {
        let reads = RandomReads::new(sources)
        reads.expression(o.expression)
        reads.any()
      } else {
        random_projection(p)
      }
      if random {
        random_refusal(p.label)
      }
    }
  }
  guard sources.any(entry => !entry.1.empty()) else { return }
  let reads = RandomReads::new(sources)
  for p in arm.projections {
    match p.expression {
      Star(q) => reads.star(q)
      e => reads.expression(e)
    }
  }
  for source in arm.sources {
    for name in source.using_columns.unwrap_or([]) {
      reads.column("", name)
    }
    if source.natural == Some(true) {
      reads.star("")
    }
  }
  reads.aliases = arm.projections.filter(p => p.explicit_label)
  for source in arm.sources {
    reads.expression(source.on)
  }
  reads.expression(arm.predicate)
  // A GROUP BY or ORDER BY term that names a result column is computed once:
  // the result column then reads the group's or the sorter's value. A bare
  // GROUP BY name is a FROM column before it is an AS name.
  for e in arm.groups {
    let named = match random_order_projection(arm, e, sources) {
      Some(p) =>
        match e {
          Column("", name) if p.explicit_label &&
            identifier(p.label) == identifier(name) &&
            sources.any(entry => entry.1.weight(name) > 0) =>
            p.expression is Column(_, other) &&
            identifier(other) == identifier(name)
          _ => true
        }
      None => false
    }
    if windows || !named {
      reads.expression(e)
    }
  }
  reads.expression(arm.having)
  for o in arm.orders {
    if windows || random_order_projection(arm, o.expression, sources) is None {
      reads.expression(o.expression)
    }
  }
  reads.aliases = []
  for e in extra {
    reads.expression(e)
  }
  if reads.repeated() is Some(name) {
    random_refusal(name)
  }
}

///|
/// Check every SELECT a statement may run from `select`: its CTEs, its arms,
/// the views they read and the subqueries of their clauses.
fn check_random_selection(
  store : Store,
  select : Selection,
  scope : Array[RandomCte],
  depth : Int32,
  extra~ : Array[Expr] = [],
) -> Unit raise SqlError {
  guard depth <= 16 else { return }
  let scope = random_ctes(select, scope)
  for cte in select.ctes {
    check_random_selection(store, cte.1, scope, depth + 1)
  }
  for arm in [select] + select.compound.unwrap_or([]).map(a => a.1) {
    let head = physical_equal(arm, select)
    let visible = if head { scope } else { random_ctes(arm, scope) }
    if !head {
      for cte in arm.ctes {
        check_random_selection(store, cte.1, visible, depth + 1)
      }
    }
    check_random_arm(store, arm, visible, depth, if head { extra } else { [] })
    for source in arm.sources {
      let name = identifier(source.name)
      if !visible.any(c => c.name == name) &&
        source_view(store, source) is Some(view) {
        check_random_selection(store, view, [], depth + 1)
      }
    }
    for e in selection_expressions(arm) + arm.orders.map(o => o.expression) {
      check_random_subqueries(store, e, visible, depth + 1)
    }
  }
}

///|
fn check_random_subqueries(
  store : Store,
  e : Expr,
  scope : Array[RandomCte],
  depth : Int32,
) -> Unit raise SqlError {
  for select in random_subqueries(e) {
    check_random_selection(store, select, scope, depth)
  }
}

///|
/// Check the subqueries of a data statement's expressions that may call
/// random() or randomblob().
fn check_random_expressions(
  store : Store,
  expressions : Array[Expr],
) -> Unit raise SqlError {
  for e in expressions {
    if expression_random(store, e, 0) {
      check_random_subqueries(store, e, [], 0)
    }
  }
}
