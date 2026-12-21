///|
#derive(ToJson, FromJson)
priv enum WindowBound {
  UnboundedPreceding
  Preceding(Expr)
  Current
  Following(Expr)
  UnboundedFollowing
}

///|
#derive(ToJson, FromJson)
priv struct WindowFrame {
  kind : String
  start : WindowBound
  end : WindowBound
}

///|
fn Parser::window_bound(p : Parser, start : Bool) -> WindowBound raise SqlError {
  if p.take("unbounded") {
    // A frame starts UNBOUNDED PRECEDING and ends UNBOUNDED FOLLOWING only.
    if start {
      p.expect("preceding")
      UnboundedPreceding
    } else {
      p.expect("following")
      UnboundedFollowing
    }
  } else if p.take("current") {
    p.expect("row")
    Current
  } else {
    let e = p.expression(1)
    if p.take("preceding") {
      Preceding(e)
    } else {
      p.expect("following")
      Following(e)
    }
  }
}

///|
/// Whether sqlite3WindowAlloc() accepts a frame's bounds: it refuses a frame
/// that ends before it starts by kind. No frame starts UNBOUNDED FOLLOWING or
/// ends UNBOUNDED PRECEDING; the grammar cannot write either, and the shared
/// prepare refuses them in decoded IR with the same message.
fn window_frame_bounds_ordered(start : WindowBound, end : WindowBound) -> Bool {
  !(start is UnboundedFollowing) &&
  !(end is UnboundedPreceding) &&
  !(start is Current && end is Preceding(_)) &&
  !(start is Following(_) && end is (Preceding(_) | Current))
}

///|
/// The frame used when a window names none.
fn default_window_frame() -> WindowFrame {
  { kind: "range", start: UnboundedPreceding, end: Current, }
}

///|
/// An explicit frame, if one follows. EXCLUDE is kept in the frame kind
/// ("rows exclude ties"), so the stored IR and its codecs are unchanged and a
/// reader without EXCLUDE rejects the kind instead of ignoring it.
fn Parser::window_frame(p : Parser) -> WindowFrame? raise SqlError {
  let kind = p.peek()
  if !["rows", "range", "groups"].contains(kind) {
    return None
  }
  p.position += 1
  let (start, end) = if p.take("between") {
    let start = p.window_bound(true)
    p.expect("and")
    (start, p.window_bound(false))
  } else {
    (p.window_bound(true), Current)
  }
  // Also in a WINDOW definition that nothing uses.
  guard window_frame_bounds_ordered(start, end) else {
    fail("unsupported frame specification")
  }
  let kind = if p.take("exclude") {
    if p.take("no") {
      // Kept apart from no EXCLUDE: SQLite compares the two as different
      // windows, which decides how the rows are ordered.
      p.expect("others")
      kind + " exclude no others"
    } else if p.take("current") {
      p.expect("row")
      kind + " exclude current row"
    } else if p.take("group") {
      kind + " exclude group"
    } else {
      p.expect("ties")
      kind + " exclude ties"
    }
  } else {
    kind
  }
  Some({ kind, start, end, })
}

///|
/// The frame type and EXCLUDE mode of a frame kind, or ("", "") for a kind
/// this reader does not know.
fn window_frame_kind(kind : String) -> (String, String) {
  // A number after "\u{1}" only gives a window its own identity.
  let kind = match kind.split("\u{1}").to_array() {
    [k, _, ..] => k.to_owned()
    _ => kind
  }
  for base in ["rows", "range", "groups"] {
    if kind == base {
      return (base, "no others")
    }
    for mode in ["no others", "current row", "group", "ties"] {
      if kind == base + " exclude " + mode {
        return (base, mode)
      }
    }
  }
  ("", "")
}

///|
/// A window as written in `OVER (…)` or in a WINDOW clause. `base` names an
/// earlier window whose PARTITION BY, ORDER BY and frame this one extends.
priv struct WindowSpec {
  base : String?
  partitions : Array[Expr]
  orders : Array[Ordering]
  frame : WindowFrame?
}

///|
/// A WINDOW clause entry with its base window already applied. A quoted name
/// never matches: SQLite compares window names as written, quotes included,
/// and SQLike rejects a quoted reference instead of copying that rule.
priv struct NamedWindow {
  name : String
  quoted : Bool
  spec : WindowSpec
}

///|
fn Parser::window_name(p : Parser) -> String raise SqlError {
  let t = p.tokens[p.position]
  guard t.kind != 2 else { fail("unsupported quoted window name: " + t.word) }
  p.name()
}

///|
fn Parser::window_spec(p : Parser) -> WindowSpec raise SqlError {
  let base = if p.tokens[p.position].kind == 2 ||
    (
      p.tokens[p.position].kind == 0 &&
      !["partition", "order", "rows", "range", "groups", ")"].contains(p.peek())
    ) {
    Some(p.window_name())
  } else {
    None
  }
  let partitions : Array[Expr] = []
  if p.take("partition") {
    p.expect("by")
    partitions.push(p.expression(1))
    while p.take(",") {
      partitions.push(p.expression(1))
    }
  }
  let orders = if p.take("order") {
    p.expect("by")
    p.orderings()
  } else {
    []
  }
  { base, partitions, orders, frame: p.window_frame(), }
}

///|
/// Whether a WINDOW clause starts here. `window` alone stays an alias, as in
/// SQLite: the clause needs a name and AS after it.
fn Parser::window_clause_ahead(p : Parser) -> Bool {
  let i = p.position
  i + 2 < p.tokens.length() &&
  p.peek() == "window" &&
  (p.tokens[i + 1].kind == 0 || p.tokens[i + 1].kind == 2) &&
  p.tokens[i + 2].kind == 0 &&
  identifier(p.tokens[i + 2].word) == "as"
}

///|
/// The WINDOW clause after its keyword. A base window must be an earlier
/// entry; SQLite applies the override rules here even to unused entries, and
/// silently ignores a base it cannot find, which SQLike rejects.
fn Parser::window_definitions(p : Parser) -> Array[NamedWindow] raise SqlError {
  let windows : Array[NamedWindow] = []
  while true {
    let quoted = p.tokens[p.position].kind == 2
    let name = p.name()
    p.expect("as")
    p.expect("(")
    let spec = p.window_spec()
    p.expect(")")
    let spec = match spec.base {
      Some(base) =>
        match named_window(windows, base) {
          Some(earlier) => chain_window(earlier, spec, base)
          None =>
            fail(
              "unsupported WINDOW base that is not an earlier window: " + base,
            )
        }
      None => spec
    }
    windows.push({ name, quoted, spec, })
    if !p.take(",") {
      break
    }
  }
  windows
}

///|
fn named_window(
  windows : Array[NamedWindow],
  name : String,
) -> WindowSpec? raise SqlError {
  let key = identifier(name)
  let found = windows.filter(w => !w.quoted && identifier(w.name) == key)
  guard found.length() <= 1 else {
    fail("unsupported duplicate WINDOW name: " + name)
  }
  found.get(0).map(w => w.spec)
}

///|
/// `own` written as `(base …)`: it may add ORDER BY when the base has none
/// and a frame when the base has none, but never PARTITION BY.
fn chain_window(
  base : WindowSpec,
  own : WindowSpec,
  name : String,
) -> WindowSpec raise SqlError {
  guard own.partitions.is_empty() else {
    fail("cannot override PARTITION clause of window: " + name)
  }
  guard own.orders.is_empty() || base.orders.is_empty() else {
    fail("cannot override ORDER BY clause of window: " + name)
  }
  guard base.frame is None else {
    fail("cannot override frame specification of window: " + name)
  }
  {
    base: None,
    partitions: base.partitions,
    orders: if own.orders.is_empty() {
      base.orders
    } else {
      own.orders
    },
    frame: own.frame,
  }
}

///|
/// A window function that names a window of the WINDOW clause, which follows
/// it. The frame kind holds "\0", how it was written ("=" for `OVER name`,
/// "" for `OVER (name …)` without a frame, else that frame's kind), "\0" and
/// the name, until the clause resolves it.
fn window_reference(
  name : String,
  own : WindowFrame?,
  bare : Bool,
) -> WindowFrame {
  let frame = own.unwrap_or(default_window_frame())
  let mode = if bare {
    "="
  } else {
    match own {
      Some(f) => f.kind
      None => ""
    }
  }
  { kind: "\u{0}" + mode + "\u{0}" + name, start: frame.start, end: frame.end, }
}

///|
/// The name and mode of an unresolved window reference.
fn window_reference_parts(frame : WindowFrame) -> (String, String)? {
  guard frame.kind.has_prefix("\u{0}") else { return None }
  guard frame.kind.split("\u{0}").to_array() is [_, mode, name] else {
    return None
  }
  Some((name.to_owned(), mode.to_owned()))
}

///|
/// The expression with each window reference of this SELECT replaced by the
/// window it names. Subqueries resolved their own references already.
fn resolve_window_names(
  e : Expr,
  windows : Array[NamedWindow],
) -> Expr raise SqlError {
  fn go(x : Expr) -> Expr raise SqlError {
    resolve_window_names(x, windows)
  }

  match e {
    Window(name, args, partitions, orders, frame) => {
      let args = args.map(go)
      let partitions = partitions.map(go)
      let orders = orders.map(o => { ..o, expression: go(o.expression), })
      guard window_reference_parts(frame) is Some((target, mode)) else {
        return Window(name, args, partitions, orders, frame)
      }
      guard named_window(windows, target) is Some(spec) else {
        fail("no such window: " + target)
      }
      let spec = if mode == "=" {
        spec
      } else {
        chain_window(
          spec,
          {
            base: None,
            partitions,
            orders,
            frame: if mode == "" {
              None
            } else {
              Some({ kind: mode, start: frame.start, end: frame.end, })
            },
          },
          target,
        )
      }
      Window(
        name,
        args,
        spec.partitions,
        spec.orders,
        spec.frame.unwrap_or(default_window_frame()),
      )
    }
    Unary(op, a) => Unary(op, go(a))
    Cast(a, t) => Cast(go(a), t)
    Collate(a, c) => Collate(go(a), c)
    Binary(op, a, b) => Binary(op, go(a), go(b))
    Call(name, args) => Call(name, args.map(go))
    Between(a, b, c) => Between(go(a), go(b), go(c))
    Case(base, arms, other) =>
      Case(base.map(go), arms.map(arm => (go(arm.0), go(arm.1))), go(other))
    InSelect(left, select) => InSelect(go(left), select)
    RowNumber(orders) =>
      RowNumber(orders.map(o => { ..o, expression: go(o.expression), }))
    _ => e
  }
}

///|
fn aggregate_name(name : String, arity : Int32) -> Bool {
  if (name == "min" || name == "max") && arity >= 2 {
    return false
  }
  [
    "count", "sum", "total", "avg", "min", "max", "group_concat", "string_agg", "json_group_array",
    "json_group_object",
  ].contains(name)
}

///|
fn window_arity(name : String, n : Int32) -> Bool {
  match name {
    "json_group_array" | "json_group_object" => false
    "lag" | "lead" => n >= 1 && n <= 3
    "row_number" | "rank" | "dense_rank" | "percent_rank" | "cume_dist" =>
      n == 0
    "ntile" | "first_value" | "last_value" => n == 1
    "nth_value" => n == 2
    "group_concat" => n == 1 || n == 2
    "string_agg" => n == 2
    _ => aggregate_name(name, n) && n == 1
  }
}

///|
fn group_concat(args : Array[Expr], ctx : Evaluation) -> Value raise SqlError {
  let input = filter_input(args[0])
  let predicate = aggregate_predicate(args[0])
  let distinct = input is Call("$distinct", _)
  let arg = match input {
    Call("$distinct", [e]) => e
    _ => input
  }
  let seen : Array[Value] = []
  let out = @buffer.Buffer()
  for row in ctx.group.unwrap_or([ctx.row]) {
    let here = { ..ctx, row, group: None, }
    if predicate is Some(p) && !holds(p, here) {
      continue
    }
    let value = evaluate(arg, here)
    if value is Null ||
      (
        distinct &&
        seen.any(v => {
          compare_stored(ctx.store, v, value, expression_collation(arg, ctx)) ==
          0
        })
      ) {
      continue
    }
    if !seen.is_empty() {
      out.write_bytes(
        @utf8.encode(
          if args.length() == 2 {
            checked_text_value(evaluate(args[1], here))
          } else {
            ","
          },
        ),
      )
    }
    out.write_bytes(@utf8.encode(checked_text_value(value)))
    seen.push(value)
  }
  if seen.is_empty() {
    Null
  } else {
    Text(@utf8.decode_lossy(out.to_bytes()))
  }
}

///|
/// Walks `e` left to right the way SQLite's resolver meets window functions:
/// `window` gets each window function and `column` each unqualified column
/// name, which an ORDER BY expression may use for a result-column alias.
fn walk_windows(
  e : Expr,
  window : (Expr) -> Unit,
  column : (String) -> Unit,
) -> Unit {
  fn walk(e : Expr) -> Unit {
    match e {
      Window(_, _, _, _, _) => window(e)
      Column("", name) => column(name)
      Unary(_, e) | Cast(e, _) | Collate(e, _) | InSelect(e, _) => walk(e)
      Binary(_, a, b) => {
        walk(a)
        walk(b)
      }
      Call(_, args) =>
        for e in args {
          walk(e)
        }
      Between(a, b, c) => {
        walk(a)
        walk(b)
        walk(c)
      }
      Case(base, arms, other) => {
        if base is Some(e) {
          walk(e)
        }
        for (a, b) in arms {
          walk(a)
          walk(b)
        }
        walk(other)
      }
      _ => ()
    }
  }

  walk(e)
}

///|
fn collect_windows(e : Expr, out : Array[Expr]) -> Unit {
  walk_windows(
    e,
    w => {
      if !out.any(previous => @json.to_json(previous) == @json.to_json(w)) {
        out.push(w)
      }
    },
    _ => (),
  )
}

///|
fn window_offset(e : Expr, ctx : Evaluation) -> Int32 raise SqlError {
  let v = evaluate(e, ctx)
  let n = cast_integer(v)
  guard !(v is Null) &&
    n >= 0L &&
    n <= 1000000000L &&
    compare_stored(ctx.store, numeric(v, false), Integer(n), "binary") == 0 else {
    fail("frame offset must be a non-negative integer")
  }
  n.to_int()
}

///|
/// A ROWS or GROUPS frame offset, checked as SQLite does when the first row
/// arrives: an integer after integer affinity, not below zero. An offset past
/// every row of the partition reaches its end, so a larger one is capped.
fn frame_rows_offset(
  e : Expr,
  ctx : Evaluation,
  finish : Bool,
) -> Int32 raise SqlError {
  guard apply_affinity(evaluate(e, ctx), "integer") is Integer(n) && n >= 0L else {
    fail(
      "frame " +
      (if finish { "ending" } else { "starting" }) +
      " offset must be a non-negative integer",
    )
  }
  n.min(1000000000L).to_int()
}

///|
/// A RANGE frame offset: any number, not below zero, after numeric affinity.
fn frame_range_offset(
  e : Expr,
  ctx : Evaluation,
  finish : Bool,
) -> Value raise SqlError {
  let v = apply_affinity(evaluate(e, ctx), "numeric")
  guard (v is Integer(n) && n >= 0L) || (v is Real(r) && r >= 0.0) else {
    fail(
      "frame " +
      (if finish { "ending" } else { "starting" }) +
      " offset must be a non-negative number",
    )
  }
  v
}

///|
/// The frame SQLite compares windows by: the built-in window functions get a
/// fixed frame and no EXCLUDE (sqlite3WindowUpdate); aggregates keep theirs.
fn window_compare_frame(name : String, frame : WindowFrame) -> WindowFrame {
  match name {
    "row_number" => { kind: "rows", start: UnboundedPreceding, end: Current, }
    "rank" | "dense_rank" =>
      { kind: "range", start: UnboundedPreceding, end: Current, }
    "percent_rank" =>
      { kind: "groups", start: Current, end: UnboundedFollowing, }
    "cume_dist" =>
      {
        kind: "groups",
        start: Following(Literal(Integer(1L))),
        end: UnboundedFollowing,
      }
    "ntile" => { kind: "rows", start: Current, end: UnboundedFollowing, }
    "lead" =>
      { kind: "rows", start: UnboundedPreceding, end: UnboundedFollowing, }
    "lag" => { kind: "rows", start: UnboundedPreceding, end: Current, }
    _ => frame
  }
}

///|
/// `j`, an expression as JSON, with its column references resolved against
/// `base`, so that expressions SQLite compares as equal (sqlite3ExprCompare)
/// whatever their spelling share a key.
fn resolved_expression_json(j : Json, base : Evaluation) -> Json {
  match j {
    // TRUE and FALSE that name a column are that column.
    Array([String("TruthLiteral"), value]) => {
      let name = if value is True { "true" } else { "false" }
      let named = try (find_context(base, "", name) is Some(_)) catch {
        _ => false
      }
      if named {
        resolved_expression_json(
          Json::array([
            Json::string("Column"),
            Json::string(""),
            Json::string(name),
          ]),
          base,
        )
      } else {
        j
      }
    }
    Array([String("Column"), String(q), String(n)]) => {
      // The bare name of a RIGHT / FULL JOIN USING column is the merged value,
      // not the column of either side.
      let (merged, q, n) = try {
        let b = resolve_context(base, q, n)
        (
          q == "" && b.join_column is Some(MergedJoinColumn(_, _, _)),
          b.qualifier,
          b.name,
        )
      } catch {
        _ => (false, q, n)
      }
      if merged {
        Json::array([Json::string("MergedColumn"), Json::string(identifier(n))])
      } else {
        Json::array([
          Json::string("Column"),
          Json::string(identifier(q)),
          Json::string(identifier(n)),
        ])
      }
    }
    Array(items) =>
      Json::array(items.map(i => resolved_expression_json(i, base)))
    Object(fields) => {
      let out : Map[String, Json] = Map([])
      for k, v in fields {
        out[k] = resolved_expression_json(v, base)
      }
      Json::object(out)
    }
    _ => j
  }
}

///|
/// A window's PARTITION BY, ORDER BY and frame with column references resolved,
/// so that windows SQLite compares as equal (sqlite3WindowCompare, without
/// FILTER) share a key.
/// SQLite never equates expressions that hold a subquery, so such a window
/// gets a key of its own, `instance`.
fn window_level_key(e : Expr, base : Evaluation, instance : Int32) -> String {
  guard e is Window(name, _, partitions, orders, frame) else { return "" }
  let key = Json::array([
    resolved_expression_json(@json.to_json(partitions), base),
    resolved_expression_json(@json.to_json(orders), base),
    @json.to_json(window_compare_frame(name, frame)),
  ])
  if json_has_subquery(key) {
    "$subquery:" + instance.to_string()
  } else {
    key.stringify()
  }
}

///|
/// Whether a window's PARTITION BY, ORDER BY or frame holds a subquery.
fn subquery_window(e : Expr, base : Evaluation) -> Bool {
  window_level_key(e, base, 0).has_prefix("$subquery:")
}

///|
/// Whether an expression holds a window that `subquery_window` accepts.
fn has_subquery_window(e : Expr, base : Evaluation) -> Bool {
  let found = Ref(false)
  walk_windows(e, w => if subquery_window(w, base) { found.val = true }, _ => ())
  found.val
}

///|
/// Gives each window with a subquery in its PARTITION BY, ORDER BY or frame
/// an identity of its own, numbered from `next`. sqlite3ExprCompare never
/// equates two such windows, so SQLite computes each one apart, however alike
/// they are written, and each result column or ORDER BY term reads its own.
/// The number follows "\u{1}" in the frame kind, which `window_frame_kind`
/// ignores.
fn tag_subquery_windows(e : Expr, base : Evaluation, next : Ref[Int32]) -> Expr {
  fn go(x : Expr) -> Expr {
    tag_subquery_windows(x, base, next)
  }

  match e {
    Window(name, args, partitions, orders, frame) =>
      if subquery_window(e, base) {
        next.val += 1
        Window(name, args, partitions, orders, {
          ..frame,
          kind: frame.kind + "\u{1}" + next.val.to_string(),
        })
      } else {
        e
      }
    Unary(op, x) => Unary(op, go(x))
    Cast(x, t) => Cast(go(x), t)
    Collate(x, c) => Collate(go(x), c)
    InSelect(x, s) => InSelect(go(x), s)
    Binary(op, a, b) => Binary(op, go(a), go(b))
    Call(name, args) => Call(name, args.map(go))
    Between(a, b, c) => Between(go(a), go(b), go(c))
    Case(b, arms, other) =>
      Case(b.map(go), arms.map(arm => (go(arm.0), go(arm.1))), go(other))
    _ => e
  }
}

///|
/// Whether an expression as JSON holds a subquery, which sqlite3ExprCompare
/// treats as different from every other expression (EP_xIsSelect).
fn json_has_subquery(j : Json) -> Bool {
  match j {
    Array([String("ScalarSelect" | "Exists" | "InSelect"), ..]) => true
    Array(items) => items.any(json_has_subquery)
    Object(fields) => fields.values().any(json_has_subquery)
    _ => false
  }
}

///|
/// Computes the windows over `contexts` and returns the rows in the order
/// SQLite produces them. `instances` holds the window functions in the order
/// SQLite's resolver meets them, result list first; an instance is unlinked
/// when it belongs to the copy of a result column that an ORDER BY term names.
///
/// SQLite links the windows that compare equal to the first linked one and
/// computes them over a subquery that holds every other window, deduplicated
/// by expression, and is sorted by that window's PARTITION BY and ORDER BY;
/// the subquery does the same with its own windows (sqlite3WindowRewrite).
/// Each level is therefore a stable sort of the order the next level left,
/// and the rows come out sorted by the first window. An unlinked copy of a
/// first-level window, or of a window with a subquery, which the subquery
/// never shares, is computed in the subquery and stored under `"$order:"` and
/// its identity.
fn compute_windows(
  instances : Array[(Expr, Bool)],
  contexts : Array[Evaluation],
  base : Evaluation,
) -> Array[Evaluation] raise SqlError {
  guard window_levels(instances, base) is Some(levels) else { return contexts }
  let mut rows = contexts
  for i = levels.length() - 1; i >= 0; i = i - 1 {
    let members = levels[i].1
    guard members[0].0 is Window(_, _, partitions, orders, _) else { continue }
    let sort = window_level_sort(partitions, orders)
    let collations = sort.map(o => {
      expression_collation(ordering_expression(o.expression), base)
    })
    // Ties keep the current order: sort_query_rows breaks them by position.
    let ranked = rows.mapi((at, ctx) => {
      output: [],
      context: { ..ctx, position: at, },
      keys: sort.map(o => evaluate(ordering_expression(o.expression), ctx)),
    })
    sort_query_rows(ranked, sort, collations)
    rows = ranked.mapi((at, row) => { ..row.context, position: at, })
    // Sorted rows hold each partition in one run, already in the level's
    // ORDER BY; each row keeps the ORDER BY values computed for the sort.
    let groups : Array[Array[QueryRow]] = []
    let width = partitions.length()
    for at, row in ranked {
      let same = at > 0 &&
        partitions
        .mapi((j, _) => {
          compare_stored(
            base.store,
            row.keys[j],
            ranked[at - 1].keys[j],
            collations[j],
          ) ==
          0
        })
        .all(v => v)
      let entry = {
        output: [],
        context: rows[at],
        keys: row.keys[width:].to_owned(),
      }
      if same {
        groups[groups.length() - 1].push(entry)
      } else {
        groups.push([entry])
      }
    }
    for instance in members {
      compute_window(
        instance.0,
        instance.1,
        groups,
        collations[width:].to_owned(),
        base,
      )
    }
  }
  rows
}

///|
/// The ORDER BY of the subquery that computes a level's windows: its
/// PARTITION BY ascending, then its ORDER BY (sqlite3WindowRewrite).
fn window_level_sort(
  partitions : Array[Expr],
  orders : Array[Ordering],
) -> Array[Ordering] {
  partitions.map(e => { expression: e, descending: false, }) + orders
}

///|
/// The ORDER BY of the innermost subquery of the window rewrite, which holds
/// the FROM, WHERE, GROUP BY and HAVING: the sort of the level computed
/// first. None when there is no window or that sort is empty.
fn innermost_window_sort(
  instances : Array[(Expr, Bool)],
  base : Evaluation,
) -> Array[Ordering]? {
  guard window_levels(instances, base) is Some(levels) &&
    levels[levels.length() - 1].1[0].0 is Window(_, _, partitions, orders, _) else {
    return None
  }
  let sort = window_level_sort(partitions, orders)
  if sort.is_empty() {
    None
  } else {
    Some(sort)
  }
}

///|
/// The window levels, outermost (the first linked window's) first, each with
/// its members and where each member's values are stored. None when no
/// window is linked.
fn window_levels(
  instances : Array[(Expr, Bool)],
  base : Evaluation,
) -> Array[(String, Array[(Expr, String)])]? {
  let keys = instances.mapi((i, instance) => {
    window_level_key(instance.0, base, i)
  })
  let mut main_key : String? = None
  for i, instance in instances {
    if instance.1 && instance.0 is Window(_, _, _, _, _) {
      main_key = Some(keys[i])
      break
    }
  }
  guard main_key is Some(main_key) else { return None }
  let main : Array[(Expr, String)] = []
  for i, instance in instances {
    let (e, linked) = instance
    guard linked && e is Window(_, _, _, _, _) else { continue }
    let identity = @json.to_json(e).stringify()
    if keys[i] == main_key && !main.any(m => m.1 == identity) {
      main.push((e, identity))
    }
  }
  let levels : Array[(String, Array[(Expr, String)])] = [(main_key, main)]
  let stored : Array[String] = main.map(m => m.1)
  for i, instance in instances {
    let (e, linked) = instance
    guard e is Window(_, _, _, _, _) else { continue }
    let key = keys[i]
    if linked && key == main_key {
      continue
    }
    let identity = @json.to_json(e).stringify()
    let storage = if main.any(m => m.1 == identity) ||
      (!linked && key.has_prefix("$subquery:")) {
      "$order:" + identity
    } else {
      identity
    }
    if stored.contains(storage) {
      continue
    }
    stored.push(storage)
    match levels[1:].iter().find_first(level => level.0 == key) {
      Some(level) => level.1.push((e, storage))
      None => levels.push((key, [(e, storage)]))
    }
  }
  Some(levels)
}

///|
/// `groups` are the partitions in window order, each row with its ORDER BY
/// values, which every member of a level shares.
fn compute_window(
  expression : Expr,
  storage : String,
  groups : Array[Array[QueryRow]],
  collations : Array[String],
  base : Evaluation,
) -> Unit raise SqlError {
  guard expression is Window(name, args, _, orders, frame) else { return }
  let (frame_kind, exclude) = window_frame_kind(frame.kind)
  for ranked in groups {
    fn peer(a : Int32, b : Int32) -> Bool {
      ranked[a].keys
      .mapi((i, v) => {
        compare_stored(base.store, v, ranked[b].keys[i], collations[i]) == 0
      })
      .all(v => v)
    }
    let mut dense = 0
    let mut rank = 0
    // The end of the current peer run, found once per run.
    let mut peer_end = 0
    for index, row in ranked {
      if index == 0 || !peer(index, index - 1) {
        dense += 1
        rank = index
        peer_end = index + 1
        while peer_end < ranked.length() && peer(index, peer_end) {
          peer_end += 1
        }
      }
      let here = row.context
      let n = ranked.length()
      let value = if name == "row_number" {
        Value::Integer((index + 1).to_int64())
      } else if name == "rank" {
        Integer((rank + 1).to_int64())
      } else if name == "dense_rank" {
        Integer(dense.to_int64())
      } else if name == "percent_rank" {
        Real(if n <= 1 { 0.0 } else { rank.to_double() / (n - 1).to_double() })
      } else if name == "cume_dist" {
        Real(peer_end.to_double() / n.to_double())
      } else if name == "ntile" {
        let buckets = window_offset(args[0], here)
        guard buckets > 0 else {
          fail("argument of ntile must be a positive integer")
        }
        let size = n / buckets
        let extra = n % buckets
        Integer(
          (if index < (size + 1) * extra {
            index / (size + 1) + 1
          } else {
            extra + (index - (size + 1) * extra) / size + 1
          }).to_int64(),
        )
      } else if name == "lag" || name == "lead" {
        let offset = if args.length() >= 2 {
          window_offset(args[1], here)
        } else {
          1
        }
        let target = index + (if name == "lag" { -offset } else { offset })
        if target >= 0 && target < n {
          evaluate(args[0], ranked[target].context)
        } else if args.length() == 3 {
          evaluate(args[2], here)
        } else {
          Null
        }
      } else {
        fn boundary(
          bound : WindowBound,
          finish : Bool,
        ) -> Int32 raise SqlError {
          match bound {
            UnboundedPreceding => 0
            UnboundedFollowing => n
            Current =>
              if frame_kind == "rows" {
                index + (if finish { 1 } else { 0 })
              } else if finish {
                peer_end
              } else {
                rank
              }
            Preceding(e) | Following(e) => {
              let sign = if bound is Preceding(_) { -1 } else { 1 }
              if frame_kind == "rows" {
                let amount = frame_rows_offset(e, base, finish)
                (index + sign * amount + (if finish { 1 } else { 0 }))
                .max(0)
                .min(n)
              } else if frame_kind == "groups" {
                let amount = frame_rows_offset(e, base, finish)
                let starts : Array[Int32] = [0]
                for j in 1..<n {
                  if !peer(j, j - 1) {
                    starts.push(j)
                  }
                }
                let target = dense -
                  1 +
                  sign * amount +
                  (if finish { 1 } else { 0 })
                if target < 0 {
                  0
                } else if target >= starts.length() {
                  n
                } else {
                  starts[target]
                }
              } else {
                guard orders.length() == 1 else {
                  fail(
                    "RANGE with offset PRECEDING/FOLLOWING requires one ORDER BY expression",
                  )
                }
                let amount = frame_range_offset(e, base, finish)
                let key = row.keys[0]
                if !(key is Integer(_) || key is Real(_)) {
                  return if finish { peer_end } else { rank }
                }
                let forward = sign ==
                  (if orders[0].descending { -1 } else { 1 })
                let target = arithmetic(
                  if forward {
                    "+"
                  } else {
                    "-"
                  },
                  key,
                  amount,
                )
                let mut position = 0
                while position < n {
                  let cmp = ordering_compare(
                    base.store,
                    orders[0],
                    ranked[position].keys[0],
                    target,
                    collations[0],
                  )
                  if cmp > 0 || (cmp == 0 && !finish) {
                    break
                  }
                  position += 1
                }
                position
              }
            }
          }
        }
        let start = boundary(frame.start, false)
        let end = if orders.is_empty() &&
          frame_kind == "range" &&
          frame.end is Current {
          n
        } else {
          boundary(frame.end, true)
        }
        // EXCLUDE removes the current row, its peers, or the peers but not
        // the row itself; without ORDER BY every row is a peer.
        let members = if exclude == "no others" {
          if end > start {
            ranked[start:end].to_owned()
          } else {
            []
          }
        } else {
          let kept = []
          for j in start..<end {
            let peer_row = j >= rank && j < peer_end
            let dropped = if exclude == "current row" {
              j == index
            } else if exclude == "group" {
              peer_row
            } else {
              peer_row && j != index
            }
            if !dropped {
              kept.push(ranked[j])
            }
          }
          kept
        }
        let members = if aggregate_predicate(args[0]) is Some(predicate) {
          // A window's FILTER is a result column of its input (windowAggStep
          // reads it with OP_Column), so its AND/OR is computed as a value.
          members.filter(entry => truth(evaluate(predicate, entry.context)) == 1)
        } else {
          members
        }
        if name == "first_value" || name == "last_value" || name == "nth_value" {
          let pos = if name == "first_value" {
            0
          } else if name == "last_value" {
            members.length() - 1
          } else {
            let n = window_offset(args[1], here)
            guard n > 0 else { fail("nth_value requires a positive integer") }
            n - 1
          }
          if pos < 0 || pos >= members.length() {
            Null
          } else {
            evaluate(args[0], members[pos].context)
          }
        } else {
          let values = members.map(entry => {
            args.mapi((i, e) => {
              let e = filter_input(e)
              {
                ..binding(
                  "$window" + i.to_string(),
                  if e is Star(_) {
                    Integer(1L)
                  } else {
                    evaluate(e, entry.context)
                  },
                ),
                collation: if e is Star(_) {
                  "binary"
                } else {
                  expression_collation(e, entry.context)
                },
              }
            })
          })
          evaluate_call(
            name,
            args.mapi((i, _) => Column("", "$window" + i.to_string())),
            {
              ..here,
              row: if values.is_empty() {
                args.mapi((i, _) => binding("$window" + i.to_string(), Null))
              } else {
                values[0]
              },
              group: Some(values),
            },
          )
        }
      }
      here.window_values[storage] = value
    }
  }
}
