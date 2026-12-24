///|
#derive(ToJson)
priv struct LegacySelection {
  ctes : Array[(String, Selection)]
  projections : Array[Projection]
  sources : Array[Source]
  predicate : Expr
  groups : Array[Expr]
  having : Expr
  orders : Array[Ordering]
  limit : Expr
  offset : Expr
  distinct : Bool
}

///|
impl @json.ToJson for Selection with fn to_json(self) {
  let old : LegacySelection = {
    ctes: self.ctes,
    projections: self.projections,
    sources: self.sources,
    predicate: self.predicate,
    groups: self.groups,
    having: self.having,
    orders: self.orders,
    limit: self.limit,
    offset: self.offset,
    distinct: self.distinct,
  }
  let json = @json.to_json(old)
  if json is Object(fields) {
    if self.compound is Some(v) {
      fields["compound"] = @json.to_json(v)
    }
    if self.recursive is Some(v) {
      fields["recursive"] = @json.to_json(v)
    }
    if self.cte_names is Some(v) {
      fields["cte_names"] = @json.to_json(v)
    }
  }
  json
}

///|
fn compound_relation(
  select : Selection,
  context : Evaluation,
  existence : Bool,
) -> Relation raise SqlError {
  let output = selection_template(select, context)
  let ctes : Map[String, Relation] = Map(context.ctes.to_array())
  // An EXISTS ignores the compound's ORDER BY, so its arms take no copy of
  // it. The first arm's FROM subqueries are bound here.
  let arm_orders = compound_arm_orders(
    select,
    output.length(),
    !existence && !select.orders.is_empty(),
  )
  // LIMIT first, as in one SELECT.
  let mut limits = if (CAP_QUERY_LIMIT_OFFSET || CAP_EXPRESSION_SUBQUERY) &&
    !has_subquery(select.limit) &&
    !has_subquery(select.offset) {
    Some(query_limit(select, context))
  } else {
    None
  }
  if limits is Some((0L, _)) &&
    (!CAP_QUERY_CTE || !select.ctes.any(c => early_cte(select, c.0))) {
    return { rows: [], template: output, }
  }
  if CAP_QUERY_CTE {
    bind_select_ctes(
      select,
      ctes,
      context,
      select_judge(select, arm_orders[0] is Some(_), false, existence),
    )
  }
  let ctx = { ..context, ctes, }
  if (CAP_QUERY_LIMIT_OFFSET || CAP_EXPRESSION_SUBQUERY) && limits is None {
    limits = Some(query_limit(select, ctx))
  }
  if limits is Some((0L, _)) {
    return { rows: [], template: output, }
  }
  let core = {
    ..select,
    ctes: [],
    compound: None,
    orders: [],
    limit: Literal(Integer(-1L)),
    offset: Literal(Integer(0L)),
  }
  // The UNION ALL arms after the last other operator run one after another
  // and share LIMIT and OFFSET: without ORDER BY SQLite skips the OFFSET rows
  // of each arm without their result columns and runs no arm past the LIMIT.
  // The arms before are computed whole.
  let arms = select.compound.unwrap_or([])
  let mut last = arms.length() - 1
  while last >= 0 && arms[last].0 == "union all" {
    last -= 1
  }
  let (count, start) = limits.unwrap_or((-1L, 0L))
  let shared = (CAP_QUERY_LIMIT_OFFSET || CAP_EXPRESSION_SUBQUERY) &&
    limits is Some(_) &&
    (count >= 0L || start > 0L) &&
    select.orders.is_empty() &&
    last < arms.length() - 1
  let mut left = start.max(0L)
  fn streamed(
    arm : Selection,
    k : Int32,
    have : Int32,
  ) -> Array[Environment] raise SqlError {
    let rows = select_relation_in(
        {
          ..arm,
          limit: Literal(
            Integer(if count < 0L { -1L } else { count - have.to_int64() }),
          ),
          offset: Literal(Integer(left)),
        },
        ctx,
        false,
        group_order=arm_orders[k + 1],
        noop=existence,
        arm=true,
      ).rows
    if !rows.is_empty() {
      left = 0L
    } else if left > 0L {
      // The arm has no more rows than the OFFSET skips; an EXISTS-style run
      // counts them without their result columns, unless DISTINCT needs them.
      left -= select_relation_in(
          {
            ..arm,
            limit: Literal(Integer(left)),
            offset: Literal(Integer(0L)),
          },
          ctx,
          !arm.distinct,
          group_order=arm_orders[k + 1],
          noop=existence,
          arm=true,
        ).rows
        .length()
        .to_int64()
    }
    rows
  }
  let mut rows = if shared && last < 0 {
    streamed(core, -1, 0)
  } else {
    select_relation_in(
      core,
      ctx,
      false,
      group_order=arm_orders[0],
      noop=existence,
      arm=true,
    ).rows
  }
  fn same(a : Environment, b : Environment) -> Bool {
    a.length() == b.length() &&
    a
    .mapi((i, v) => {
      compare_stored(context.store, v.value, b[i].value, output[i].collation) ==
      0
    })
    .all(v => v)
  }
  if select.compound is Some(arms) {
    for k, pair in arms {
      let (op, arm) = pair
      if shared && k > last {
        if k == last + 1 && last >= 0 {
          // The rows computed whole meet the OFFSET and LIMIT first.
          let skip = left.min(rows.length().to_int64()).to_int()
          left -= skip.to_int64()
          rows = rows[skip:].to_array()
          if count >= 0L && rows.length().to_int64() > count {
            rows = rows[:count.to_int()].to_array()
          }
        }
        if count >= 0L && rows.length().to_int64() >= count {
          break
        }
        rows = rows + streamed(arm, k, rows.length())
        guard rows.length() <= 100000 else { fail("SQL result resource limit") }
        continue
      }
      let right = select_relation_in(
          arm,
          ctx,
          false,
          group_order=arm_orders[k + 1],
          noop=existence,
          arm=true,
        ).rows
      if op == "union all" {
        rows = rows + right
      } else {
        let candidates = if op == "union" { rows + right } else { rows }
        let next : Array[Environment] = []
        for row in candidates {
          let present = right.any(r => same(row, r))
          if op == "union" {
            let mut duplicate = -1
            for i, previous in next {
              if same(row, previous) {
                duplicate = i
                break
              }
            }
            if duplicate >= 0 {
              next[duplicate] = row
              continue
            }
          }
          if ((op == "intersect" && !present) || (op == "except" && present)) ||
            next.any(r => same(row, r)) {
            continue
          }
          next.push(row)
        }
        next.sort_by((a, b) => {
          for i, field in output {
            let c = compare_stored(
              context.store,
              a[i].value,
              b[i].value,
              field.collation,
            )
            if c != 0 {
              return c
            }
          }
          0
        })
        rows = next
      }
      guard rows.length() <= 100000 else { fail("SQL result resource limit") }
    }
  }
  rows = rows.map(row => row.mapi((i, b) => { ..output[i], value: b.value, }))
  let ranked = rows.mapi((i, row) => {
    output: row,
    context: { ..ctx, row, position: i, },
    keys: if CAP_QUERY_ORDER_BY {
      select.orders.map(o => {
        row[compound_order_index(
          select,
          ordering_expression(o.expression),
          output.length(),
        )].value
      })
    } else {
      []
    },
  })
  if CAP_QUERY_ORDER_BY {
    sort_query_rows(
      ranked,
      select.orders,
      select.orders.map(o => {
        match ordering_expression(o.expression) {
          Collate(_, name) => name
          _ =>
            output[compound_order_index(
              select,
              ordering_expression(o.expression),
              output.length(),
            )].collation
        }
      }),
    )
  }
  let selected = if !shared && limits is Some((count, start)) {
    ranked
    .mapi((i, r) => (i, r.output))
    .filter(p => {
      p.0.to_int64() >= start.max(0L) &&
      (count < 0L || p.0.to_int64() - start.max(0L) < count)
    })
    .map(p => p.1)
  } else {
    ranked.map(r => r.output)
  }
  {
    rows: if existence {
      selected.map(_ => [])
    } else {
      selected
    },
    template: output,
  }
}

///|
/// The DESC flags of the ORDER BY copy each arm of a compound takes, in arm
/// order (multiSelectOrderBy), when `ordered`. Below an operator other than
/// UNION ALL the copy goes on with each result column no term names,
/// ascending, and the arms below it take that longer copy, all ascending
/// when the compound has no ORDER BY: SQLite then drops their FROM
/// subqueries' ORDER BY as under one. The other arms take none.
fn compound_arm_orders(
  select : Selection,
  width : Int32,
  ordered : Bool,
) -> Array[Array[Bool]?] raise SqlError {
  let arms = select.compound.unwrap_or([])
  let (flags, extended) = if ordered {
    let named = select.orders.map(o => {
      compound_order_index(select, ordering_expression(o.expression), width)
    })
    let flags = select.orders.map(o => o.descending)
    (
      flags,
      flags +
      Array::makei(width, i => i)
      .filter(i => !named.contains(i))
      .map(_ => false),
    )
  } else {
    ([], Array::make(width, false))
  }
  Array::makei(arms.length() + 1, k => {
    let from = if k == 0 { 0 } else { k - 1 }
    let mut distinct = false
    for j = from; j < arms.length(); j = j + 1 {
      if arms[j].0 != "union all" {
        distinct = true
      }
    }
    if distinct {
      Some(extended)
    } else if ordered {
      Some(flags)
    } else {
      None
    }
  })
}

///|
fn compound_order_index(
  select : Selection,
  e : Expr,
  width : Int32,
) -> Int32 raise SqlError {
  let e = match e {
    Collate(inner, _) => inner
    _ => e
  }
  if e is Literal(Integer(n)) {
    guard n >= 1L && n <= width.to_int64() else {
      fail("ORDER BY position out of range")
    }
    return n.to_int() - 1
  }
  let arms = [select] + select.compound.unwrap_or([]).map(p => p.1)
  for arm in arms {
    for i, p in arm.projections {
      if (e is Column("", name) && identifier(name) == identifier(p.label)) ||
        @json.to_json(e) == @json.to_json(p.expression) {
        return i
      }
    }
  }
  fail("ORDER BY term does not match a result column")
}
