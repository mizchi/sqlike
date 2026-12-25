///|
/// `sqlite3Isspace`: the ASCII white space SQLite trims.
fn sqlite_space(c : UInt16) -> Bool {
  c == 32 || (c >= 9 && c <= 13)
}

///|
/// `sqlite3Dequote`: when `text` starts with a quote, the text up to its
/// closing quote, with doubled quotes made single; otherwise `text`.
fn sqlite_dequote(text : String) -> String {
  guard text.length() > 0 else { return text }
  let first = text.unsafe_get(0).to_int()
  guard first == 39 || first == 34 || first == 96 || first == 91 else {
    return text
  }
  let close = if first == 91 { 93 } else { first }
  let out = StringBuilder()
  let mut from = 1
  let mut i = 1
  while i < text.length() {
    if text.unsafe_get(i).to_int() == close {
      out.write_string(text.unsafe_substring(start=from, end=i))
      guard i + 1 < text.length() && text.unsafe_get(i + 1).to_int() == close else {
        return out.to_string()
      }
      i += 1
      from = i
    }
    i += 1
  }
  out.write_string(text.unsafe_substring(start=from, end=text.length()))
  out.to_string()
}

///|
/// The end of the token of `sql` that starts at `i` (a code unit index): a
/// quoted name or string, a comment, a word, or one character.
fn sql_token_end(sql : String, i : Int32) -> Int32 {
  let n = sql.length()
  let c = sql.unsafe_get(i).to_int()
  if c == 39 || c == 34 || c == 96 || c == 91 {
    let close = if c == 91 { 93 } else { c }
    let mut j = i + 1
    while j < n {
      if sql.unsafe_get(j).to_int() == close {
        if close != 93 && j + 1 < n && sql.unsafe_get(j + 1).to_int() == close {
          j += 2
          continue
        }
        return j + 1
      }
      j += 1
    }
    n
  } else if c == 45 && i + 1 < n && sql.unsafe_get(i + 1).to_int() == 45 {
    let mut j = i
    while j < n && sql.unsafe_get(j).to_int() != 10 {
      j += 1
    }
    j
  } else if c == 47 && i + 1 < n && sql.unsafe_get(i + 1).to_int() == 42 {
    let mut j = i + 2
    while j + 1 < n &&
          !(sql.unsafe_get(j).to_int() == 42 &&
          sql.unsafe_get(j + 1).to_int() == 47) {
      j += 1
    }
    if j + 2 < n {
      j + 2
    } else {
      n
    }
  } else if c == 95 || c >= 128 || ((c | 32) >= 97 && (c | 32) <= 122) {
    let mut j = i + 1
    while j < n {
      let d = sql.unsafe_get(j).to_int()
      guard d == 95 ||
        d == 36 ||
        d >= 128 ||
        (d >= 48 && d <= 57) ||
        ((d | 32) >= 97 && (d | 32) <= 122) else {
        break
      }
      j += 1
    }
    j
  } else {
    i + 1
  }
}

///|
/// The name SQLite gives the `index`-th CHECK of a CREATE TABLE text, as
/// `sqlite3AddCheckConstraint` sets it: the CONSTRAINT name in effect, else
/// the text between the parentheses without surrounding white space. Both
/// are dequoted (`CHECK("a b" > 0)` is named `a b`). A CONSTRAINT name holds
/// for the rest of its column definition and, after the last column, the
/// first table constraint; `sqlite3AddColumn` and a comma between table
/// constraints clear it. SQLite reads these from the schema text, which
/// ALTER TABLE rewrites, so they follow renames and added columns.
fn check_constraint_name(sql : String, index : Int32) -> String? {
  let n = sql.length()
  let mut i = 0
  // The column list starts at the first parenthesis outside a quote.
  while i < n && sql.unsafe_get(i).to_int() != 40 {
    i = sql_token_end(sql, i)
  }
  i += 1
  let mut depth = 0
  let mut item = true
  let mut constraints = false
  let mut name : String? = None
  let mut seen = 0
  let mut pending_name = false
  let mut pending_check = false
  while i < n {
    let c = sql.unsafe_get(i).to_int()
    if c <= 32 {
      i += 1
      continue
    }
    let end = sql_token_end(sql, i)
    let word = sql.unsafe_substring(start=i, end~)
    let comment = word.has_prefix("--") || word.has_prefix("/*")
    if comment {
      i = end
      continue
    }
    if depth == 0 && item {
      item = false
      let key = identifier(word)
      let table = ["constraint", "primary", "unique", "check", "foreign"].contains(
        key,
      )
      // The comma before the first table constraint is not `tconscomma`.
      if !table || constraints {
        name = None
      }
      constraints = constraints || table
    }
    if pending_name {
      pending_name = false
      name = Some(sqlite_dequote(word))
    } else if c == 40 {
      if depth == 0 && pending_check {
        pending_check = false
        // The matching parenthesis ends the expression.
        let start = end
        let mut level = 1
        let mut j = start
        while j < n {
          let d = sql.unsafe_get(j).to_int()
          if d == 40 {
            level += 1
          } else if d == 41 {
            level -= 1
            if level == 0 {
              break
            }
          }
          j = sql_token_end(sql, j)
        }
        if seen == index {
          match name {
            Some(label) => return Some(label)
            None => {
              let mut a = start
              let mut b = if j < n { j } else { n }
              while a < b && sqlite_space(sql.unsafe_get(a)) {
                a += 1
              }
              while b > a && sqlite_space(sql.unsafe_get(b - 1)) {
                b -= 1
              }
              return Some(sqlite_dequote(sql.unsafe_substring(start=a, end=b)))
            }
          }
        }
        seen += 1
        i = if j + 1 < n { j + 1 } else { n }
        continue
      }
      depth += 1
    } else if c == 41 {
      if depth == 0 {
        break
      }
      depth -= 1
    } else if depth == 0 && c == 44 {
      item = true
    } else if depth == 0 {
      let key = identifier(word)
      if key == "constraint" {
        pending_name = true
      } else if key == "check" {
        pending_check = true
      }
    }
    i = end
  }
  None
}

///|
/// The name token of a schema object's CREATE text as written, quotes
/// included (the text SQLite prints with `%T`). SQLike's CREATE text reads
/// `CREATE [UNIQUE] kind name`, and of `schema.name` SQLite prints the name.
fn created_name_token(sql : String) -> String? {
  let mut i = 0
  let mut words = 0
  let mut name_at = 2
  let mut name : String? = None
  while i < sql.length() {
    if sqlite_space(sql.unsafe_get(i)) {
      i += 1
      continue
    }
    let end = sql_token_end(sql, i)
    let token = sql.unsafe_substring(start=i, end~)
    i = end
    if token.has_prefix("--") || token.has_prefix("/*") {
      continue
    }
    if name is Some(_) {
      guard token == "." else { return name }
      name = None
      name_at = words + 1
    } else if words == name_at {
      name = Some(token)
    } else if words == 1 && identifier(token) == "unique" {
      name_at = 3
    }
    words += 1
  }
  name
}

///|
/// `sqlite3StartTable`, `sqlite3CreateIndex` and `sqlite3BeginTrigger` when
/// the name is taken: a table or view prints the existing object's kind and
/// the new name token as written, an index and the other kind the name.
fn schema_exists_message(
  kind : String,
  existing : String,
  name : String,
  sql : String,
) -> String {
  let written = created_name_token(sql).unwrap_or(name)
  match (kind, existing) {
    ("index", "index") => "index \{name} already exists"
    ("index", _) => "there is already a table named \{name}"
    (_, "index") => "there is already an index named \{name}"
    ("trigger", _) => "trigger \{written} already exists"
    _ => "\{existing} \{written} already exists"
  }
}

///|
/// The table an INSERT, UPDATE or DELETE writes: `sqlite3IsReadOnly` refuses
/// a view (SQLike has no INSTEAD OF triggers) by the name the schema stores.
fn dml_table(store : Store, name : String) -> Table raise SqlError {
  let key = identifier(name)
  for table in store.tables {
    if matches_identifier(table.name, key) {
      return table
    }
  }
  for o in store.objects {
    if o.kind == "view" && identifier(o.name) == key {
      fail("cannot modify \{o.name} because it is a view")
    }
  }
  fail("no such table: " + name)
}

///|
/// `sqlite3AddPrimaryKey` on a second PRIMARY KEY.
fn more_than_one_primary(table : String) -> String {
  "table \"\{trace_unmarked(table)}\" has more than one primary key"
}

///|
/// Whether a DEFAULT expression reads a value `sqlite3ExprIsConstantOrFunction`
/// refuses: a column, a parameter or a subquery.
fn default_reads(e : Expr) -> Bool {
  let mut found = false
  random_visit(e, x => {
    if x
      is (Column(_, _)
      | Parameter(_)
      | InSelect(_, _)
      | ScalarSelect(_)
      | Exists(_)) {
      found = true
    }
    !found
  })
  found
}

///|
/// SQLite 3.53.4's built-in functions as `pragma_function_list` lists them in
/// the Node build: each name with its argument counts (-1 any number, -3 one
/// or more, -4 two or more), `w` for an aggregate or window function, `a` for
/// an aggregate only. Read only to word errors.
let sqlite_functions : String = " abs:1 acos:1 acosh:1 asin:1 asinh:1 atan:1 atan2:2 atanh:1 avg:1w " +
  "bm25:-1 ceil:1 ceiling:1 changes:0 char:-1 coalesce:-4 concat:-3 " +
  "concat_ws:-4 cos:1 cosh:1 count:0w,1w cume_dist:0w current_date:0 " +
  "current_time:0 current_timestamp:0 date:-1 datetime:-1 degrees:1 " +
  "dense_rank:0w exp:1 first_value:1w floor:1 format:-1 " +
  "fts3_tokenizer:1,2 fts5:1 fts5_get_locale:-1 fts5_insttoken:1 " +
  "fts5_locale:2 fts5_source_id:0 geopoly_area:1 geopoly_bbox:1 " +
  "geopoly_blob:1 geopoly_ccw:1 geopoly_contains_point:3 geopoly_debug:1 " +
  "geopoly_group_bbox:1a geopoly_json:1 geopoly_overlap:2 " +
  "geopoly_regular:4 geopoly_svg:-1 geopoly_within:2 geopoly_xform:7 " +
  "glob:2 group_concat:1w,2w hex:1 highlight:-1 if:-4 ifnull:2 iif:-4 " +
  "instr:2 json:1 json_array:-1 json_array_insert:-1 " +
  "json_array_length:1,2 json_error_position:1 json_extract:-1 " +
  "json_group_array:1w json_group_object:2w json_insert:-1 json_object:-1 " +
  "json_patch:2 json_pretty:1,2 json_quote:1 json_remove:-1 " +
  "json_replace:-1 json_set:-1 json_type:1,2 json_valid:1,2 jsonb:1 " +
  "jsonb_array:-1 jsonb_array_insert:-1 jsonb_extract:-1 " +
  "jsonb_group_array:1w jsonb_group_object:2w jsonb_insert:-1 " +
  "jsonb_object:-1 jsonb_patch:2 jsonb_remove:-1 jsonb_replace:-1 " +
  "jsonb_set:-1 julianday:-1 lag:1w,2w,3w last_insert_rowid:0 " +
  "last_value:1w lead:1w,2w,3w length:1 like:2,3 likelihood:2 likely:1 " +
  "ln:1 load_extension:1,2 log:1,2 log10:1 log2:1 lower:1 ltrim:1,2 " +
  "match:2 matchinfo:1,2 max:-3,1w median:1w min:-3,1w mod:2 nth_value:2w " +
  "ntile:1w nullif:2 octet_length:1 offsets:1 optimize:1 percent_rank:0w " +
  "percentile:2w percentile_cont:2w percentile_disc:2w pi:0 pow:2 power:2 " +
  "printf:-1 quote:1 radians:1 random:0 randomblob:1 rank:0w replace:3 " +
  "round:1,2 row_number:0w rtreecheck:-1 rtreedepth:1 rtreenode:2 " +
  "rtrim:1,2 sign:1 sin:1 sinh:1 snippet:-1 sqlite_compileoption_get:1 " +
  "sqlite_compileoption_used:1 sqlite_log:2 sqlite_source_id:0 " +
  "sqlite_version:0 sqrt:1 strftime:-1 string_agg:2w substr:2,3 " +
  "substring:2,3 subtype:1 sum:1w tan:1 tanh:1 time:-1 timediff:2 " +
  "total:1w total_changes:0 trim:1,2 trunc:1 typeof:1 unhex:1,2 unicode:1 " +
  "unistr:1 unistr_quote:1 unixepoch:-1 unlikely:1 upper:1 zeroblob:1 "

///|
/// The `count+type` entries of `name` in `sqlite_functions`, or "".
fn sqlite_function_entries(name : String) -> String {
  let key = " " + name + ":"
  guard sqlite_functions.find(key) is Some(at) else { return "" }
  let start = at + key.length()
  let mut end = start
  while end < sqlite_functions.length() &&
        sqlite_functions.unsafe_get(end).to_int() != 32 {
    end += 1
  }
  sqlite_functions.unsafe_substring(start~, end~)
}

///|
/// The types (`s`, `w`, `a`) SQLite gives `name` called with `arity`
/// arguments, as `matchQuality` matches the counts; "" when none matches.
fn sqlite_function_types(name : String, arity : Int32) -> String {
  let out = StringBuilder()
  for part in sqlite_function_entries(name).split(",") {
    let entry = part.to_owned()
    guard entry.length() > 0 else { continue }
    let last = entry.unsafe_get(entry.length() - 1).to_int()
    let typed = last == 119 || last == 97
    let digits = entry.unsafe_substring(
      start=0,
      end=entry.length() - (if typed { 1 } else { 0 }),
    )
    let count = @string.parse_int(digits) catch { _ => continue }
    if count == arity ||
      count == -1 ||
      (count == -3 && arity >= 1) ||
      (count == -4 && arity >= 2) {
      out.write_char(if typed { last.unsafe_to_char() } else { 's' })
    }
  }
  out.to_string()
}

///|
/// SQLite's window functions that are not aggregates (`SQLITE_FUNC_WINDOW`).
fn sqlite_window_only(name : String) -> Bool {
  [
    "row_number", "rank", "dense_rank", "percent_rank", "cume_dist", "ntile", "lag",
    "lead", "first_value", "last_value", "nth_value",
  ].contains(name)
}

///|
/// How the SQL last parsed spells each function name with each count of
/// arguments, for errors that print the name as written (`%#T`): the first
/// spelling in a parse, which `lex` numbers. One kept for a later parse that
/// does not use it lets a view or trigger parsed while a statement is
/// prepared leave it; the count tells `abs(1)` from `ABS()`.
let call_spellings : Map[(String, Int32), (Int32, String)] = Map([])

///|
let spelling_parse : Ref[Int32] = Ref(0)

///|
fn remember_spelling(name : String, arity : Int32, word : String) -> Unit {
  guard !CAP_CATALOG_SPECIALIZED else { return }
  match call_spellings.get((name, arity)) {
    Some((parse, _)) if parse == spelling_parse.val => ()
    _ => {
      if call_spellings.length() >= 1024 {
        call_spellings.clear()
      }
      call_spellings[(name, arity)] = (spelling_parse.val, word)
    }
  }
}

///|
/// The column references written in double quotes, for the hint SQLite adds
/// when one is not a column (`EP_DblQuoted`): the parser's nodes, so the same
/// name written bare gives none.
let double_quoted_columns : Array[Expr] = []

///|
fn remember_double_quoted(column : Expr) -> Unit {
  guard !CAP_CATALOG_SPECIALIZED else { return }
  if double_quoted_columns.length() >= 1024 {
    double_quoted_columns.clear()
  }
  double_quoted_columns.push(column)
}

///|
fn double_quoted(column : Expr) -> Bool {
  !CAP_CATALOG_SPECIALIZED &&
  double_quoted_columns.iter().any(c => physical_equal(c, column))
}

///|
fn call_spelling(name : String, arity : Int32) -> String {
  guard !CAP_CATALOG_SPECIALIZED else { return name }
  match call_spellings.get((name, arity)) {
    Some((_, word)) => word
    None => name
  }
}

///|
/// Why SQLite refuses a call that SQLike cannot run, as `resolveExprStep`
/// words it: an unknown name, a count no definition takes, a window function
/// without OVER. A call SQLite would run keeps SQLike's own refusal.
fn function_call_error(name : String, arity : Int32) -> String {
  let unsupported = "unsupported SQL function or arity: " + name
  guard !CAP_CATALOG_SPECIALIZED else { return unsupported }
  // A row value where one value is wanted; SQLite finds it when it codes.
  if name == "$row" {
    return "row value misused"
  }
  guard !name.has_prefix("$") else { return unsupported }
  let spelled = call_spelling(name, arity)
  if sqlite_function_entries(name) == "" {
    "no such function: " + spelled
  } else if sqlite_function_types(name, arity) == "" {
    "wrong number of arguments to function " + spelled + "()"
  } else if sqlite_window_only(name) {
    "misuse of window function " + spelled + "()"
  } else {
    unsupported
  }
}

///|
/// The same for a call with OVER: a function that is not a window function
/// in SQLite `may not be used as a window function`.
fn window_call_error(name : String, arity : Int32) -> String {
  let unsupported = "unsupported SQL window function: " + name
  guard !CAP_CATALOG_SPECIALIZED else { return unsupported }
  let spelled = call_spelling(name, arity)
  let types = sqlite_function_types(name, arity)
  let entries = sqlite_function_entries(name)
  // For a count it does not take, `resolveExprStep` reads the name's first
  // definition, which for min() and max() is the scalar one.
  let first = entries.find(",").unwrap_or(entries.length())
  if entries == "" {
    "no such function: " + spelled
  } else if types == "" && entries.unsafe_get(first - 1).to_int() == 119 {
    "wrong number of arguments to function " + spelled + "()"
  } else if !types.contains("w") {
    spelled + "() may not be used as a window function"
  } else {
    unsupported
  }
}

///|
/// Why SQLike refuses DISTINCT with other than one argument, or FILTER, on a
/// call `spelled` so: SQLite's error for an unknown name, a count it does not
/// take, or (for FILTER) a function that is not an aggregate; otherwise
/// SQLite would run it and the refusal is SQLike's own.
fn aggregate_clause_error(
  spelled : String,
  arity : Int32,
  clause : String,
) -> String {
  let name = identifier(spelled)
  let types = sqlite_function_types(name, arity)
  if sqlite_function_entries(name) == "" {
    "no such function: " + spelled
  } else if types == "" {
    "wrong number of arguments to function " + spelled + "()"
  } else if types.contains("w") || types.contains("a") {
    if clause == "DISTINCT" {
      "DISTINCT aggregates must have exactly one argument"
    } else {
      "unsupported SQL \{clause} on " + name
    }
  } else if clause == "FILTER" {
    "FILTER may not be used with non-aggregate " + spelled + "()"
  } else {
    "unsupported SQL \{clause} on " + name
  }
}

///|
/// How deep `prepare_expression` is in one expression; 0 outside, and inside
/// a SELECT, which resolves on its own.
let prepare_depth : Ref[Int32] = Ref(0)

///|
/// The error the expression being prepared has recorded on a function, the
/// last one, which SQLite reports once the walk ends.
let pending_function_error : Ref[String?] = Ref(None)

///|
/// Raised to stop the walk of an expression, as `resolveExprStep` does at a
/// node that is not a name or a function once an error is recorded; the
/// function whose arguments are walked stops there and the walk goes on.
let prepare_abort : String = "\u{1}prepare abort"

///|
fn walk_stops_at(e : Expr) -> Bool {
  match e {
    Column(_, _) | TruthLiteral(_) | CurrentTime(_) | RowNumber(_) => false
    Window(_, _, _, _, _) => false
    Call(name, _) => name == "in" || name.has_prefix("$")
    _ => true
  }
}

///|
/// The CREATE TABLE definition error being raised. `sqlite3StartTable`
/// checks the name before the definition, which it skips if the name is
/// taken; the parser carries the error to that check.
let definition_refusal : Ref[String?] = Ref(None)

///|
fn[X] refuse_definition(message : String) -> X raise SqlError {
  definition_refusal.val = Some(message)
  fail(message)
}

///|
/// The nodes SQLite resolves as functions: LIKE is like(y, x).
fn prepare_function_node(e : Expr) -> Bool {
  match e {
    Window(_, _, _, _, _) | Binary("like", _, _) => true
    Call(name, _) => name != "in" && !name.has_prefix("$")
    _ => false
  }
}

///|
/// Errors that SQLite meets while it resolves names, after a function error
/// it has recorded: they stop the walk and are the error reported. SQLike's
/// own refusals are not among them; SQLite would have gone on.
fn resolution_error(message : String) -> Bool {
  [
    "no such column", "ambiguous column name", "no such table", "no such function",
    "wrong number of arguments", "misuse of ",
  ].any(prefix => message.has_prefix(prefix)) ||
  message.contains("may not be used")
}

///|
/// `resolveExprStep` records an error on a function and still resolves its
/// arguments, in the same context, so a later error replaces it. Errors
/// SQLite finds after names resolve (json.c's, when the call runs; a misused
/// row value, when it codes) replace none.
fn defer_function_error(
  message : String,
  args : Array[Expr],
  ctx : Evaluation,
  aggregates : Bool,
  windows : Bool,
) -> Unit raise SqlError {
  guard !CAP_CATALOG_SPECIALIZED && prepare_depth.val > 0 else { fail(message) }
  let late = (message.has_prefix("json_") && message.contains(" number of ")) ||
    message == "row value misused"
  if !late || pending_function_error.val is None {
    pending_function_error.val = Some(message)
  }
  for arg in args {
    let value = call_argument_value(arg)
    if value is Star(_) {
      continue
    }
    let stopped = try {
      prepare_expression(value, ctx, aggregates, windows)
      false
    } catch {
      SqlError(raised) if raised == prepare_abort => true
      error => raise error
    }
    if stopped {
      break
    }
  }
}

///|
/// An argument without the DISTINCT, ORDER BY and FILTER that the parser
/// wraps around it.
fn call_argument_value(e : Expr) -> Expr {
  match e {
    Call("$distinct" | "$filter" | "$aggregate-order", [inner, ..]) =>
      call_argument_value(inner)
    _ => e
  }
}

///|
/// Starts the preparation of a separate SELECT, or of a probe, whose errors
/// are its own; `prepare_restore` ends it.
fn prepare_isolate() -> (Int32, String?) {
  guard !CAP_CATALOG_SPECIALIZED else { return (0, None) }
  let outer = (prepare_depth.val, pending_function_error.val)
  prepare_depth.val = 0
  pending_function_error.val = None
  outer
}

///|
fn prepare_restore(outer : (Int32, String?)) -> Unit {
  guard !CAP_CATALOG_SPECIALIZED else { return }
  prepare_depth.val = outer.0
  pending_function_error.val = outer.1
}

///|
fn[T] prepare_apart(f : () -> T raise SqlError) -> T raise SqlError {
  let outer = prepare_isolate()
  defer prepare_restore(outer)
  f()
}

///|
/// `sqlite3SubselectError`.
fn sub_select_width(columns : Int32, expected : Int32) -> String {
  "sub-select returns \{columns} columns - expected \{expected}"
}

///|
let natural_join_constraint : String = "a NATURAL join may not have an ON or USING clause"

///|
let variable_number_range : String = "variable number must be between ?1 and ?32766"

///|
/// json.c's error for a path it cannot read, which `%Q` quotes.
fn bad_json_path(path : String) -> String {
  "bad JSON path: '" + path.replace_all(old="'", new="''") + "'"
}

///|
/// json.c's error for a call with a count of arguments it refuses when it
/// runs, for the JSON functions SQLike checks while it prepares.
fn json_count_error(name : String, arity : Int32) -> String? {
  let base = if name.has_prefix("jsonb_") {
    "json_" + name.unsafe_substring(start=6, end=name.length())
  } else {
    name
  }
  match base {
    "json_object" if arity % 2 == 1 =>
      Some("json_object() requires an even number of arguments")
    "json_set" | "json_insert" | "json_replace" | "json_array_insert" if arity >=
      2 &&
      arity % 2 == 0 => Some(base + "() needs an odd number of arguments")
    _ => None
  }
}
