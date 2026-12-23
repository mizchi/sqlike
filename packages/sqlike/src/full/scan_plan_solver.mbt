///|
/// `wctrlFlags` of sqlite3WhereBegin.
const WANT_MIN : Int32 = 0x1

///|
const WANT_MAX : Int32 = 0x2

///|
const WANT_GROUPBY : Int32 = 0x40

///|
const WANT_DISTINCTBY : Int32 = 0x80

///|
const WANT_DISTINCT : Int32 = 0x100

///|
const WANT_SORTBYGROUP : Int32 = 0x200

///|
const WANT_ORDERBY_LIMIT : Int32 = 0x800

///|
const WANT_USE_LIMIT : Int32 = 0x4000

///|
/// A term of an ORDER BY, GROUP BY or result set as the planner reads it.
priv struct PlanOrder {
  /// The scanned table's column it is, COLLATE and likely() skipped: -1 the
  /// rowid, PLAN_NO_COLUMN another expression.
  column : Int32
  /// sqlite3ExprNNCollSeq.
  collation : String
  descending : Bool
  /// KEYINFO_ORDER_BIGNULL: NULLS LAST ascending or NULLS FIRST descending.
  bignull : Bool
  /// sqlite3WhereExprUsage holds the table.
  reads_self : Bool
  /// sqlite3ExprIsConstant.
  constant : Bool
}

///|
/// What a SELECT passes sqlite3WhereBegin.
priv struct PlanRequest {
  /// `pOrderBy`.
  order : Array[PlanOrder]?
  /// `pResultSet`, read for DISTINCT.
  result_set : Array[PlanOrder]
  flags : Int32
  /// `iLimit`, read with WANT_USE_LIMIT.
  limit : Int32
  /// `pSelect->pEList->nExpr`.
  results : Int32
}

///|
/// The plan of a scan: which index, in which direction, and what it gives.
priv struct ScanPlan {
  index : PlanIndex
  reverse : Bool
  /// `nOBSat` of the ORDER BY or GROUP BY it was asked for.
  ordered : Int32
  /// A GROUP BY needs no sorter: the groups come in scan order.
  grouped : Bool
  /// The min() / max() optimization reads the first row only, of each run of
  /// the values of `seeks`.
  first_only : Bool
  /// The column and collation of each index column through the last IN.
  seeks : Array[(String, String)]
  /// The rows come in rowid order: a forward scan of the rowid, or of an index
  /// of a rowid table whose key columns the WHERE fixes (EQ or IS, no IN).
  rowid_order : Bool
}

///|
/// A path of the solver over one table.
priv struct PlanPath {
  loop_ : Int32
  cost : Int32
  rows : Int32
  unsort : Int32
  ordered : Int32
  reverse : Bool
}

///|
/// sqlite3WhereFindTerm without an index: the first term on `column` whose
/// right side does not read the table, an equality preferred.
fn LoopBuilder::find_term(
  self : LoopBuilder,
  column : Int32,
  mask : Int32,
) -> Int32? {
  let mut found = None
  for k in self.scan_column(column, None, mask) {
    let t = self.terms[k]
    guard !t.right_self else { continue }
    if (t.op & mask & (PLAN_EQ | PLAN_IS)) != 0 {
      return Some(k)
    }
    if found is None {
      found = Some(k)
    }
  }
  found
}

///|
/// wherePathSatisfiesOrderBy for a path of one loop: how many leading terms
/// of `order` the loop delivers in order (-1: all it can, the rest unknown),
/// and whether it runs in reverse to do so.
fn LoopBuilder::satisfies(
  self : LoopBuilder,
  order : Array[PlanOrder],
  flags : Int32,
  loop_ : PlanLoop,
) -> (Int32, Bool) {
  let n = order.length()
  if n > 63 {
    return (0, false)
  }
  let table = self.scope.table
  let mut distinct = true
  let done = Array::make(n, false)
  let mut reverse = false
  let eq_mask = PLAN_EQ |
    PLAN_IS |
    PLAN_ISNULL |
    (if (flags & (WANT_ORDERBY_LIMIT | WANT_MIN | WANT_MAX)) != 0 {
      PLAN_IN
    } else {
      0
    })
  for i, o in order {
    if o.column == PLAN_NO_COLUMN {
      continue
    }
    guard self.find_term(o.column, eq_mask) is Some(k) else { continue }
    let t = self.terms[k]
    if t.op == PLAN_IN && !loop_.terms.contains(k) {
      continue
    }
    if (t.op & (PLAN_EQ | PLAN_IS)) != 0 &&
      o.column >= 0 &&
      o.collation.to_lower() != t.collation.to_lower() {
      continue
    }
    done[i] = true
  }
  if (loop_.flags & LOOP_ONEROW) == 0 {
    let index = if (loop_.flags & LOOP_IPK) != 0 {
      None
    } else if loop_.index < 0 {
      return (0, false)
    } else {
      let index = self.scope.indexes[loop_.index]
      distinct = index.unique
      Some(index)
    }
    let key_count = match index {
      Some(index) => index.key_count
      None => 0
    }
    let column_count = match index {
      Some(index) => index.raw_columns.length()
      None => 1
    }
    let mut rev = false
    let mut rev_set = false
    let mut distinct_columns = false
    for j in 0..<column_count {
      if j < loop_.eq {
        let op = self.terms[loop_.terms[j]].op
        if (op & eq_mask) != 0 {
          if (op & (PLAN_ISNULL | PLAN_IS)) != 0 {
            distinct = false
          }
          continue
        }
      }
      let (column, rev_index, collation) = match index {
        Some(index) =>
          (index.columns[j], index.descending[j], index.collations[j])
        None => (-1, false, "binary")
      }
      if distinct &&
        column >= 0 &&
        j >= loop_.eq &&
        !plan_column_not_null(table, column) {
        distinct = false
      }
      let mut matched = -1
      let mut once = true
      let mut i = 0
      while once && i < n {
        if done[i] {
          i += 1
          continue
        }
        let o = order[i]
        if (flags & (WANT_GROUPBY | WANT_DISTINCTBY)) == 0 {
          once = false
        }
        if o.column == PLAN_NO_COLUMN ||
          o.column != column ||
          (column != -1 && o.collation.to_lower() != collation.to_lower()) {
          i += 1
          continue
        }
        matched = i
        break
      }
      let mut is_match = matched >= 0
      if is_match && (flags & WANT_GROUPBY) == 0 {
        let descending = order[matched].descending
        if rev_set {
          if (rev != rev_index) != descending {
            is_match = false
          }
        } else {
          rev = rev_index != descending
          if rev {
            reverse = true
          }
          rev_set = true
        }
      }
      if is_match && order[matched].bignull {
        if j == loop_.eq {
          loop_.bignull = true
        } else {
          is_match = false
        }
      }
      if is_match {
        if column == -1 {
          distinct_columns = true
        }
        done[matched] = true
      } else {
        if j == 0 || j < key_count {
          distinct = false
        }
        break
      }
    }
    if distinct_columns {
      distinct = true
    }
  }
  if distinct {
    for i, o in order {
      if !done[i] && (o.reads_self || o.constant) {
        done[i] = true
      }
    }
  }
  if done.all(x => x) {
    return (n, reverse)
  }
  if !distinct {
    let mut i = n - 1
    while i > 0 {
      if done[:i].all(x => x) {
        return (i, reverse)
      }
      i -= 1
    }
    return (0, reverse)
  }
  (-1, reverse)
}

///|
/// whereSortingCost.
fn plan_sorting_cost(
  request : PlanRequest,
  rows : Int32,
  count : Int32,
  sorted : Int32,
) -> Int32 {
  let columns = log_est(((request.results + 59) / 30).to_int64())
  let mut cost = rows + columns
  if sorted > 0 {
    cost += log_est(((count - sorted) * 100 / count).to_int64()) - 66
  }
  let mut rows = rows
  if (request.flags & WANT_USE_LIMIT) != 0 {
    cost += 10
    if sorted != 0 {
      cost += 6
    }
    if request.limit < rows {
      rows = request.limit
    }
  } else if (request.flags & WANT_DISTINCT) != 0 {
    if rows > 10 {
      rows -= 10
    }
  }
  cost + est_log(rows)
}

///|
/// whereLoopIsNoBetter.
fn LoopBuilder::no_better(
  self : LoopBuilder,
  candidate : PlanLoop,
  baseline : PlanLoop,
) -> Bool {
  if (candidate.flags & LOOP_INDEXED) == 0 ||
    (baseline.flags & LOOP_INDEXED) == 0 {
    return true
  }
  self.scope.indexes[candidate.index].width >=
  self.scope.indexes[baseline.index].width
}

///|
/// wherePathSolver over one table, `row0` the outer loops' rows.
fn LoopBuilder::path(
  self : LoopBuilder,
  request : PlanRequest,
  row0 : Int32,
  row_estimate : Int32,
) -> PlanPath? {
  let count = match request.order {
    Some(order) if row_estimate != 0 => order.length()
    _ => 0
  }
  let costs = Array::make(count + 1, 0)
  let mut best : PlanPath? = None
  for position, l in self.loops {
    if l.blocked {
      continue
    }
    if (l.flags & LOOP_AUTO) != 0 && row0 < 3 {
      continue
    }
    let mut unsort = l.run + row0
    if l.setup != 0 {
      unsort = log_est_add(l.setup, unsort)
    }
    unsort = log_est_add(unsort, 0)
    let rows = row0 + l.out
    let (ordered, reverse) = if count > 0 {
      self.satisfies(request.order.unwrap(), request.flags, l)
    } else {
      (0, false)
    }
    let cost = if ordered >= 0 && ordered < count {
      if costs[ordered] == 0 {
        costs[ordered] = plan_sorting_cost(
          request, row_estimate, count, ordered,
        )
      }
      log_est_add(unsort, costs[ordered]) + 3
    } else {
      let cost = unsort
      unsort -= 2
      cost
    }
    if best is Some(b) &&
      (
        b.cost < cost ||
        (b.cost == cost && b.rows < rows) ||
        (b.cost == cost && b.rows == rows && b.unsort < unsort) ||
        (
          b.cost == cost &&
          b.rows == rows &&
          b.unsort == unsort &&
          self.no_better(l, self.loops[b.loop_])
        )
      ) {
      continue
    }
    best = Some({ loop_: position, cost, rows, unsort, ordered, reverse, })
  }
  best
}

///|
/// The tail of wherePathSolver: `nOBSat`, the direction, and whether a GROUP
/// BY comes out sorted.
fn LoopBuilder::finish(
  self : LoopBuilder,
  request : PlanRequest,
  path : PlanPath,
) -> (Int32, Bool, Bool) {
  let l = self.loops[path.loop_]
  guard request.order is Some(order) else { return (0, false, false) }
  let mut ordered = path.ordered
  let mut reverse = false
  let mut sorted = false
  if (request.flags & WANT_DISTINCTBY) == 0 {
    reverse = path.reverse
    if ordered <= 0 {
      ordered = 0
      if (l.flags & LOOP_ONEROW) == 0 &&
        (l.flags & (LOOP_IPK | LOOP_IN)) != (LOOP_IPK | LOOP_IN) {
        let (n, r) = self.satisfies(order, WANT_ORDERBY_LIMIT, l)
        if n == order.length() {
          reverse = r
        }
      }
    }
  }
  if (request.flags & WANT_SORTBYGROUP) != 0 && ordered == order.length() {
    let (n, r) = self.satisfies(order, 0, l)
    if n == order.length() {
      sorted = true
      reverse = r
    }
  }
  (ordered, reverse, sorted)
}

///|
/// sqlite3WhereBegin's solver calls: a pass without the ORDER BY, then one
/// with it after whereInterstageHeuristic.
fn LoopBuilder::solve(
  self : LoopBuilder,
  request : PlanRequest,
  row0 : Int32,
) -> (PlanLoop, Int32, Bool, Bool) raise SqlError {
  for l in self.loops {
    l.blocked = false
    l.bignull = false
  }
  guard self.path(request, row0, 0) is Some(first) else {
    fail("no query solution")
  }
  let mut chosen = first
  let (ordered, reverse, sorted) = self.finish(request, first)
  let mut result = (ordered, reverse, sorted)
  if request.order is Some(_) {
    let l = self.loops[first.loop_]
    if (l.flags & (LOOP_EQ | LOOP_NULL | LOOP_IN)) != 0 {
      for other in self.loops {
        if (other.flags & (LOOP_CONSTRAINT | LOOP_AUTO)) == 0 {
          other.blocked = true
        }
      }
    }
    let estimate = if first.rows < 0 { 1 } else { first.rows + 1 }
    guard self.path(request, row0, estimate) is Some(second) else {
      fail("no query solution")
    }
    chosen = second
    result = self.finish(request, second)
  }
  let l = self.loops[chosen.loop_]
  guard (l.flags & LOOP_AUTO) == 0 else { fail("automatic index") }
  guard !l.bignull else { fail("NULLS FIRST / LAST scan") }
  (l, result.0, result.1, result.2)
}

///|
/// whereShortCut: an equality on the rowid or on every column of a UNIQUE
/// index of at most three columns, which reads at most one row.
fn LoopBuilder::shortcut(self : LoopBuilder) -> Bool {
  if self.find_term(-1, PLAN_EQ | PLAN_IS) is Some(k) &&
    (self.terms[k].op & (PLAN_EQ | PLAN_IS)) != 0 &&
    !self.scope.table.without_rowid {
    return true
  }
  for index in self.scope.indexes {
    if index.kind == 0 || !index.unique || index.key_count > 3 {
      continue
    }
    let mask = if index.uniq_not_null { PLAN_EQ | PLAN_IS } else { PLAN_EQ }
    let mut all = true
    for j in 0..<index.key_count {
      if !self.scan(index, j, mask).any(k => !self.terms[k].right_self) {
        all = false
        break
      }
    }
    if all {
      return true
    }
  }
  false
}

///|
/// isDistinctRedundant.
fn LoopBuilder::distinct_redundant(
  self : LoopBuilder,
  results : Array[PlanOrder],
) -> Bool {
  if results.any(o => o.column == -1) {
    return true
  }
  for index in self.scope.indexes {
    if index.kind == 0 || !index.unique {
      continue
    }
    let mut all = true
    for i in 0..<index.key_count {
      if self.scan(index, i, PLAN_EQ).any(k => !self.terms[k].right_self) {
        continue
      }
      let column = index.raw_columns[i]
      if !results.any(o => {
          o.column == column &&
          o.collation.to_lower() == index.collations[i].to_lower()
        }) ||
        !self.column_not_null(index, i) {
        all = false
        break
      }
    }
    if all {
      return true
    }
  }
  false
}
