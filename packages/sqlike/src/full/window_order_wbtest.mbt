///|
/// Legacy catalogs store a top-level row_number() as RowNumber. It must take
/// the place of row_number() OVER (ORDER BY …) in the window levels, so the
/// rows, their numbers and the ORDER BY copy match the window form.
test "legacy RowNumber projections order rows as their row_number() window" {
  let db = database_open()
  ignore(
    database_exec(
      db, "CREATE TABLE t(id INTEGER PRIMARY KEY, b, c)", "[]", false,
    ),
  )
  ignore(
    database_exec(
      db, "INSERT INTO t VALUES(1,30,'x'),(2,10,'y'),(3,20,'x'),(4,10,'z'),(5,10,'x'),(6,20,'y')",
      "[]", false,
    ),
  )
  for
    sql in [
      "SELECT id, row_number() OVER (ORDER BY b), rank() OVER (PARTITION BY c) FROM t",
      "SELECT id, row_number() OVER (ORDER BY b) AS r, rank() OVER (PARTITION BY c) FROM t ORDER BY r",
      "SELECT id, row_number() OVER (ORDER BY b DESC), sum(id) OVER (PARTITION BY c ORDER BY id) FROM t ORDER BY 2 LIMIT 4",
    ] {
    guard parse_statement(lex(sql)) is Select(select) else { fail(sql) }
    let legacy = {
      ..select,
      projections: select.projections.mapi((i, p) => {
        if i == 1 && p.expression is Window("row_number", _, _, orders, _) {
          { ..p, expression: RowNumber(orders), }
        } else {
          p
        }
      }),
    }
    assert_true(legacy.projections[1].expression is RowNumber(_))
    let read = fn(s : Selection) raise {
      select_rows(db.store, s, [], 0).map(row => row.map(b => b.value))
    }
    let expected = read(select)
    assert_true(read(legacy) == expected)
    assert_eq(expected.length(), if sql.has_suffix("LIMIT 4") { 4 } else { 6 })
  }
}
