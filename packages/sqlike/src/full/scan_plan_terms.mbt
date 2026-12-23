///|
/// `WhereTerm.eOperator` bits.
const PLAN_IN : Int32 = 0x1

///|
const PLAN_EQ : Int32 = 0x2

///|
const PLAN_LT : Int32 = 0x4

///|
const PLAN_LE : Int32 = 0x8

///|
const PLAN_GT : Int32 = 0x10

///|
const PLAN_GE : Int32 = 0x20

///|
const PLAN_IS : Int32 = 0x80

///|
const PLAN_ISNULL : Int32 = 0x100

///|
const PLAN_EQUIV : Int32 = 0x800

///|
/// `leftCursor` is not the scanned table.
const PLAN_NO_COLUMN : Int32 = -9

///|
/// A WHERE term as exprAnalyze leaves it.
priv struct ScanTerm {
  op : Int32
  /// `leftColumn` when `leftCursor` is the scanned table: -1 the rowid.
  left : Int32
  /// An enclosing SELECT's column on the left: its key.
  outer_left : String
  /// `prereqRight` holds the scanned table.
  right_self : Bool
  /// `prereqAll` holds it.
  self_used : Bool
  is_virtual : Bool
  parent : Int32
  vnull : Bool
  /// sqlite3ExprCompareCollSeq, the left's collation for IN.
  collation : String
  /// The affinity the right operand compares with, "" none.
  right_affinity : String
  /// The left operand's affinity, for sqlite3IndexAffinityOk.
  left_affinity : String
  /// The right operand when it is a column: its `PlanScope::key`.
  right_key : String
  /// `pExpr->pRight` is an integer from -1 to 1 (sqlite3ExprIsInteger).
  small : Bool
  /// estLikePatternLength of an infix LIKE / GLOB base term.
  like_size : Int32
  /// The length of an IN list, -1 an IN (SELECT).
  in_list : Int32
  /// The columns of the scanned table it reads outside subqueries.
  columns : Array[Int32]
}

///|
priv enum PlanRef {
  Ours(Int32)
  Inner
  Outer(String)
}

///|
/// A subquery's own names.
priv struct PlanInner {
  qualifiers : Array[String]
  columns : Array[String]
  unknown : Bool
  labels : Array[String]
}

///|
priv struct PlanScope {
  store : Store
  table : Table
  qualifier : String
  ipk : Int32
  /// The scanned table's row template, and the enclosing SELECTs' rows.
  ctx : Evaluation
  /// `colUsed`.
  used : Array[Bool]
  /// Whether the resolver folds IS [NOT] NULL here: in a WHERE, and in the
  /// WHERE of a subquery of one.
  folding : Ref[Bool]
  /// The table's indexes as the planner sees them.
  indexes : Array[PlanIndex]
  /// Counts each column reference into `refs` while set.
  counting : Ref[Bool]
  refs : Map[String, Int32]
}

///|
fn PlanScope::resolve(
  self : PlanScope,
  inner : Array[PlanInner],
  qualifier : String,
  name : String,
) -> PlanRef raise SqlError {
  let key = identifier(name)
  let scope = identifier(qualifier)
  let ours = qualifier == "" || scope == identifier(self.qualifier)
  let mut own : Int32? = None
  if ours {
    for i, c in self.table.columns {
      if identifier(c.name) == key {
        own = Some(if i == self.ipk { -1 } else { i })
        break
      }
    }
    if own is None &&
      !self.table.without_rowid &&
      ["rowid", "_rowid_", "oid"].contains(key) {
      own = Some(-1)
    }
  }
  let mut i = inner.length() - 1
  while i >= 0 {
    let s = inner[i]
    if qualifier != "" {
      if s.qualifiers.contains(scope) {
        return Inner
      }
    } else {
      if s.columns.contains(key) {
        return Inner
      }
      guard !s.unknown else { fail("unknown subquery column") }
      if s.labels.contains(key) {
        // An AS name hides an outer column only where SQLite reads AS names.
        guard own is None else { fail("ambiguous subquery name") }
        return Inner
      }
    }
    i -= 1
  }
  if own is Some(column) {
    return Ours(column)
  }
  guard qualifier == "" || !ours else { fail("no such column") }
  for level, row in self.ctx.outer {
    if find_binding(row, qualifier, name) is Some(b) {
      guard !b.pseudo else { fail("trigger row") }
      return Outer(
        level.to_string() +
        ":" +
        identifier(b.qualifier) +
        "." +
        identifier(b.name),
      )
    }
  }
  fail("unresolved column")
}

///|
/// Whether `e` reads the scanned table, also in a subquery, marking `colUsed`.
/// `direct` gathers the columns read outside subqueries (`inner` empty).
fn PlanScope::usage(
  self : PlanScope,
  e : Expr,
  inner : Array[PlanInner],
  direct : Array[Int32],
) -> Bool raise SqlError {
  match e {
    Literal(_) | Parameter(_) | CurrentTime(_) => false
    TruthLiteral(_) => {
      guard !self.table.columns.any(c => {
        let k = identifier(c.name)
        k == "true" || k == "false"
      }) else {
        fail("TRUE / FALSE column")
      }
      false
    }
    Column(q, n) =>
      match self.resolve(inner, q, n) {
        Ours(column) => {
          if column >= 0 {
            self.used[column] = true
          }
          if inner.is_empty() && !direct.contains(column) {
            direct.push(column)
          }
          self.count("our:" + column.to_string())
          true
        }
        Outer(key) => {
          self.count(key)
          false
        }
        Inner => false
      }
    Star(q) => {
      if inner.is_empty() &&
        (q == "" || identifier(q) == identifier(self.qualifier)) {
        for i, _ in self.table.columns {
          if i != self.ipk {
            self.used[i] = true
            if !direct.contains(i) {
              direct.push(i)
            }
          }
        }
        return true
      }
      guard !inner.is_empty() &&
        (q == "" || inner.last().unwrap().qualifiers.contains(identifier(q))) else {
        fail("star")
      }
      false
    }
    Binary("is", x, Literal(Null)) | Binary("is not", x, Literal(Null)) if self.folding.val &&
      self.foldable(x, inner) => {
      // The resolver makes the test 0 or 1; its column stays in `colUsed`.
      // A nested SELECT folds only in a WHERE of a WHERE, unknown here.
      guard self.ctx.outer.is_empty() && self.ctx.depth == 0 else {
        fail("NOT NULL folding in a subquery")
      }
      let counting = self.counting.val
      self.counting.val = false
      ignore(self.usage(x, inner, []))
      self.counting.val = counting
      false
    }
    // The parser makes `x IN ()` a constant and drops `x`.
    Call("in", [_]) => false
    // count(*) reads no column.
    Call("count", [Star(_)]) => false
    Unary(_, x) | Collate(x, _) | Cast(x, _) => self.usage(x, inner, direct)
    Binary(_, a, b) => {
      let x = self.usage(a, inner, direct)
      self.usage(b, inner, direct) || x
    }
    Between(x, a, b) => {
      let u = self.usage(x, inner, direct)
      let v = self.usage(a, inner, direct)
      self.usage(b, inner, direct) || u || v
    }
    Call(name, args) => {
      guard !name.has_prefix("$") ||
        name == "$distinct" ||
        name == "$nulls-first" ||
        name == "$nulls-last" else {
        fail("internal call")
      }
      let mut found = false
      for a in args {
        if self.usage(a, inner, direct) {
          found = true
        }
      }
      found
    }
    Case(base, arms, otherwise) => {
      let mut found = match base {
        Some(b) => self.usage(b, inner, direct)
        None => false
      }
      for arm in arms {
        if self.usage(arm.0, inner, direct) {
          found = true
        }
        if self.usage(arm.1, inner, direct) {
          found = true
        }
      }
      self.usage(otherwise, inner, direct) || found
    }
    InSelect(x, s) => {
      let u = self.usage(x, inner, direct)
      self.selection_usage(s, inner) || u
    }
    ScalarSelect(s) | Exists(s) => self.selection_usage(s, inner)
    RowNumber(orders) => {
      let mut found = false
      for o in orders {
        if self.usage(o.expression, inner, direct) {
          found = true
        }
      }
      found
    }
    Window(_, args, partitions, orders, _) => {
      let mut found = false
      for e in args + partitions + orders.map(o => o.expression) {
        if self.usage(e, inner, direct) {
          found = true
        }
      }
      found
    }
  }
}

///|
fn PlanScope::selection_usage(
  self : PlanScope,
  s : Selection,
  inner : Array[PlanInner],
) -> Bool raise SqlError {
  guard s.ctes.is_empty() && s.compound is None else {
    fail("subquery with WITH or a compound")
  }
  let qualifiers = []
  let columns = []
  let mut unknown = false
  for source in s.sources {
    qualifiers.push(identifier(source.qualifier))
    let key = identifier(source.name)
    let table = if self.ctx.ctes.contains(key) {
      None
    } else {
      self.store.tables.iter().find_first(t => matches_identifier(t.name, key))
    }
    match table {
      Some(t) => {
        for c in t.columns {
          columns.push(identifier(c.name))
        }
        if !t.without_rowid {
          for name in ["rowid", "_rowid_", "oid"] {
            columns.push(name)
          }
        }
      }
      None => unknown = true
    }
  }
  let labels = s.projections
    .filter(p => p.explicit_label)
    .map(p => identifier(p.label))
  let nested = inner + [{ qualifiers, columns, unknown, labels, }]
  let folding = self.folding.val
  let mut found = self.usage(s.predicate, nested, [])
  self.folding.val = false
  let parts = s.projections.map(p => p.expression) +
    s.sources.map(source => source.on) +
    [s.having, s.limit, s.offset] +
    s.groups +
    s.orders.map(o => o.expression)
  for part in parts {
    if self.usage(part, nested, []) {
      found = true
    }
  }
  self.folding.val = folding
  found
}

///|
fn PlanScope::count(self : PlanScope, key : String) -> Unit {
  if self.counting.val {
    self.refs[key] = self.refs.get(key).unwrap_or(0) + 1
  }
}

///|
/// Whether sqlite3ExprCanBeNull says `e` is never NULL, where it is known.
fn PlanScope::foldable(
  self : PlanScope,
  e : Expr,
  inner : Array[PlanInner],
) -> Bool raise SqlError {
  match e {
    Unary("+", x) | Unary("-", x) => self.foldable(x, inner)
    Literal(Integer(_))
    | Literal(Real(_))
    | Literal(Text(_))
    | Literal(Blob(_)) => true
    Column(q, n) =>
      match self.resolve(inner, q, n) {
        Ours(column) => column < 0 || plan_column_not_null(self.table, column)
        // Whether another table's test folds changes nothing this scan
        // reads of the term.
        _ => false
      }
    _ => false
  }
}

///|
/// sqlite3ExprIsInteger without bound values: an integer from -1 to 1.
fn plan_small_integer(e : Expr) -> Bool {
  match e {
    Unary("+", x) | Unary("-", x) => plan_small_integer(x)
    Literal(Integer(v)) => v >= -1L && v <= 1L
    _ => false
  }
}

///|
/// sqlite3ExprIsConstant as the parser applies it to `x IN (y)`: no column,
/// name, subquery or function SQLite does not treat as constant.
fn plan_parse_constant(e : Expr) -> Bool {
  match e {
    Literal(_) | Parameter(_) | CurrentTime(_) => true
    Unary(_, x) | Collate(x, _) | Cast(x, _) => plan_parse_constant(x)
    Binary(_, a, b) => plan_parse_constant(a) && plan_parse_constant(b)
    Between(x, a, b) =>
      plan_parse_constant(x) && plan_parse_constant(a) && plan_parse_constant(b)
    Case(base, arms, otherwise) =>
      base.map(plan_parse_constant).unwrap_or(true) &&
      arms.all(arm => plan_parse_constant(arm.0) && plan_parse_constant(arm.1)) &&
      plan_parse_constant(otherwise)
    Call(name, args) =>
      !name.has_prefix("$") &&
      !volatile_function(name) &&
      !aggregate_name(name, args.length()) &&
      args.all(plan_parse_constant)
    _ => false
  }
}

///|
/// estLikePatternLength over a pattern: the longest string literal's bytes
/// that are not wildcards.
fn plan_pattern_size(e : Expr, like : Bool) -> Int32 raise SqlError {
  match e {
    Literal(Text(s)) => {
      let bytes = @utf8.encode(s)
      let mut size = 0
      let mut i = 0
      while i < bytes.length() {
        let c = bytes[i].to_int()
        i += 1
        if !like && c == '['.to_int() {
          if i < bytes.length() {
            i += 1
          }
          while i < bytes.length() && bytes[i].to_int() != ']'.to_int() {
            i += 1
          }
        } else if like {
          if c != '%'.to_int() && c != '_'.to_int() {
            size += 1
          }
        } else if c != '*'.to_int() && c != '?'.to_int() {
          size += 1
        }
      }
      size
    }
    Literal(_)
    | Parameter(_)
    | CurrentTime(_)
    | TruthLiteral(_)
    | Column(_, _)
    | Star(_) => 0
    Unary(_, x) | Collate(x, _) | Cast(x, _) => plan_pattern_size(x, like)
    Binary(_, a, b) =>
      plan_pattern_size(a, like).max(plan_pattern_size(b, like))
    Between(x, a, b) =>
      plan_pattern_size(x, like)
      .max(plan_pattern_size(a, like))
      .max(plan_pattern_size(b, like))
    Call(_, args) => {
      let mut size = 0
      for a in args {
        size = size.max(plan_pattern_size(a, like))
      }
      size
    }
    Case(base, arms, otherwise) => {
      let mut size = match base {
        Some(b) => plan_pattern_size(b, like)
        None => 0
      }
      for arm in arms {
        size = size
          .max(plan_pattern_size(arm.0, like))
          .max(plan_pattern_size(arm.1, like))
      }
      size.max(plan_pattern_size(otherwise, like))
    }
    _ => fail("subquery in a pattern")
  }
}

///|
/// A LIKE or GLOB whose pattern SQLite's LIKE optimization could read: a
/// bound value, or a string with a character before its first wildcard.
fn plan_like_prefix(pattern : Expr, like : Bool) -> Bool {
  let p = match pattern {
    Collate(x, _) => x
    _ => pattern
  }
  match p {
    Parameter(_) => true
    Literal(Text(s)) =>
      match s.get_char(0) {
        Some(c) =>
          if like {
            c != '%' && c != '_'
          } else {
            c != '*' && c != '?' && c != '['
          }
        None => false
      }
    _ => false
  }
}

///|
fn plan_numeric_affinity(affinity : String) -> Bool {
  affinity == "numeric" || affinity == "integer" || affinity == "real"
}

///|
/// `operatorMask` of a comparison.
fn plan_operator(op : String) -> Int32 {
  match op {
    "=" | "==" => PLAN_EQ
    "<" => PLAN_LT
    "<=" => PLAN_LE
    ">" => PLAN_GT
    ">=" => PLAN_GE
    "is" => PLAN_IS
    _ => 0
  }
}

///|
/// The operator of a comparison with its operands swapped (exprCommute).
fn plan_commute(op : String) -> String {
  match op {
    "<" => ">"
    "<=" => ">="
    ">" => "<"
    ">=" => "<="
    _ => op
  }
}

///|
/// A term that is no constraint: `eOperator` 0.
fn PlanScope::plain(self : PlanScope, e : Expr) -> ScanTerm raise SqlError {
  let columns = []
  let used = self.usage(e, [], columns)
  {
    op: 0,
    left: PLAN_NO_COLUMN,
    outer_left: "",
    right_self: false,
    self_used: used,
    is_virtual: false,
    parent: -1,
    vnull: false,
    collation: "binary",
    right_affinity: "",
    left_affinity: "",
    right_key: "",
    small: false,
    like_size: 0,
    in_list: 0,
    columns,
  }
}

///|
/// The column exprMightBeIndexed finds in an operand, COLLATE skipped: the
/// scanned table's (-1 its rowid), or an enclosing SELECT's by its key.
fn PlanScope::operand(
  self : PlanScope,
  e : Expr,
) -> (Int32, String)? raise SqlError {
  match skip_collations(e) {
    Column(q, n) =>
      match self.resolve([], q, n) {
        Ours(column) => Some((column, ""))
        Outer(key) => Some((PLAN_NO_COLUMN, key))
        Inner => None
      }
    _ => None
  }
}

///|
/// termIsEquivalence: `l = r` or `l IS r` between two columns without
/// COLLATE, of the same affinity or both numeric, and the same collation.
fn PlanScope::equivalent(
  self : PlanScope,
  l : Expr,
  r : Expr,
) -> Bool raise SqlError {
  guard l is Column(_, _) && r is Column(_, _) else { return false }
  let a = expression_affinity(l, self.ctx)
  let b = expression_affinity(r, self.ctx)
  guard a == b || (plan_numeric_affinity(a) && plan_numeric_affinity(b)) else {
    return false
  }
  expression_collation(l, self.ctx) == expression_collation(r, self.ctx)
}

///|
/// One base term as exprAnalyze reads it. The virtual terms it adds go to
/// `extra`, children naming `index` as their parent.
fn PlanScope::analyze(
  self : PlanScope,
  e : Expr,
  folding : Bool,
  index : Int32,
  extra : Array[ScanTerm],
) -> ScanTerm raise SqlError {
  self.folding.val = folding
  match e {
    // whereClauseInsert reads a likelihood and looks through COLLATE.
    Collate(_, _)
    | Call("likely", _)
    | Call("unlikely", _)
    | Call("likelihood", _) => fail("COLLATE or likelihood around a WHERE term")
    _ => self.term(e, index, extra)
  }
}

///|
/// exprAnalyze of a term; `index` is the parent its children name, -2 for a
/// virtual term (only base parents matter).
fn PlanScope::term(
  self : PlanScope,
  e : Expr,
  index : Int32,
  extra : Array[ScanTerm],
) -> ScanTerm raise SqlError {
  match e {
    Call("in", [_]) => self.plain(e)
    // The parser makes `x IN (y)` of a constant `y` into `x = +y`.
    Call("in", [x, y]) if plan_parse_constant(y) =>
      self.term(Binary("=", x, Unary("+", y)), index, extra)
    Binary("is", x, Literal(Null)) => self.null_test(e, x, true, index, extra)
    Binary("is not", x, Literal(Null)) =>
      self.null_test(e, x, false, index, extra)
    // `x IS TRUE` is TK_TRUTH.
    Binary("is", _, TruthLiteral(_)) => self.plain(e)
    Binary(op, l, r) if plan_operator(op) != 0 =>
      self.comparison(e, op, l, r, index, extra)
    Call("in", [x, .. items]) => {
      let t = self.plain(e)
      let right = []
      let mut right_self = false
      for item in items {
        if self.usage(item, [], right) {
          right_self = true
        }
      }
      self.in_term(t, x, right_self, "", items.length())
    }
    InSelect(x, s) => {
      let t = self.plain(e)
      let affinity = selection_template(
          subquery_metadata_selection(s),
          self.ctx.nested(),
        )[0].affinity
      self.in_term(t, x, self.selection_usage(s, []), affinity, -1)
    }
    Between(x, a, b) => {
      let t = self.plain(e)
      for bound in [Binary(">=", x, a), Binary("<=", x, b)] {
        // The child is inserted before its own analysis adds its copy.
        let slot = extra.length()
        extra.push(t)
        let child = self.term(bound, -2, extra)
        extra[slot] = { ..child, is_virtual: true, parent: index, }
      }
      t
    }
    Binary("or", _, _) => {
      let t = self.plain(e)
      // exprAnalyzeOrTerm can make an IN or OR-index terms of it.
      guard !t.self_used else { fail("OR term") }
      t
    }
    Binary("like", x, p) => {
      self.like_check(x, p, true)
      { ..self.plain(e), like_size: plan_pattern_size(p, true), }
    }
    Call("like", [p, x]) => {
      self.like_check(x, p, true)
      self.plain(e)
    }
    // An infix LIKE with ESCAPE or GLOB parses the same as the function:
    // only the infix form lowers the estimate by its pattern.
    Call("like", [p, x, _]) | Call("glob", [p, x]) => {
      let like = e is Call("like", _)
      self.like_check(x, p, like)
      guard plan_pattern_size(p, like) == 0 else {
        fail("LIKE ESCAPE or GLOB with a pattern")
      }
      self.plain(e)
    }
    Call("regexp", _) | Call("match", _) => fail("REGEXP or MATCH")
    _ => self.plain(e)
  }
}

///|
/// A comparison: the term, and the commuted copy when both sides are
/// columns (the right one alone: commuted in place).
fn PlanScope::comparison(
  self : PlanScope,
  e : Expr,
  op : String,
  l : Expr,
  r : Expr,
  index : Int32,
  extra : Array[ScanTerm],
) -> ScanTerm raise SqlError {
  let columns = []
  let left_self = self.usage(l, [], columns)
  let right_self = self.usage(r, [], columns)
  // opMask: WO_EQUIV alone when both sides read the scanned table.
  let all = !(left_self && right_self)
  let base : ScanTerm = {
    ..self.plain(e),
    self_used: left_self || right_self,
    right_self,
    collation: comparison_collation(l, r, self.ctx),
    columns,
  }
  let left = self.operand(l)
  let right = self.operand(r)
  let mut term = base
  if left is Some((column, key)) {
    term = {
      ..term,
      op: if all {
        plan_operator(op)
      } else {
        0
      },
      left: column,
      outer_left: key,
      right_affinity: expression_affinity(r, self.ctx),
      left_affinity: expression_affinity(l, self.ctx),
      right_key: self.key(r),
      small: plan_small_integer(r),
    }
  }
  guard right is Some((column, key)) else { return term }
  let swapped = plan_commute(op)
  let commuted : ScanTerm = {
    ..base,
    op: if all {
      plan_operator(swapped)
    } else {
      0
    },
    left: column,
    outer_left: key,
    right_self: left_self,
    right_affinity: expression_affinity(l, self.ctx),
    left_affinity: expression_affinity(r, self.ctx),
    right_key: self.key(l),
    small: plan_small_integer(l),
  }
  guard left is Some(_) else { return commuted }
  let equivalence = (op == "=" || op == "==" || op == "is") &&
    self.equivalent(l, r)
  let bit = if equivalence { PLAN_EQUIV } else { 0 }
  extra.push({
    ..commuted,
    op: commuted.op | bit,
    is_virtual: true,
    parent: index,
  })
  { ..term, op: term.op | bit, }
}

///|
/// The key whereScanNext tells a column by: the scanned table's, or an
/// enclosing SELECT's. "" for anything else.
fn PlanScope::key(self : PlanScope, e : Expr) -> String raise SqlError {
  match e {
    Column(q, n) =>
      match self.resolve([], q, n) {
        Ours(column) => plan_column_key(column)
        Outer(key) => key
        Inner => ""
      }
    _ => ""
  }
}

///|
fn plan_column_key(column : Int32) -> String {
  "our:" + column.to_string()
}

///|
/// The key of a term's left column (`leftCursor`, `leftColumn`).
fn ScanTerm::left_key(self : ScanTerm) -> String {
  if self.outer_left != "" {
    self.outer_left
  } else if self.left != PLAN_NO_COLUMN {
    plan_column_key(self.left)
  } else {
    ""
  }
}

///|
/// An IN term: a constraint when its left is a column.
fn PlanScope::in_term(
  self : PlanScope,
  t : ScanTerm,
  x : Expr,
  right_self : Bool,
  affinity : String,
  count : Int32,
) -> ScanTerm raise SqlError {
  let left_self = self.usage(x, [], [])
  guard self.operand(x) is Some((column, key)) else { return t }
  {
    ..t,
    op: if left_self && right_self {
      0
    } else {
      PLAN_IN
    },
    left: column,
    outer_left: key,
    right_self,
    collation: expression_collation(x, self.ctx),
    right_affinity: affinity,
    left_affinity: expression_affinity(x, self.ctx),
    in_list: count,
  }
}

///|
/// `x IS NULL` (TK_ISNULL) or `x IS NOT NULL` (TK_NOTNULL).
fn PlanScope::null_test(
  self : PlanScope,
  e : Expr,
  x : Expr,
  is_null : Bool,
  index : Int32,
  extra : Array[ScanTerm],
) -> ScanTerm raise SqlError {
  if self.folding.val && self.foldable(x, []) {
    // The resolver's NOT NULL strength reduction: a constant.
    guard self.ctx.outer.is_empty() && self.ctx.depth == 0 else {
      fail("NOT NULL folding in a subquery")
    }
    return self.plain(e)
  }
  let t = self.plain(e)
  if is_null {
    if self.foldable(skip_collations(x), []) {
      // exprAnalyze makes it FALSE with no prerequisites.
      return { ..t, self_used: false, }
    }
    match self.operand(x) {
      Some((column, key)) =>
        { ..t, op: PLAN_ISNULL, left: column, outer_left: key, }
      None => t
    }
  } else {
    // `x > NULL`, TERM_VNULL, for a column other than a rowid.
    let column = match x {
      Column(q, n) =>
        match self.resolve([], q, n) {
          Ours(c) => if c >= 0 { Some((c, "")) } else { None }
          // Whether it is a rowid, which has no `x > NULL`, is unknown.
          Outer(_) => fail("IS NOT NULL of an enclosing column")
          Inner => None
        }
      _ => None
    }
    if column is Some((c, key)) {
      extra.push({
        ..t,
        op: PLAN_GT,
        left: c,
        outer_left: key,
        is_virtual: true,
        parent: index,
        vnull: true,
        collation: expression_collation(x, self.ctx),
        left_affinity: expression_affinity(x, self.ctx),
      })
    }
    t
  }
}

///|
/// Gives up where the LIKE optimization may add virtual terms (isLikeOrGlob):
/// a column of TEXT affinity on the left of a pattern that may start with a
/// character that is not a wildcard.
fn PlanScope::like_check(
  self : PlanScope,
  x : Expr,
  pattern : Expr,
  like : Bool,
) -> Unit raise SqlError {
  guard plan_like_prefix(pattern, like) && x is Column(_, _) else { return }
  guard expression_affinity(x, self.ctx) == "text" else { return }
  fail("LIKE optimization")
}

///|
/// The WHERE terms of `select` in SQLite's WhereClause order: the AND terms,
/// then the virtual terms exprAnalyze adds, analysing from the last term.
/// `folded` counts the leading terms that the resolver read in WHERE (the rest
/// moved from HAVING).
fn PlanScope::terms(
  self : PlanScope,
  predicates : Array[Expr],
  folded : Int32,
) -> Array[ScanTerm] raise SqlError {
  self.constant_propagation(predicates, folded)
  let extra : Array[Array[ScanTerm]] = []
  for _ in predicates {
    extra.push([])
  }
  let n = predicates.length()
  // Base terms first, so virtual terms can name their parent's index.
  let terms = []
  for i, e in predicates {
    terms.push(self.analyze(e, i < folded, i, extra[i]))
  }
  self.folding.val = false
  // exprAnalyze runs from the last term back and appends as it goes.
  let mut i = n - 1
  while i >= 0 {
    for t in extra[i] {
      terms.push(t)
    }
    i -= 1
  }
  // An equivalence reaches the IN an OR of equalities can make
  // (exprAnalyzeOrTerm), which is not modelled.
  guard !terms.any(t => (t.op & PLAN_EQUIV) != 0) ||
    !predicates.any(e => e is Binary("or", _, _)) else {
    fail("equivalence and OR")
  }
  terms
}

///|
/// Gives up where SQLite propagates a constant through the WHERE
/// (propagateConstants): a WHERE of AND terms with `column = constant`
/// whose column is read anywhere else in it.
fn PlanScope::constant_propagation(
  self : PlanScope,
  predicates : Array[Expr],
  folded : Int32,
) -> Unit raise SqlError {
  guard folded >= 2 else { return }
  let keys = []
  for i in 0..<folded {
    if predicates[i] is Binary("=" | "==", l, r) {
      for pair in [(l, r), (r, l)] {
        if pair.0 is Column(q, n) && plan_no_columns(pair.1) {
          match self.resolve([], q, n) {
            Ours(c) => keys.push("our:" + c.to_string())
            Outer(key) => keys.push(key)
            Inner => ()
          }
        }
      }
    }
  }
  guard !keys.is_empty() else { return }
  self.refs.clear()
  self.counting.val = true
  for i in 0..<folded {
    self.folding.val = true
    ignore(self.usage(predicates[i], [], []))
  }
  self.counting.val = false
  self.folding.val = false
  for key in keys {
    guard self.refs.get(key).unwrap_or(0) <= 1 else {
      fail("constant propagation")
    }
  }
}

///|
/// No column, name or subquery: what propagateConstants might take for a
/// constant.
fn plan_no_columns(e : Expr) -> Bool {
  match e {
    Literal(_) | Parameter(_) | CurrentTime(_) | TruthLiteral(_) => true
    Unary(_, x) | Collate(x, _) | Cast(x, _) => plan_no_columns(x)
    Binary(_, a, b) => plan_no_columns(a) && plan_no_columns(b)
    Between(x, a, b) =>
      plan_no_columns(x) && plan_no_columns(a) && plan_no_columns(b)
    Case(base, arms, otherwise) =>
      base.map(plan_no_columns).unwrap_or(true) &&
      arms.all(arm => plan_no_columns(arm.0) && plan_no_columns(arm.1)) &&
      plan_no_columns(otherwise)
    Call(_, args) => args.all(plan_no_columns)
    _ => false
  }
}
