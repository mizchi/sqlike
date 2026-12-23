///|
/// `WhereLoop.wsFlags` bits.
const LOOP_EQ : Int32 = 0x1

///|
const LOOP_RANGE : Int32 = 0x2

///|
const LOOP_IN : Int32 = 0x4

///|
const LOOP_NULL : Int32 = 0x8

///|
/// WHERE_CONSTRAINT.
const LOOP_CONSTRAINT : Int32 = 0xf

///|
const LOOP_TOP : Int32 = 0x10

///|
const LOOP_BTM : Int32 = 0x20

///|
const LOOP_IDX_ONLY : Int32 = 0x40

///|
const LOOP_IPK : Int32 = 0x100

///|
const LOOP_INDEXED : Int32 = 0x200

///|
const LOOP_ONEROW : Int32 = 0x1000

///|
const LOOP_AUTO : Int32 = 0x4000

///|
/// A `WhereLoop` of the scanned table.
priv struct PlanLoop {
  flags : Int32
  /// Its index in `PlanScope.indexes`, -1 an automatic index.
  index : Int32
  /// `aLTerm`, as positions in the WHERE terms.
  terms : Array[Int32]
  /// `u.btree.nEq`.
  eq : Int32
  run : Int32
  out : Int32
  setup : Int32
  sort_idx : Int32
  /// `prereq` made ALLBITS by whereInterstageHeuristic.
  mut blocked : Bool
  /// WHERE_BIGNULL_SORT, set by wherePathSatisfiesOrderBy.
  mut bignull : Bool
}

///|
/// The `WhereLoopBuilder` of one table.
priv struct LoopBuilder {
  scope : PlanScope
  terms : Array[ScanTerm]
  /// `WhereClause.nBase`.
  base : Int32
  /// `Table.szTabRow`.
  table_width : Int32
  /// The columns of the scanned table that the ORDER BY the planner reads
  /// (`WhereInfo.pOrderBy`) names, COLLATE and likely() skipped.
  order_columns : Array[Int32]
  loops : Array[PlanLoop]
  /// `iPlanLimit`.
  limit : Ref[Int32]
}

///|
/// The terms whereScanInit / whereScanNext give for column `j` of `index`:
/// an operator of `mask`, the index's affinity and collation, on its column
/// or a column an equivalence joins to it.
fn LoopBuilder::scan(
  self : LoopBuilder,
  index : PlanIndex,
  j : Int32,
  mask : Int32,
) -> Array[Int32] {
  let column = index.columns[j]
  let table = self.scope.table
  let check = if column >= 0 {
    Some((column_affinity(table, table.columns[column]), index.collations[j]))
  } else {
    None
  }
  self.scan_column(column, check, mask)
}

///|
/// whereScanNext from `column`: the terms of the equivalence class of the
/// column in order, its own first, each other column's as WO_EQUIV terms
/// add it (at most 11 columns). `check` is the affinity and collation of
/// the index column the terms must suit.
fn LoopBuilder::scan_column(
  self : LoopBuilder,
  column : Int32,
  check : (String, String)?,
  mask : Int32,
) -> Array[Int32] {
  let class = [plan_column_key(column)]
  let found = []
  let mut i = 0
  while i < class.length() {
    let key = class[i]
    for k, t in self.terms {
      guard t.left_key() == key else { continue }
      if (t.op & PLAN_EQUIV) != 0 &&
        class.length() < 11 &&
        t.right_key != "" &&
        !class.contains(t.right_key) {
        class.push(t.right_key)
      }
      guard (t.op & mask) != 0 else { continue }
      if check is Some((affinity, collation)) && (t.op & PLAN_ISNULL) == 0 {
        guard plan_index_affinity_ok(
          t.left_affinity,
          t.right_affinity,
          affinity,
        ) else {
          continue
        }
        guard t.collation.to_lower() == collation.to_lower() else { continue }
      }
      // `x = column` of the column itself.
      if (t.op & (PLAN_EQ | PLAN_IS)) != 0 && t.right_key == class[0] {
        continue
      }
      found.push(k)
    }
    i += 1
  }
  found
}

///|
/// sqlite3IndexAffinityOk: the affinity a comparison of `left` and `right`
/// operands applies (comparisonAffinity) suits an index column of `index`.
fn plan_index_affinity_ok(
  left : String,
  right : String,
  index : String,
) -> Bool {
  let affinity = if left != "" && right != "" {
    if plan_numeric_affinity(left) || plan_numeric_affinity(right) {
      "numeric"
    } else {
      "blob"
    }
  } else if right != "" {
    right
  } else {
    left
  }
  match affinity {
    "" | "blob" => true
    "text" => index == "text"
    _ => plan_numeric_affinity(index)
  }
}

///|
/// indexColumnNotNull.
fn LoopBuilder::column_not_null(
  self : LoopBuilder,
  index : PlanIndex,
  j : Int32,
) -> Bool {
  let column = index.raw_columns[j]
  column < 0 || plan_column_not_null(self.scope.table, column)
}

///|
/// whereLoopOutputAdjust: each base term of the table the loop does not use
/// lowers its estimate.
fn LoopBuilder::output_adjust(
  self : LoopBuilder,
  used : Array[Int32],
  out : Int32,
  rows : Int32,
) -> Int32 {
  let mut out = out
  let mut reduce = 0
  for i in 0..<self.base {
    let t = self.terms[i]
    guard t.self_used && !t.is_virtual else { continue }
    guard !used.any(k => k == i || self.terms[k].parent == i) else { continue }
    out -= 1
    if (t.op & (PLAN_EQ | PLAN_IS)) != 0 {
      let k = if t.small { 10 } else { 20 }
      if reduce < k {
        reduce = k
      }
    } else if t.like_size > 0 {
      out -= t.like_size * 2
    }
  }
  if out > rows - reduce {
    rows - reduce
  } else {
    out
  }
}

///|
/// whereLoopCheaperProperSubset.
fn plan_cheaper_subset(x : PlanLoop, y : PlanLoop) -> Bool {
  if x.run > y.run && x.out > y.out {
    return false
  }
  if x.eq < y.eq && x.index == y.index {
    return true
  }
  if x.terms.length() >= y.terms.length() {
    return false
  }
  for k in x.terms {
    if !y.terms.contains(k) {
      return false
    }
  }
  !((x.flags & LOOP_IDX_ONLY) != 0 && (y.flags & LOOP_IDX_ONLY) == 0)
}

///|
/// whereLoopFindLesser from `start`: `None` to drop the template, else the
/// loop it replaces, `loops.length()` to append it.
fn LoopBuilder::find_lesser(
  self : LoopBuilder,
  start : Int32,
  t : PlanLoop,
) -> Int32? {
  for k in start..<self.loops.length() {
    let p = self.loops[k]
    if p.sort_idx != t.sort_idx {
      continue
    }
    if (p.flags & LOOP_AUTO) != 0 &&
      (t.flags & LOOP_INDEXED) != 0 &&
      (t.flags & LOOP_EQ) != 0 {
      return Some(k)
    }
    if p.setup <= t.setup && p.run <= t.run && p.out <= t.out {
      return None
    }
    if p.run >= t.run && p.out >= t.out {
      return Some(k)
    }
  }
  Some(self.loops.length())
}

///|
/// whereLoopInsert, with whereLoopAdjustCost.
fn LoopBuilder::insert(
  self : LoopBuilder,
  loop_ : PlanLoop,
) -> Unit raise SqlError {
  guard self.limit.val > 0 else { fail("query planner limit") }
  self.limit.val -= 1
  let mut t = loop_
  if (t.flags & LOOP_INDEXED) != 0 {
    for p in self.loops {
      if (p.flags & LOOP_INDEXED) == 0 {
        continue
      }
      if plan_cheaper_subset(p, t) {
        t = {
          ..t,
          run: if p.run < t.run {
            p.run
          } else {
            t.run
          },
          out: if p.out - 1 < t.out {
            p.out - 1
          } else {
            t.out
          },
        }
      } else if plan_cheaper_subset(t, p) {
        t = {
          ..t,
          run: if p.run > t.run {
            p.run
          } else {
            t.run
          },
          out: if p.out + 1 > t.out {
            p.out + 1
          } else {
            t.out
          },
        }
      }
    }
  }
  guard self.find_lesser(0, t) is Some(at) else { return }
  if at == self.loops.length() {
    self.loops.push(t)
    return
  }
  // Later loops the template also supplants go.
  let mut tail = at + 1
  while tail < self.loops.length() {
    match self.find_lesser(tail, t) {
      Some(k) if k < self.loops.length() => {
        ignore(self.loops.remove(k))
        tail = k
      }
      _ => break
    }
  }
  self.loops[at] = t
}

///|
/// indexMightHelpWithOrderBy.
fn LoopBuilder::might_help(self : LoopBuilder, index : PlanIndex) -> Bool {
  for c in self.order_columns {
    if c < 0 {
      return true
    }
    for j in 0..<index.key_count {
      if index.raw_columns[j] == c {
        return true
      }
    }
  }
  false
}

///|
/// sqlite3ExprCoveredByIndex of a term: the columns it reads outside
/// subqueries are in the index.
fn plan_covered(t : ScanTerm, index : PlanIndex) -> Bool {
  t.columns.all(c => index.raw_columns.contains(c))
}

///|
/// whereRangeScanEst without STAT4.
fn LoopBuilder::range_estimate(
  self : LoopBuilder,
  out : Int32,
  lower : Int32,
  upper : Int32,
) -> Int32 {
  let mut estimate = out
  if lower >= 0 && !self.terms[lower].vnull {
    estimate -= 20
  }
  if upper >= 0 && !self.terms[upper].vnull {
    estimate -= 20
  }
  if lower >= 0 && upper >= 0 {
    estimate -= 20
  }
  let mut out = out
  if lower >= 0 {
    out -= 1
  }
  if upper >= 0 {
    out -= 1
  }
  if estimate < 10 {
    estimate = 10
  }
  if estimate < out {
    estimate
  } else {
    out
  }
}

///|
/// whereLoopAddBtreeIndex: the loops that add a constraint of column
/// `saved.eq` of index `position` to `saved`.
fn LoopBuilder::add_index(
  self : LoopBuilder,
  position : Int32,
  saved : PlanLoop,
  in_mul : Int32,
) -> Unit raise SqlError {
  let index = self.scope.indexes[position]
  let mask = if (saved.flags & LOOP_BTM) != 0 {
    PLAN_LT | PLAN_LE
  } else {
    PLAN_EQ |
    PLAN_IN |
    PLAN_GT |
    PLAN_GE |
    PLAN_LT |
    PLAN_LE |
    PLAN_ISNULL |
    PLAN_IS
  }
  let n_eq = saved.eq
  let size = index.rows[0]
  let log_size = est_log(size)
  for k in self.scan(index, n_eq, mask) {
    let t = self.terms[k]
    if (t.op == PLAN_ISNULL || t.vnull) && self.column_not_null(index, n_eq) {
      continue
    }
    if t.right_self {
      continue
    }
    let mut flags = saved.flags
    let terms = saved.terms + [k]
    let mut eq = n_eq
    let mut n_in = 0
    let mut lower = -1
    let mut upper = -1
    if (t.op & PLAN_IN) != 0 {
      n_in = if t.in_list < 0 { 46 } else { log_est(t.in_list.to_int64()) }
      flags = flags | LOOP_IN
    } else if (t.op & (PLAN_EQ | PLAN_IS)) != 0 {
      let raw = index.raw_columns[n_eq]
      flags = flags | LOOP_EQ
      if raw == -1 || (raw >= 0 && in_mul == 0 && n_eq == index.key_count - 1) {
        if raw == -1 ||
          index.uniq_not_null ||
          (index.key_count == 1 && index.unique && (t.op & PLAN_EQ) != 0) {
          flags = flags | LOOP_ONEROW
        }
      }
    } else if (t.op & PLAN_ISNULL) != 0 {
      flags = flags | LOOP_NULL
    } else if (t.op & (PLAN_GT | PLAN_GE)) != 0 {
      flags = flags | LOOP_RANGE | LOOP_BTM
      lower = k
    } else {
      flags = flags | LOOP_RANGE | LOOP_TOP
      upper = k
      if (saved.flags & LOOP_BTM) != 0 {
        lower = saved.terms[saved.terms.length() - 1]
      }
    }
    let mut out = saved.out
    if (flags & LOOP_RANGE) != 0 {
      out = self.range_estimate(out, lower, upper)
    } else {
      eq += 1
      guard eq < index.rows.length() else { fail("row estimate") }
      out = out + index.rows[eq] - index.rows[eq - 1]
      if (t.op & PLAN_ISNULL) != 0 {
        out += 10
      }
    }
    let cost = if index.kind == 0 {
      out + 16
    } else {
      out + 1 + 15 * index.width / self.table_width
    }
    let mut run = log_est_add(log_size, cost)
    if (flags & (LOOP_IDX_ONLY | LOOP_IPK)) == 0 {
      run = log_est_add(run, out + 16)
    }
    let unadjusted = out
    run += in_mul + n_in
    out += in_mul + n_in
    let loop_ : PlanLoop = {
      flags,
      index: position,
      terms,
      eq,
      run,
      out: self.output_adjust(terms, out, size),
      setup: 0,
      sort_idx: saved.sort_idx,
      blocked: false,
      bignull: false,
    }
    self.insert(loop_)
    if (flags & LOOP_TOP) == 0 &&
      eq < index.raw_columns.length() &&
      (eq < index.key_count || !index.primary) {
      self.add_index(
        position,
        {
          ..loop_,
          out: if (flags & LOOP_RANGE) != 0 {
            saved.out
          } else {
            unadjusted
          },
        },
        in_mul + n_in,
      )
    }
  }
}

///|
/// columnIsGoodIndexCandidate: no index of the table leads with the column.
fn LoopBuilder::good_candidate(self : LoopBuilder, column : Int32) -> Bool {
  for index in self.scope.indexes {
    if index.kind == 0 {
      continue
    }
    for j in 0..<index.key_count {
      if index.raw_columns[j] == column {
        if j == 0 {
          return false
        }
        break
      }
    }
  }
  true
}

///|
/// whereLoopAddBtree.
fn LoopBuilder::add_all(self : LoopBuilder) -> Unit raise SqlError {
  let table = self.scope.table
  let size = 200
  let log_size = est_log(size)
  // Automatic indexes: termCanDriveIndex.
  for k, t in self.terms {
    guard !t.right_self &&
      t.outer_left == "" &&
      t.left >= 0 &&
      (t.op & (PLAN_EQ | PLAN_IS)) != 0 else {
      continue
    }
    let affinity = column_affinity(table, table.columns[t.left])
    guard !plan_numeric_affinity(t.right_affinity) ||
      plan_numeric_affinity(affinity) else {
      continue
    }
    guard self.good_candidate(t.left) else { continue }
    self.insert({
      flags: LOOP_AUTO,
      index: -1,
      terms: [k],
      eq: 1,
      run: log_est_add(log_size, 43),
      out: 43,
      setup: log_size + size + 28,
      sort_idx: 0,
      blocked: false,
      bignull: false,
    })
  }
  for position, index in self.scope.indexes {
    let help = self.might_help(index)
    let sort_idx = if help { position + 1 } else { 0 }
    let full : PlanLoop = {
      flags: 0,
      index: position,
      terms: [],
      eq: 0,
      run: 0,
      out: size,
      setup: 0,
      sort_idx,
      blocked: false,
      bignull: false,
    }
    let full = if index.kind == 0 {
      let full = { ..full, flags: LOOP_IPK, }
      self.insert({
        ..full,
        run: size + 16,
        out: self.output_adjust([], size, size),
      })
      full
    } else {
      let mut uncovered = false
      if !index.covering {
        for i, used in self.scope.used {
          if used && index.not_indexed[i] {
            uncovered = true
            break
          }
        }
      }
      let full = {
        ..full,
        flags: if uncovered {
          LOOP_INDEXED
        } else {
          LOOP_IDX_ONLY | LOOP_INDEXED
        },
      }
      if help ||
        table.without_rowid ||
        (!uncovered && index.width < self.table_width) {
        let mut run = size + 1 + 15 * index.width / self.table_width
        if uncovered {
          let mut lookup = size + 16
          for t in self.terms {
            if !plan_covered(t, index) {
              break
            }
            lookup -= 1
            if (t.op & (PLAN_EQ | PLAN_IS)) != 0 {
              lookup -= 19
            }
          }
          run = log_est_add(run, lookup)
        }
        self.insert({ ..full, run, out: self.output_adjust([], size, size), })
      }
      full
    }
    self.add_index(position, full, 0)
  }
}
