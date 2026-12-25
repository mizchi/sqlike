///|
#derive(FromJson)
priv struct QueryInput {
  name : String
  sql : String
}

///|
#derive(FromJson)
priv struct ProgramInput {
  schema : Array[String]
  queries : Array[QueryInput]
  storage : StoragePlan?
}

///|
/// A database holding a catalog's schema: CREATE TABLE / INDEX / VIEW /
/// TRIGGER only, with each trigger prepared.
fn catalog_database(schema : Array[String]) -> Database raise SqlError {
  let db = database_open()
  for sql in schema {
    let parser = lex(sql)
    parser.deferring = true
    let statement = parse_statement(parser)
    guard parser.parameter == 0 &&
      (
        statement is CreateTable(_, _) ||
        statement is RefusedTable(_, _, _, _) ||
        statement is CreateTableAs(_, _, _) ||
        statement is CreateObject(_, _)
      ) else {
      fail("schema catalog accepts CREATE TABLE/INDEX/VIEW/TRIGGER only")
    }
    if statement is CreateTableAs(_, select, _) {
      validate_ctas_selection(db.store, select, true, 0)
    }
    ignore(execute_statement(db.store, statement, []))
  }
  for object in db.store.objects {
    if object.kind == "trigger" {
      prepare_trigger(db.store, get_table(db.store, object.table), object)
    }
  }
  db
}

///|
/// A catalog query: no DDL and no writable PRAGMA.
fn catalog_statement(parsed : ParsedStatement) -> DataStatement raise SqlError {
  match parsed {
    Transaction(op, name) => PreparedTransaction(op, name)
    Select(select) => PreparedSelect(select)
    Pragma(name, table, None) => PreparedPragma(name, table)
    Insert(insert) => PreparedInsert(insert)
    Update(name, setters, predicate, returning) =>
      PreparedUpdate(name, setters, predicate, returning)
    Delete(name, predicate, returning) =>
      PreparedDelete(name, predicate, returning)
    _ => fail("runtime query catalog cannot contain DDL or writable PRAGMA")
  }
}

///|
pub fn compile_program(request : String) -> String {
  try {
    guard request.length() <= 1048576 else {
      fail("compiler input resource limit")
    }
    let input : ProgramInput = @json.from_json(@json.parse(request))
    let db = catalog_database(input.schema)
    let queries : Array[CompiledQuery] = []
    for query in input.queries {
      let parser = lex(query.sql)
      let statement = catalog_statement(parse_statement(parser))
      queries.push({
        name: query.name,
        parameters: parser.parameter,
        names: prepared_names(db.store, statement, parser.parameter),
        statement,
      })
    }
    // Declaration spelling is observable only through table_info/xinfo. Leave
    // other application artifacts byte-compatible and keep the AOT parser absent.
    if !queries.any(q => {
        match q.statement {
          PreparedPragma("table_info", _) | PreparedPragma("table_xinfo", _) =>
            true
          _ => false
        }
      }) {
      for table in db.store.tables {
        for col in table.columns {
          col.default_source = None
        }
      }
    }
    sequence_strip(db.store)
    let program : CompiledProgram = {
      format: "moon-aot@1",
      schema: db.store,
      queries,
      storage: input.storage,
    }
    let result = @json.to_json(program).stringify()
    ignore(Program::load(result))
    result
  } catch {
    error =>
      (
        {
          "error": match error {
            SqlError(message) => message
            SqliteError(msg=message, ..) => message
            _ => error.to_string()
          },
        } : Json).stringify()
  }
}
