///|
/// How SQLite tests a WHERE (sqlite3WhereBegin). The WHERE is split into its
/// top-level AND terms (whereSplit). A term that reads no column of this
/// SELECT's FROM, holds no subquery and calls no volatile function is tested
/// once before the scan, in order, and the first that fails ends the scan
/// before any row is read; without a FROM every term is. The other terms are
/// tested on each row.
priv struct WherePlan {
  constants : Array[Expr]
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
/// rowid or primary-key order; the plan is ordered only then.
fn where_plan(
  predicate : Expr,
  ctx : Evaluation,
  scan : Table?,
) -> WherePlan raise SqlError {
  let split = []
  where_split(predicate, split)
  let constants = []
  let terms = []
  for term in split {
    if ctx.row.is_empty() || (!has_subquery(term) && constant_term(term, ctx)) {
      constants.push(term)
    } else {
      terms.push(term)
    }
  }
  // A term holding a subquery waits for the others when the subquery reads
  // an outer column (TERM_VARSELECT); such a term keeps every term tested.
  let ordered = scan is Some(table) &&
    !secondary_indexed(ctx.store, table) &&
    !terms.any(has_subquery)
  { constants, terms, ordered, }
}

///|
/// Test the hoisted terms once, before the scan.
fn WherePlan::constants_hold(
  plan : WherePlan,
  ctx : Evaluation,
) -> Bool raise SqlError {
  for term in plan.constants {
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
/// outside the SELECT, and it calls no function whose value changes between
/// calls (SQLite tests such a term on each row). Anything unknown reads the row.
fn constant_term(e : Expr, ctx : Evaluation) -> Bool raise SqlError {
  let operands = match e {
    Literal(_) | Parameter(_) | CurrentTime(_) => return true
    Column(q, n) =>
      return find_binding(ctx.row, q, n) is None &&
        find_context(ctx, q, n) is Some(_)
    TruthLiteral(v) =>
      return find_binding(ctx.row, "", if v { "true" } else { "false" }) is None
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
    Call(name, args) if !name.has_prefix("$") &&
      !["random", "randomblob", "changes", "total_changes", "last_insert_rowid"].contains(
        name,
      ) => args
    _ => return false
  }
  for x in operands {
    if !constant_term(x, ctx) {
      return false
    }
  }
  true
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
