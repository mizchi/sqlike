///|
/// How SQLite tests a WHERE (sqlite3WhereBegin). The WHERE is split into its
/// top-level AND terms (whereSplit). A term that reads no column of this
/// SELECT's FROM, holds no subquery and calls no volatile function is tested
/// once before the scan, in order, and the first that fails ends the scan
/// before any row is read; without a FROM every term is. The other terms are
/// tested on each row.
priv struct WherePlan {
  constants : Array[Expr]
  /// For each constant term, whether SQLite's constant propagation fixes
  /// columns of the FROM in it: the term reads them through `$fixed`.
  fixed : Array[Bool]
  terms : Array[Expr]
  /// SQLite's order of the row terms is known: it scans one table without an
  /// index and tests the terms in clause order, so a row stops at the first
  /// that fails. Otherwise (a join, an index, a term holding a subquery) every
  /// term is tested, which reads at least the terms SQLite tests on the row
  /// whatever its plan.
  ordered : Bool
}

///|
fn where_split(e : Expr, terms : Array[Expr]) -> Unit {
  match e {
    Binary("and", a, b) => {
      where_split(a, terms)
      where_split(b, terms)
    }
    // whereSplit looks through COLLATE and likely().
    Collate(x, _)
    | Call("likely", [x])
    | Call("unlikely", [x])
    | Call("likelihood", [x, _]) if x is Binary("and", _, _) =>
      where_split(x, terms)
    _ => terms.push(e)
  }
}

///|
/// Whether every WHERE term holds for the row. Each term is tested the way
/// SQLite tests one, and every term is tested even after one fails: which
/// terms SQLite tests on a row depends on its plan. An outer join's ON passes
/// `literals=false`.
fn where_holds(
  e : Expr,
  ctx : Evaluation,
  literals~ : Bool = true,
) -> Bool raise SqlError {
  guard e is Binary("and", _, _) else { return holds(e, ctx, literals~) }
  let terms = []
  where_split(e, terms)
  let mut ok = true
  for term in terms {
    if !holds(term, ctx, literals~) {
      ok = false
    }
  }
  ok
}

///|
/// The plan of a WHERE over `ctx.row`, the template of the SELECT's FROM.
/// `scan` is the table SQLite scans when the FROM is one table it reads in
/// rowid or primary-key order; the plan is ordered only then. A SELECT
/// `propagate`s constants into its terms, an UPDATE or DELETE does not.
fn where_plan(
  predicate : Expr,
  ctx : Evaluation,
  scan : Table?,
  propagate~ : Bool = false,
) -> WherePlan raise SqlError {
  let split = []
  where_split(predicate, split)
  // Only a SELECT with a FROM propagates.
  let columns = if CAP_QUERY_SOURCE &&
    propagate &&
    predicate is Binary("and", _, _) &&
    scan is Some(table) {
    propagated_columns(predicate, split, ctx, table)
  } else {
    []
  }
  let constants = []
  let fixed = []
  let terms = []
  let memo = Array::make(ctx.row.length(), None)
  for i, term in split {
    let reads = []
    // Without a FROM, a written table or a trigger no WHERE reads a row.
    if !(CAP_QUERY_SOURCE ||
      CAP_STATEMENT_INSERT ||
      CAP_STATEMENT_UPDATE ||
      CAP_STATEMENT_DELETE ||
      FEATURE_TRIGGERS) ||
      ctx.row.is_empty() ||
      (!has_subquery(term) && constant_term(term, ctx, columns~, own=i, reads~)) {
      constants.push(
        // Only constant propagation, in a SELECT with a FROM, fixes a read.
        if !CAP_QUERY_SOURCE || reads.is_empty() {
          term
        } else {
          fix_reads(term, ctx, columns, memo)
        },
      )
      fixed.push(!reads.is_empty())
    } else {
      terms.push(term)
    }
  }
  // A term holding a subquery waits for the others when the subquery reads
  // an outer column (TERM_VARSELECT); such a term keeps every term tested.
  let ordered = scan is Some(table) &&
    !secondary_indexed(ctx.store, table) &&
    !terms.any(has_subquery)
  { constants, fixed, terms, ordered, }
}

///|
/// Test the hoisted terms once, before the scan.
fn WherePlan::constants_hold(
  plan : WherePlan,
  ctx : Evaluation,
) -> Bool raise SqlError {
  for i, term in plan.constants {
    // A term constant propagation fixes computes each fixed column's constant
    // when it reads the column, once for each test (`$fixed`).
    let ctx = if plan.fixed[i] {
      { ..ctx, window_values: ctx.window_values.copy(), }
    } else {
      ctx
    }
    if !holds(term, ctx) {
      return false
    }
  }
  true
}

///|
fn WherePlan::row_holds(
  plan : WherePlan,
  ctx : Evaluation,
) -> Bool raise SqlError {
  let mut ok = true
  for term in plan.terms {
    if !holds(term, ctx) {
      if plan.ordered {
        return false
      }
      ok = false
    }
  }
  ok
}

///|
/// Whether a term reads nothing of the row: every column it names resolves
/// outside the SELECT or is one of the `columns` constant propagation fixes
/// (not in the term `own` that fixes it), and it calls no function whose
/// value changes between calls (SQLite tests such a term on each row).
/// Anything unknown reads the row; `$fixed` reads nothing. The fixed columns
/// it reads go to `reads`.
/// A column of BLOB affinity is fixed only as an operand of a comparison,
/// the right one when the left has no TEXT affinity (bHasAffBlob).
fn constant_term(
  e : Expr,
  ctx : Evaluation,
  columns~ : Array[(Expr, Int32)?] = [],
  own~ : Int32 = -1,
  reads~ : Array[Int32] = [],
  operand~ : Bool = false,
) -> Bool raise SqlError {
  fn go(x : Expr, operand : Bool) -> Bool raise SqlError {
    constant_term(x, ctx, columns~, own~, reads~, operand~)
  }

  let operands = match e {
    Literal(_) | Parameter(_) | CurrentTime(_) | Call("$fixed", _) =>
      return true
    Column(q, n) =>
      return match find_binding(ctx.row, q, n) {
        None => find_context(ctx, q, n) is Some(_)
        Some(_) if columns.is_empty() => false
        Some(b) => {
          let i = ctx.row
            .search_by(x => x.qualifier == b.qualifier && x.name == b.name)
            .unwrap_or(-1)
          guard i >= 0 &&
            i < columns.length() &&
            columns[i] is Some((_, term)) &&
            term != own &&
            (operand || b.affinity != "blob") else {
            return false
          }
          // Its constant reads no column but fixed ones (propagated_columns).
          reads.push(i)
          true
        }
      }
    TruthLiteral(v) => {
      // TRUE and FALSE name a column of that name first.
      let name = if v { "true" } else { "false" }
      return find_binding(ctx.row, "", name) is None ||
        go(Column("", name), operand)
    }
    Binary("=" | "==" | "<" | "<=" | ">" | ">=" | "is", a, b) =>
      return go(a, true) &&
        go(
          b,
          !(b is (Column(_, _) | TruthLiteral(_))) ||
          (expression_affinity(a, ctx) catch { _ => "" }) != "text",
        )
    Unary(_, x) | Collate(x, _) | Cast(x, _) => [x]
    Binary(_, a, b) => [a, b]
    Between(x, a, b) => [x, a, b]
    Case(base, arms, otherwise) => {
      let all = base.map(x => [x]).unwrap_or([])
      for arm in arms {
        all.push(arm.0)
        all.push(arm.1)
      }
      all.push(otherwise)
      all
    }
    Call(name, args) if !name.has_prefix("$") && !volatile_function(name) =>
      args
    _ => return false
  }
  for x in operands {
    if !go(x, false) {
      return false
    }
  }
  true
}

///|
/// A constant term with each column constant propagation fixes in it read
/// through `$fixed`: the column's index in `ctx.row`, the column, and its
/// constant, its own fixed columns read the same way. As in SQLite, the
/// constant is computed only when the term reads the column. Each column's
/// `$fixed` is built once and shared, however many terms and constants read it.
fn fix_reads(
  e : Expr,
  ctx : Evaluation,
  columns : Array[(Expr, Int32)?],
  memo : Array[Expr?],
) -> Expr {
  fn go(x : Expr) -> Expr {
    fix_reads(x, ctx, columns, memo)
  }

  let (q, n) = match e {
    Column(q, n) => (q, n)
    TruthLiteral(v) => ("", if v { "true" } else { "false" })
    Unary(op, x) => return Unary(op, go(x))
    Binary(op, a, b) => return Binary(op, go(a), go(b))
    Call(name, args) => return Call(name, args.map(go))
    Collate(x, c) => return Collate(go(x), c)
    Cast(x, t) => return Cast(go(x), t)
    Between(x, a, b) => return Between(go(x), go(a), go(b))
    Case(base, arms, otherwise) => {
      let base = match base {
        Some(x) => Some(go(x))
        None => None
      }
      return Case(base, arms.map(arm => (go(arm.0), go(arm.1))), go(otherwise))
    }
    _ => return e
  }
  // constant_term resolved these names first.
  guard (find_binding(ctx.row, q, n) catch { _ => None }) is Some(b) else {
    return e
  }
  let i = ctx.row
    .search_by(x => x.qualifier == b.qualifier && x.name == b.name)
    .unwrap_or(-1)
  guard i >= 0 && i < columns.length() && columns[i] is Some((value, _)) else {
    return e
  }
  match memo[i] {
    Some(x) => x
    None => {
      let x = Call("$fixed", [Literal(Integer(i.to_int64())), e, go(value)])
      memo[i] = Some(x)
      x
    }
  }
}

///|
/// TRUE or FALSE as the column of that name it reads, of this SELECT or an
/// enclosing one; any other expression as it is.
fn truth_column(e : Expr, ctx : Evaluation) -> Expr {
  guard e is TruthLiteral(v) else { return e }
  let column = Column("", if v { "true" } else { "false" })
  let found = find_context(ctx, "", if v { "true" } else { "false" }) catch {
    _ => return column
  }
  if found is Some(_) {
    column
  } else {
    e
  }
}

///|
/// Whether `e` reads nothing of the row, without resolving a bare column
/// where no enclosing SELECT has one.
fn row_free(e : Expr, ctx : Evaluation) -> Bool raise SqlError {
  !(e is Column(_, _) && ctx.outer.is_empty()) && constant_term(e, ctx)
}

///|
/// SQLite's constant propagation in a SELECT (propagateConstants): in a WHERE
/// whose top is AND, a top-level term `column = constant` that compares a
/// column of the FROM under BINARY with a constant of no affinity (no
/// subquery, CAST, volatile function or column but fixed ones) fixes that
/// column, with its affinity, in the other terms. A column takes the last such
/// term (findConstInWhere); IS fixes nothing, and the rowid and an INTEGER
/// PRIMARY KEY are one column. SQLite repeats this while it fixes a column, so
/// a constant may read the columns an earlier pass fixed (`d = c || ''`).
/// Each fixed binding of `ctx.row` has its constant and its term.
fn propagated_columns(
  predicate : Expr,
  terms : Array[Expr],
  ctx : Evaluation,
  table : Table,
) -> Array[(Expr, Int32)?] raise SqlError {
  let columns = Array::make(ctx.row.length(), None)
  let ipk = integer_primary(table)
  fn rowid(b : Binding) -> Bool {
    b.hidden ||
    (ipk >= 0 && matches_identifier(b.name, table.columns[ipk].name))
  }

  // findConstInWhere does not look through likely() or COLLATE.
  let direct = []
  fn top(e : Expr) -> Unit {
    if e is Binary("and", a, b) {
      top(a)
      top(b)
    } else {
      direct.push(e)
    }
  }

  top(predicate)
  let free = { ..ctx, outer: [], }
  let mut changed = true
  while changed {
    changed = false
    let known = columns.copy()
    for t = terms.length() - 1; t >= 0; t = t - 1 {
      guard terms[t] is Binary("=" | "==", a, b) &&
        direct.any(x => physical_equal(x, terms[t])) else {
        continue
      }
      for side in [(a, b), (b, a)] {
        guard truth_column(side.0, ctx) is Column(q, n) &&
          find_binding(ctx.row, q, n) is Some(c) &&
          !(truth_column(skip_collations(side.1), ctx)
          is (Cast(_, _) | Column(_, _))) &&
          constant_term(side.1, free, columns=known, own=t) &&
          comparison_collation(a, b, ctx) == "binary" else {
          continue
        }
        for i, x in ctx.row {
          if columns[i] is None &&
            (
              (x.qualifier == c.qualifier && x.name == c.name) ||
              (rowid(c) && rowid(x))
            ) {
            columns[i] = Some((side.1, t))
            changed = true
          }
        }
      }
    }
  }
  columns
}

///|
/// Whether SQLite could scan `table` through an index other than its rowid or
/// WITHOUT ROWID primary key: a CREATE INDEX or a UNIQUE/PRIMARY KEY autoindex.
fn secondary_indexed(store : Store, table : Table) -> Bool {
  let name = identifier(table.name)
  if store.objects.any(o => o.kind == "index" && identifier(o.table) == name) {
    return true
  }
  // A UNIQUE or PRIMARY KEY autoindex; an INTEGER PRIMARY KEY is the rowid
  // and a WITHOUT ROWID key the table itself.
  let primary = primary_key(table)
  let own = table.without_rowid || integer_primary(table) >= 0
  table.unique_keys.any(key => !(own && key == primary))
}

///|
/// The table a single-source SELECT scans, when SQLite reads it in rowid or
/// primary-key order: a base table, not a view, CTE, subquery or json_each.
fn scanned_table(select : Selection, ctx : Evaluation) -> Table? {
  guard select.sources.length() == 1 else { return None }
  let source = select.sources[0]
  guard !source.left &&
    source.right != Some(true) &&
    !(FEATURE_JSON_TABLE && json_table_source(source)) else {
    return None
  }
  let key = identifier(source.name)
  if key == "sqlite_schema" ||
    key == "sqlite_master" ||
    key == "sqlite_temp_schema" ||
    key == "sqlite_temp_master" ||
    ctx.ctes.contains(key) ||
    select.ctes.any(c => identifier(c.0) == key) {
    return None
  }
  for table in ctx.store.tables {
    if matches_identifier(table.name, key) {
      return Some(table)
    }
  }
  None
}

///|
/// A function whose value can change between calls in one statement, which
/// SQLite never treats as constant (SQLITE_FUNC_CONSTANT).
fn volatile_function(name : String) -> Bool {
  ["random", "randomblob", "changes", "total_changes", "last_insert_rowid"].contains(
    name,
  )
}

///|
/// SQLite moves a HAVING term into the WHERE of a SELECT with a GROUP BY
/// (havingToWhere): an AND term that is not the integer 0 or FALSE and reads
/// only constants and GROUP BY terms of BINARY collation, through
/// deterministic functions, with no aggregate or subquery. The WHERE tests it
/// on each row, so a group it rejects is never formed and none of its
/// aggregates is computed; its place in HAVING becomes 1. As SQLite's parser
/// does (sqlite3ExprAnd), an AND with the integer 0 as a side and no function
/// call is the integer 0, which moves nothing.
fn having_to_where(select : Selection, ctx : Evaluation) -> Selection {
  guard !select.groups.is_empty() && !(select.having is Literal(Integer(1L))) else {
    return select
  }
  // The GROUP BY terms as sqlite3ExprCompare sees them: columns resolved,
  // COLLATE around the whole ignored, and a subquery equal to none.
  fn key(e : Expr) -> Json {
    resolved_expression_json(@json.to_json(skip_collations(e)), ctx)
  }

  let keys = select.groups
    .filter(g => (expression_collation(g, ctx) catch { _ => "" }) == "binary")
    .map(key)
    .filter(k => !json_has_subquery(k))
  // TRUE and FALSE name a column of that name first, an outer one too.
  fn named(v : Bool) -> Bool {
    let found = find_context(ctx, "", if v { "true" } else { "false" }) catch {
      _ => return true
    }
    found is Some(_)
  }

  fn movable(e : Expr) -> Bool {
    if keys.contains(key(e)) {
      return true
    }
    match e {
      Literal(_) | Parameter(_) | CurrentTime(_) => true
      TruthLiteral(v) => !named(v)
      Unary(_, x) | Collate(x, _) | Cast(x, _) => movable(x)
      Binary(_, a, b) => movable(a) && movable(b)
      Between(x, a, b) => movable(x) && movable(a) && movable(b)
      Case(base, arms, otherwise) =>
        base.map(movable).unwrap_or(true) &&
        arms.all(arm => movable(arm.0) && movable(arm.1)) &&
        movable(otherwise)
      Call(name, args) =>
        !name.has_prefix("$") &&
        !aggregate_name(name, args.length()) &&
        !volatile_function(name) &&
        args.all(movable)
      _ => false
    }
  }

  let moved = []
  fn walk(e : Expr) -> Expr {
    match e {
      Binary("and", a, b) if !folds_to_zero(e) =>
        Binary("and", walk(a), walk(b))
      Literal(Integer(0L)) => e
      TruthLiteral(false) if !named(false) => e
      _ =>
        if !folds_to_zero(e) && movable(e) {
          moved.push(e)
          yes()
        } else {
          e
        }
    }
  }

  let having = walk(select.having)
  guard !moved.is_empty() else { return select }
  let mut predicate = select.predicate
  for term in moved {
    predicate = Binary("and", predicate, term)
  }
  { ..select, predicate, having, }
}

///|
/// Whether SQLite's parser makes the AND `e` the integer 0 (sqlite3ExprAnd):
/// a side is the integer 0 or becomes it, and neither side calls a function.
/// FALSE is a name until it is resolved, so it makes nothing 0.
fn folds_to_zero(e : Expr) -> Bool {
  guard e is Binary("and", a, b) else { return false }
  (
    a is Literal(Integer(0L)) ||
    folds_to_zero(a) ||
    b is Literal(Integer(0L)) ||
    folds_to_zero(b)
  ) &&
  !calls_function(a) &&
  !calls_function(b)
}

///|
/// Whether `e` calls a function outside its subqueries (EP_HasFunc). LIKE,
/// GLOB and CURRENT_TIME are functions; IN with a list is not.
fn calls_function(e : Expr) -> Bool {
  match e {
    Call(name, args) =>
      !(name == "in" || name.has_prefix("$")) || args.any(calls_function)
    Window(_, _, _, _, _) | RowNumber(_) | CurrentTime(_) => true
    Binary(op, a, b) => op == "like" || calls_function(a) || calls_function(b)
    Unary(_, x) | Collate(x, _) | Cast(x, _) | InSelect(x, _) =>
      calls_function(x)
    Between(x, a, b) =>
      calls_function(x) || calls_function(a) || calls_function(b)
    Case(base, arms, otherwise) =>
      base.map(calls_function).unwrap_or(false) ||
      arms.any(arm => calls_function(arm.0) || calls_function(arm.1)) ||
      calls_function(otherwise)
    _ => false
  }
}
