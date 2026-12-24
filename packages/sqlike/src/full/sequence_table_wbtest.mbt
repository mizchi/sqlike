///|
test "the hand-built sqlite_sequence table is the one its SQL parses to" {
  guard parse_statement(lex(sequence_table_sql)) is CreateTable(parsed, _) else {
    fail("sqlite_sequence")
  }
  let built = new_sequence_table()
  assert_eq(built.sql, parsed.sql)
  assert_eq(table_definition(built), table_definition(parsed))
  assert_true(
    built.columns.map(c => c.default_source) ==
    parsed.columns.map(c => c.default_source),
  )
}
