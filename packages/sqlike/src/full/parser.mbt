///|
/// Tokens retain byte offsets so SQLite's unaliased result labels are preserved.
priv struct Token {
  word : String
  kind : Int32
  start : Int32
  end : Int32
}

///|
priv struct Parser {
  source : Bytes
  tokens : Array[Token]
  mut position : Int32
  mut parameter : Int32
  mut derived : Int32
  parameter_names : Map[String, Int32]
  mut depth : Int32
  // The column names of PRIMARY KEY, UNIQUE and FOREIGN KEY table
  // constraints, which a table keeps only as column positions.
  listed : Array[String]
  // For a statement to run: a CREATE TABLE definition error becomes a
  // `RefusedTable`, which checks the name first. Stored SQL keeps the error.
  mut deferring : Bool
}

///|
/// The WITH clause of a SELECT or of an UPDATE, as written.
priv struct ParsedWith {
  ctes : Array[(String, Selection)]
  recursive : Bool?
  names : Array[(String, Array[String])]
}

///|
fn sql_digit(c : Byte, hex : Bool) -> Int32 {
  if c >= b'0' && c <= b'9' {
    c.to_int() - 48
  } else if hex && c >= b'a' && c <= b'f' {
    c.to_int() - 87
  } else if hex && c >= b'A' && c <= b'F' {
    c.to_int() - 55
  } else {
    -1
  }
}

///|
/// Separators belong to SQL source only, never numeric TEXT conversion.
fn sql_digits(bytes : Bytes, start : Int32, hex : Bool) -> Int32 raise SqlError {
  let mut i = start
  while i < bytes.length() {
    if sql_digit(bytes[i], hex) >= 0 {
      i += 1
    } else if bytes[i] == b'_' {
      guard i > start &&
        i + 1 < bytes.length() &&
        sql_digit(bytes[i - 1], hex) >= 0 &&
        sql_digit(bytes[i + 1], hex) >= 0 else {
        fail("invalid SQL numeric separator")
      }
      i += 1
    } else {
      break
    }
  }
  i
}

///|
fn sql_number(text : String) -> Value raise SqlError {
  let bytes = @utf8.encode(text)
  if bytes.length() >= 2 &&
    bytes[0] == b'0' &&
    (bytes[1] == b'x' || bytes[1] == b'X') {
    let mut number = 0UL
    for i in 2..<bytes.length() {
      guard number <= 0x0FFFFFFFFFFFFFFFUL else { fail("hex literal too big") }
      number = (number << 4) | sql_digit(bytes[i], true).to_uint64()
    }
    Integer(number.reinterpret_as_int64())
  } else {
    parse_number(text)
  }
}

///|
fn sql_integer_min(e : Expr) -> Bool {
  match e {
    Literal(Integer(-9223372036854775808L)) => true
    Unary("+", e) => sql_integer_min(e)
    _ => false
  }
}

///|
fn lex(sql : String) -> Parser raise SqlError {
  let bytes = @utf8.encode(sql)
  guard !bytes.to_array().contains(b'\x00') else {
    fail("SQL source contains NUL")
  }
  guard bytes.length() <= 1048576 else { fail("SQL resource limit") }
  spelling_parse.val += 1
  let tokens : Array[Token] = []
  let mut i = 0
  while i < bytes.length() {
    let start = i
    let c = bytes[i].to_int()
    if c <= 32 {
      i += 1
      continue
    }
    if c == 45 && i + 1 < bytes.length() && bytes[i + 1] == b'-' {
      while i < bytes.length() && bytes[i] != b'\n' {
        i += 1
      }
      continue
    }
    if c == 47 && i + 1 < bytes.length() && bytes[i + 1] == b'*' {
      i += 2
      while i + 1 < bytes.length() &&
            !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
        i += 1
      }
      guard i + 1 < bytes.length() else { fail("unterminated SQL comment") }
      i += 2
      continue
    }
    if c == 39 || c == 34 || c == 96 || c == 91 {
      let end = if c == 91 { 93 } else { c }
      i += 1
      let b = @buffer.Buffer()
      let mut closed = false
      while i < bytes.length() {
        let ch = bytes[i]
        i += 1
        if ch.to_int() == end {
          if end != 93 && i < bytes.length() && bytes[i].to_int() == end {
            b.write_byte(ch)
            i += 1
          } else {
            closed = true
            break
          }
        } else {
          b.write_byte(ch)
        }
      }
      guard closed else { fail("unterminated SQL quote") }
      let word = @utf8.decode_lossy(b.to_bytes())
      tokens.push({ word, kind: if c == 39 { 1 } else { 2 }, start, end: i, })
    } else if c == 58 || c == 64 || c == 36 {
      i += 1
      let mut count = 0
      while i < bytes.length() {
        let ch = bytes[i].to_int()
        if (ch >= 65 && ch <= 90) ||
          (ch >= 97 && ch <= 122) ||
          (ch >= 48 && ch <= 57) ||
          ch == 95 ||
          ch == 36 ||
          ch >= 128 {
          count += 1
          i += 1
        } else if ch == 58 && i + 1 < bytes.length() && bytes[i + 1] == b':' {
          i += 2
        } else if ch == 40 && count > 0 {
          i += 1
          while i < bytes.length() && bytes[i] != b')' && bytes[i].to_int() > 32 {
            i += 1
          }
          guard i < bytes.length() && bytes[i] == b')' else {
            fail("invalid SQL parameter")
          }
          i += 1
          break
        } else {
          break
        }
      }
      guard count > 0 else { fail("invalid SQL parameter") }
      tokens.push({
        word: @utf8.decode_lossy(bytes[start:i]),
        kind: 5,
        start,
        end: i,
      })
    } else if (c >= 48 && c <= 57) ||
      (
        c == 46 &&
        i + 1 < bytes.length() &&
        bytes[i + 1] >= b'0' &&
        bytes[i + 1] <= b'9'
      ) {
      // ?NNN uses decimal digits without separators or other literal syntax.
      let parameter = !tokens.is_empty() &&
        tokens[tokens.length() - 1].word == "?" &&
        tokens[tokens.length() - 1].end == start
      if parameter {
        while i < bytes.length() && bytes[i] >= b'0' && bytes[i] <= b'9' {
          i += 1
        }
      } else if c == 48 &&
        i + 1 < bytes.length() &&
        (bytes[i + 1] == b'x' || bytes[i + 1] == b'X') {
        i = sql_digits(bytes, i + 2, true)
        guard i > start + 2 else { fail("invalid SQL hex literal") }
      } else {
        i = sql_digits(bytes, i, false)
        if i < bytes.length() && bytes[i] == b'.' {
          i += 1
          i = sql_digits(bytes, i, false)
        }
        if i < bytes.length() && (bytes[i] == b'e' || bytes[i] == b'E') {
          i += 1
          if i < bytes.length() && (bytes[i] == b'+' || bytes[i] == b'-') {
            i += 1
          }
          let first = i
          i = sql_digits(bytes, i, false)
          guard i > first else { fail("invalid SQL numeric exponent") }
        }
      }
      if !parameter && i < bytes.length() {
        let n = bytes[i].to_int()
        guard !((n >= 65 && n <= 90) ||
          (n >= 97 && n <= 122) ||
          n == 95 ||
          n >= 128) else {
          fail("invalid SQL number")
        }
      }
      tokens.push({
        word: @utf8.decode_lossy(bytes[start:i]).replace_all(old="_", new=""),
        kind: 3,
        start,
        end: i,
      })
    } else if (c >= 65 && c <= 90) ||
      (c >= 97 && c <= 122) ||
      c == 95 ||
      c >= 128 {
      i += 1
      while i < bytes.length() {
        let n = bytes[i].to_int()
        if (n >= 65 && n <= 90) ||
          (n >= 97 && n <= 122) ||
          (n >= 48 && n <= 57) ||
          n == 95 ||
          n >= 128 {
          i += 1
        } else {
          break
        }
      }
      tokens.push({
        word: @utf8.decode_lossy(bytes[start:i]),
        kind: 0,
        start,
        end: i,
      })
    } else {
      i += 1
      if i < bytes.length() {
        let pair = @utf8.decode_lossy(bytes[start:i + 1])
        if ["<=", ">=", "!=", "<>", "==", "||", "<<", ">>", "->"].contains(pair) {
          i += 1
          if pair == "->" && i < bytes.length() && bytes[i] == b'>' {
            i += 1
          }
        }
      }
      tokens.push({
        word: @utf8.decode_lossy(bytes[start:i]),
        kind: 4,
        start,
        end: i,
      })
    }
    guard tokens.length() <= 10000 else { fail("SQL token resource limit") }
  }
  tokens.push({ word: "", kind: 4, start: i, end: i, })
  {
    source: bytes,
    tokens,
    position: 0,
    parameter: 0,
    derived: 0,
    parameter_names: Map([]),
    depth: 0,
    listed: [],
    deferring: false,
  }
}

///|
fn Parser::peek(p : Parser) -> String {
  let t = p.tokens[p.position]
  if t.kind == 1 || t.kind == 2 {
    "quoted"
  } else {
    identifier(t.word)
  }
}

///|
fn Parser::take(p : Parser, word : String) -> Bool {
  if p.peek() == word {
    p.position += 1
    true
  } else {
    false
  }
}

///|
fn Parser::expect(p : Parser, word : String) -> Unit raise SqlError {
  guard p.take(word) else {
    let token = p.tokens[p.position]
    // SQLite's parser reports a statement cut short this way.
    guard token.kind != 4 || token.word != "" else { fail("incomplete input") }
    fail("SQL syntax: expected " + word + ", found " + token.word)
  }
}

///|
fn Parser::name(p : Parser) -> String raise SqlError {
  let t = p.tokens[p.position]
  guard t.kind == 0 || t.kind == 2 else {
    fail("SQL syntax: expected identifier")
  }
  p.position += 1
  t.word
}

///|
/// The `nm` after CONSTRAINT, which parse.y also takes as a string.
fn Parser::constraint_name(p : Parser) -> Unit raise SqlError {
  if p.tokens[p.position].kind == 1 {
    p.position += 1
  } else {
    ignore(p.name())
  }
}

///|
/// `PRAGMA [main.]name [= value | (value)]` as parse.y has it. pragma.c reads
/// the text of the value (`nmnum` or `minus_num`), so a number keeps its token
/// text (`1e3`, `0x10`) and minus sign. The value of a table PRAGMA, and of
/// the read-only integrity_check and quick_check, is its table name, in either
/// form. SQLike has only the main schema.
fn Parser::pragma(p : Parser) -> ParsedStatement raise SqlError {
  let first = p.name()
  let name = if p.take(".") {
    guard identifier(first) == "main" else {
      fail("unsupported PRAGMA schema: " + first)
    }
    identifier(p.name())
  } else {
    identifier(first)
  }
  let value = if p.take("=") {
    p.pragma_value()
  } else if p.take("(") {
    let value = p.pragma_value()
    p.expect(")")
    value
  } else {
    return Pragma(name, "", None)
  }
  if [
      "table_info", "table_xinfo", "table_list", "index_list", "index_info", "index_xinfo",
      "foreign_key_list", "foreign_key_check", "integrity_check", "quick_check",
    ].contains(name) {
    Pragma(name, value, None)
  } else {
    Pragma(name, "", Some(Literal(Text(value))))
  }
}

///|
/// The text of a PRAGMA value: a number with an optional sign, a name that is
/// not a reserved word, or a string. Parameters and expressions are syntax
/// errors, as in SQLite.
fn Parser::pragma_value(p : Parser) -> String raise SqlError {
  let token = p.tokens[p.position]
  let sign = if token.kind == 4 && (token.word == "-" || token.word == "+") {
    p.position += 1
    token.word
  } else {
    ""
  }
  let token = p.tokens[p.position]
  let text = @utf8.decode_lossy(p.source[token.start:token.end])
  let valid = if token.kind == 3 {
    // A digit separator makes the token a QNUMBER, which parse.y rejects here.
    !text.contains("_")
  } else if sign != "" {
    false
  } else if token.kind == 1 || token.kind == 2 {
    true
  } else {
    token.kind == 0 &&
    ![
      "add", "all", "alter", "and", "as", "autoincrement", "between", "case", "check",
      "collate", "commit", "constraint", "create", "deferrable", "distinct", "drop",
      "else", "escape", "except", "exists", "foreign", "from", "group", "having",
      "in", "index", "insert", "intersect", "into", "is", "isnull", "join", "limit",
      "not", "nothing", "notnull", "null", "or", "order", "primary", "references",
      "returning", "select", "set", "table", "then", "to", "transaction", "union",
      "unique", "update", "using", "values", "when", "where",
    ].contains(identifier(token.word))
  }
  guard valid else {
    guard token.kind != 4 || token.word != "" else { fail("incomplete input") }
    fail("near \"" + text + "\": syntax error")
  }
  p.position += 1
  if token.kind == 3 {
    if sign == "-" {
      "-" + text
    } else {
      text
    }
  } else {
    token.word
  }
}

///|
/// SQLite's `nm`: an identifier or a string.
fn Parser::alter_name(p : Parser) -> String raise SqlError {
  if p.tokens[p.position].kind == 1 {
    p.position += 1
    p.tokens[p.position - 1].word
  } else {
    p.name()
  }
}

///|
fn Parser::names(
  p : Parser,
  ordered~ : Bool = false,
  qualifier~ : String = "",
) -> Array[String] raise SqlError {
  p.expect("(")
  let result = []
  while true {
    let first = p.name()
    let name = if qualifier != "" && p.take(".") {
      guard identifier(first) == identifier(qualifier) else {
        fail("unknown conflict target table")
      }
      p.name()
    } else {
      first
    }
    result.push(name)
    if ordered {
      ignore(p.take("asc") || p.take("desc"))
    }
    if !p.take(",") {
      break
    }
  }
  p.expect(")")
  result
}

///|
fn precedence(word : String) -> Int32 {
  match word {
    "or" => 1
    "and" => 2
    "="
    | "=="
    | "!="
    | "<>"
    | "is"
    | "like"
    | "glob"
    | "not"
    | "in"
    | "between" => 3
    "<" | ">" | "<=" | ">=" => 4
    "<<" | ">>" | "&" | "|" => 5
    "+" | "-" => 6
    "*" | "/" | "%" => 7
    "||" | "->" | "->>" => 8
    "collate" => 9
    _ => 0
  }
}

///|
fn Parser::expression(p : Parser, minimum : Int32) -> Expr raise SqlError {
  p.depth += 1
  guard p.depth <= 64 else { fail("SQL expression depth limit") }
  let token = p.tokens[p.position]
  let word = p.peek()
  p.position += 1
  let mut left : Expr = if token.kind == 1 {
    Literal(Text(token.word))
  } else if token.kind == 3 {
    Literal(sql_number(token.word))
  } else if word == "null" {
    Literal(Null)
  } else if (word == "true" || word == "false") &&
    trace_split(token.word) is None {
    // A traced `true` (`trace_lex`) stays a name: it reads a column of that
    // name where one is in scope.
    TruthLiteral(word == "true")
  } else if ["current_timestamp", "current_date", "current_time"].contains(word) {
    CurrentTime(
      if word == "current_timestamp" {
        "datetime"
      } else if word == "current_date" {
        "date"
      } else {
        "time"
      },
    )
  } else if token.kind == 5 {
    let index = match p.parameter_names.get(token.word) {
      Some(index) => index
      None => {
        guard p.parameter < 32766 else { fail("too many SQL variables") }
        let index = p.parameter
        p.parameter += 1
        p.parameter_names[token.word] = index
        index
      }
    }
    Parameter(index)
  } else if word == "?" {
    let mut index = p.parameter
    if p.tokens[p.position].kind == 3 && p.tokens[p.position].start == token.end {
      index = (@string.parse_int(p.tokens[p.position].word) catch {
          _ => fail(variable_number_range)
        }) -
        1
      p.position += 1
      guard index >= 0 && index < 32766 else { fail(variable_number_range) }
    }
    guard index < 32766 else { fail("too many SQL variables") }
    p.parameter = (index + 1).max(p.parameter)
    Parameter(index)
  } else if word == "(" {
    let e = if ["select", "with", "values"].contains(p.peek()) {
      ScalarSelect(p.selection())
    } else {
      let first = p.expression(1)
      if p.take(",") {
        let fields = [first, p.expression(1)]
        while p.take(",") {
          fields.push(p.expression(1))
        }
        Call("$row", fields)
      } else {
        first
      }
    }
    p.expect(")")
    e
  } else if word == "cast" {
    p.expect("(")
    let value = p.expression(1)
    p.expect("as")
    let names : Array[String] = []
    while p.peek() != ")" && p.peek() != "" {
      names.push(p.name())
    }
    p.expect(")")
    guard !names.is_empty() else { fail("missing CAST type") }
    Cast(value, affinity_name(names.join(" ")))
  } else if word == "exists" {
    p.expect("(")
    let select = p.selection()
    p.expect(")")
    Exists(select)
  } else if word == "case" {
    let base = if p.peek() == "when" { None } else { Some(p.expression(1)) }
    let arms : Array[(Expr, Expr)] = []
    p.expect("when")
    while true {
      let condition = p.expression(1)
      p.expect("then")
      arms.push((condition, p.expression(1)))
      if !p.take("when") {
        break
      }
    }
    let otherwise = if p.take("else") { p.expression(1) } else { Literal(Null) }
    p.expect("end")
    Case(base, arms, otherwise)
  } else if word == "-" &&
    p.tokens[p.position].kind == 3 &&
    p.tokens[p.position].word == "9223372036854775808" {
    p.position += 1
    Literal(Integer(-9223372036854775808L))
  } else if word == "-" || word == "+" || word == "not" || word == "~" {
    let start = p.position
    let e = p.expression(if word == "not" { 3 } else { 10 })
    if word == "-" &&
      sql_integer_min(e) &&
      p.tokens[start:p.position].any(t => {
        t.kind == 3 && identifier(t.word).has_prefix("0x")
      }) {
      fail("hex literal too big")
    }
    Unary(word, e)
  } else if word == "*" {
    Star("")
  } else if word == "x" && p.tokens[p.position].kind == 1 {
    let hex = p.tokens[p.position].word
    p.position += 1
    let hex = @utf8.encode(hex)
    guard hex.length() % 2 == 0 else { fail("invalid blob literal") }
    let b = @buffer.Buffer()
    for i = 0; i < hex.length(); i = i + 2 {
      let n = @string.parse_int(@utf8.decode_lossy(hex[i:i + 2]), base=16) catch {
        _ => fail("invalid blob literal")
      }
      b.write_byte(n.to_byte())
    }
    Literal(Blob(b.to_bytes()))
  } else if token.kind == 0 || token.kind == 2 {
    if p.take("(") {
      guard !token.word.has_prefix("$") && identifier(token.word) != "in" else {
        fail("unsupported SQL reserved function name")
      }
      let arguments : Array[Expr] = []
      let distinct_argument = p.take("distinct")
      let mut aggregate_orders : Array[Ordering] = []
      // parse.y reads `id(*)` as a call without arguments; SQLike keeps the
      // star only for count(*).
      let mut closed = false
      let next = p.tokens[p.position]
      if !distinct_argument &&
        next.word == "*" &&
        next.kind != 1 &&
        next.kind != 2 &&
        identifier(token.word) != "count" {
        let start = p.position
        p.position += 1
        closed = p.take(")")
        if !closed {
          p.position = start
        }
      }
      if !closed && !p.take(")") {
        arguments.push(p.expression(1))
        while p.take(",") {
          arguments.push(p.expression(1))
        }
        if p.take("order") {
          guard aggregate_name(identifier(token.word), arguments.length()) &&
            !(arguments[0] is Star(_)) else {
            fail("ORDER BY requires an aggregate argument")
          }
          p.expect("by")
          aggregate_orders = p.orderings()
        }
        p.expect(")")
      }
      if distinct_argument {
        guard arguments.length() == 1 else {
          fail(
            aggregate_clause_error(token.word, arguments.length(), "DISTINCT"),
          )
        }
        arguments[0] = Call("$distinct", [arguments[0]])
      }
      if !aggregate_orders.is_empty() {
        arguments[0] = Call(
          "$aggregate-order",
          [
            arguments[0],
            ..aggregate_orders.map(o => {
              Call(if o.descending { "$sort-desc" } else { "$sort-asc" }, [
                o.expression,
              ])
            }),
          ],
        )
      }
      if p.take("filter") {
        guard !arguments.is_empty() &&
          aggregate_name(identifier(token.word), arguments.length()) else {
          fail(aggregate_clause_error(token.word, arguments.length(), "FILTER"))
        }
        p.expect("(")
        p.expect("where")
        let predicate = p.expression(1)
        p.expect(")")
        arguments[0] = Call("$filter", [arguments[0], predicate])
      }
      remember_spelling(identifier(token.word), arguments.length(), token.word)
      if p.take("over") {
        let name = identifier(token.word)
        if p.take("(") {
          let spec = p.window_spec()
          p.expect(")")
          let frame = match spec.base {
            Some(base) => window_reference(base, spec.frame, false)
            None => spec.frame.unwrap_or(default_window_frame())
          }
          Window(name, arguments, spec.partitions, spec.orders, frame)
        } else {
          Window(
            name,
            arguments,
            [],
            [],
            window_reference(p.window_name(), None, true),
          )
        }
      } else {
        Call(identifier(token.word), arguments)
      }
    } else if p.take(".") {
      if p.take("*") {
        Star(token.word)
      } else {
        Column(token.word, p.name())
      }
    } else {
      let column = Column("", token.word)
      if token.kind == 2 && p.source[token.start] == b'"' {
        remember_double_quoted(column)
      }
      column
    }
  } else {
    fail("SQL syntax: unexpected " + token.word)
  }
  while precedence(p.peek()) >= minimum && precedence(p.peek()) > 0 {
    let op = p.peek()
    let prec = precedence(op)
    p.position += 1
    if op == "collate" {
      let name = identifier(p.name())
      guard name == "binary" || name == "nocase" || name == "rtrim" else {
        fail("unsupported SQL collation")
      }
      left = Collate(left, name)
    } else if op == "->" || op == "->>" {
      left = Call(op, [left, p.expression(prec + 1)])
    } else if op == "is" {
      let negate = p.take("not")
      let distinct = p.take("distinct")
      if distinct {
        p.expect("from")
      }
      let op = if negate != distinct { "is not" } else { "is" }
      left = Binary(op, left, p.expression(prec + 1))
    } else if op == "not" ||
      op == "between" ||
      op == "in" ||
      op == "like" ||
      op == "glob" {
      let negate = op == "not"
      let operator = if negate {
        let o = p.peek()
        p.position += 1
        o
      } else {
        op
      }
      let expression = if operator == "between" {
        let low = p.expression(prec + 1)
        p.expect("and")
        Between(left, low, p.expression(prec + 1))
      } else if operator == "in" {
        p.expect("(")
        if ["select", "with", "values"].contains(p.peek()) {
          let select = p.selection()
          p.expect(")")
          InSelect(left, select)
        } else {
          let arguments = [left]
          if !p.take(")") {
            arguments.push(p.expression(1))
            while p.take(",") {
              arguments.push(p.expression(1))
            }
            p.expect(")")
          }
          Call("in", arguments)
        }
      } else if operator == "glob" {
        Call("glob", [p.expression(prec + 1), left])
      } else if operator == "like" {
        let pattern = p.expression(prec + 1)
        if p.take("escape") {
          Call("like", [pattern, left, p.expression(5)])
        } else {
          Binary("like", left, pattern)
        }
      } else {
        fail("unsupported SQL NOT operator: " + operator)
      }
      left = if negate { Unary("not", expression) } else { expression }
    } else {
      left = Binary(op, left, p.expression(prec + 1))
    }
  }
  p.depth -= 1
  left
}

///|
fn Parser::orderings(p : Parser) -> Array[Ordering] raise SqlError {
  let orders : Array[Ordering] = []
  while true {
    let expression = p.expression(1)
    let descending = p.take("desc")
    if !descending {
      ignore(p.take("asc"))
    }
    let expression = if p.take("nulls") {
      let first = if p.take("first") {
        true
      } else {
        p.expect("last")
        false
      }
      if first == !descending {
        expression
      } else {
        Call(if first { "$nulls-first" } else { "$nulls-last" }, [expression])
      }
    } else {
      expression
    }
    orders.push({ expression, descending, })
    if !p.take(",") {
      break
    }
  }
  orders
}

///|
fn Parser::projections(p : Parser) -> Array[Projection] raise SqlError {
  let result : Array[Projection] = []
  while true {
    let start = p.tokens[p.position].start
    let expression = p.expression(1)
    let end = p.tokens[p.position - 1].end
    let explicit_label = p.peek() == "as" || p.tokens[p.position].kind == 2
    let label = if p.take("as") {
      p.name()
    } else if p.tokens[p.position].kind == 2 {
      p.name()
    } else {
      match expression {
        Column(_, name) => name
        _ => @utf8.decode_lossy(p.source[start:end])
      }
    }
    result.push({ expression, explicit_label, label, })
    if !p.take(",") {
      break
    }
  }
  result
}

///|
fn Parser::sources(
  p : Parser,
  ctes : Array[(String, Selection)],
  update_from~ : Bool = false,
) -> Array[Source] raise SqlError {
  let sources : Array[Source] = []
  let mut left = false
  let mut right = false
  let mut natural = false
  // CROSS JOIN joins as JOIN does. It is kept as `right: Some(false)`, which
  // every reader takes as not RIGHT, because SQLite runs a FROM subquery after
  // it differently (`possibly_not_coroutine`).
  let mut cross = false
  while true {
    let mut function_name : String? = None
    let arguments : Array[Expr] = []
    let name = if p.take("(") {
      // NUL cannot occur in user SQL identifiers. A parse-local ordinal stays
      // stable when declarations are normalized, renamed, or read back.
      let name = "\u{0}derived:" + p.derived.to_string()
      p.derived += 1
      let query = p.selection()
      p.expect(")")
      ctes.push((name, query))
      name
    } else {
      let name = p.name()
      if p.take("(") {
        guard FEATURE_JSON_TABLE else {
          fail("feature disabled: jsonTableFunctions")
        }
        let fn_name = identifier(name)
        guard ["json_each", "json_tree"].contains(fn_name) else {
          fail("unsupported table-valued function: " + name)
        }
        arguments.push(p.expression(1))
        if p.take(",") {
          arguments.push(p.expression(1))
        }
        p.expect(")")
        function_name = Some(fn_name)
        "\u{0}json:" + fn_name
      } else {
        name
      }
    }
    let qualifier = if p.take("as") {
      p.name()
    } else if p.tokens[p.position].kind == 2 ||
      (
        p.tokens[p.position].kind == 0 &&
        ![
          "where", "order", "group", "having", "limit", "join", "left", "inner",
          "cross", "using", "natural", "right", "full", "outer", "on", "returning",
          "union", "intersect", "except",
        ].contains(p.peek()) &&
        !p.window_clause_ahead()
      ) {
      p.name()
    } else {
      function_name.unwrap_or(name)
    }
    let has_on = p.take("on")
    if FEATURE_UPDATE_FROM && update_from && sources.is_empty() && has_on {
      fail("JOIN required before ON in UPDATE FROM")
    }
    let on = if has_on {
      guard !natural else { fail(natural_join_constraint) }
      p.expression(1)
    } else {
      yes()
    }
    let using_columns = if p.take("using") {
      guard !natural else { fail(natural_join_constraint) }
      guard !has_on else { fail("USING cannot be combined with ON") }
      p.expect("(")
      let names = [p.name()]
      while p.take(",") {
        names.push(p.name())
      }
      p.expect(")")
      Some(names)
    } else {
      None
    }

    if FEATURE_UPDATE_FROM &&
      update_from &&
      sources.is_empty() &&
      using_columns is Some(_) {
      fail("JOIN required before USING in UPDATE FROM")
    }
    sources.push({
      name,
      qualifier,
      left,
      right: if right {
        Some(true)
      } else if cross {
        Some(false)
      } else {
        None
      },
      using_columns,
      natural: if natural {
        Some(true)
      } else {
        None
      },
      on: match function_name {
        Some(fn_name) =>
          Call("$json-table", [
            Literal(Text(fn_name)),
            arguments[0],
            if arguments.length() == 2 {
              arguments[1]
            } else {
              Literal(Text("$"))
            },
            on,
          ])
        None => on
      },
    })
    left = false
    right = false
    cross = false
    natural = p.take("natural")
    if p.take(",") {
      guard !natural else { fail("NATURAL requires JOIN") }
      continue
    }
    if p.take("join") {
      continue
    }
    if p.take("right") || p.take("full") {
      right = true
      left = identifier(p.tokens[p.position - 1].word) == "full"
      ignore(p.take("outer"))
      p.expect("join")
      continue
    }
    if p.take("left") {
      left = true
      ignore(p.take("outer"))
      p.expect("join")
      continue
    }
    if p.take("inner") {
      p.expect("join")
      continue
    }
    if p.take("cross") {
      cross = true
      p.expect("join")
      continue
    }
    guard !natural else { fail("NATURAL requires JOIN") }
    break
  }
  sources
}

///|
/// A WITH clause whose `with` keyword is already consumed. Its CTE bodies are
/// parsed one level below the statement that owns them.
fn Parser::with_clause(p : Parser) -> ParsedWith raise SqlError {
  let ctes : Array[(String, Selection)] = []
  let names : Array[(String, Array[String])] = []
  let recursive = if p.take("recursive") { Some(true) } else { None }
  while true {
    let name = p.name()
    if p.peek() == "(" {
      names.push((name, p.names()))
    }
    p.expect("as")
    p.expect("(")
    let select = p.selection()
    p.expect(")")
    ctes.push((name, select))
    if !p.take(",") {
      break
    }
  }
  { ctes, recursive, names, }
}

///|
fn Parser::selection(
  p : Parser,
  arm~ : Bool = false,
  with_clause~ : ParsedWith? = None,
) -> Selection raise SqlError {
  p.depth += 1
  guard p.depth <= 16 else { fail("SQL SELECT nesting limit") }
  let (ctes, recursive, names) = match with_clause {
    Some(w) => (w.ctes, w.recursive, w.names)
    None if !arm && p.take("with") => {
      let w = p.with_clause()
      (w.ctes, w.recursive, w.names)
    }
    None => ([], None, [])
  }
  let with_count = ctes.length()
  let is_values = p.take("values")
  if !is_values {
    p.expect("select")
  }
  let distinct = if is_values { false } else { p.take("distinct") }
  let projections = if is_values {
    p.expect("(")
    let columns : Array[Projection] = []
    while true {
      columns.push({
        expression: p.expression(1),
        explicit_label: true,
        label: "column" + (columns.length() + 1).to_string(),
      })
      if !p.take(",") {
        break
      }
    }
    p.expect(")")
    columns
  } else {
    p.projections()
  }
  let sources = if p.take("from") { p.sources(ctes) } else { [] }
  let predicate = if p.take("where") { p.expression(1) } else { yes() }
  let groups : Array[Expr] = []
  if p.take("group") {
    p.expect("by")
    groups.push(p.expression(1))
    while p.take(",") {
      groups.push(p.expression(1))
    }
  }
  let having = if p.take("having") { p.expression(1) } else { yes() }
  let windows = if !is_values && p.window_clause_ahead() {
    guard FEATURE_WINDOWS else { fail("feature disabled: windowFunctions") }
    p.position += 1
    p.window_definitions()
  } else {
    []
  }
  // Window functions in WHERE, GROUP BY or HAVING keep their reference, and
  // prepare rejects them as misused, as SQLite does.
  let projections = if FEATURE_WINDOWS {
    projections.map(projection => {
      ..projection,
      expression: resolve_window_names(projection.expression, windows),
    })
  } else {
    projections
  }
  let compound : Array[(String, Selection)] = []
  if is_values {
    while p.take(",") {
      p.expect("(")
      let cols : Array[Projection] = []
      while true {
        cols.push({
          expression: p.expression(1),
          explicit_label: true,
          label: "column" + (cols.length() + 1).to_string(),
        })
        if !p.take(",") {
          break
        }
      }
      p.expect(")")
      // sqlite3MultiValues, as it parses each row.
      guard cols.length() == projections.length() else {
        fail("all VALUES must have the same number of terms")
      }
      compound.push(
        (
          "union all",
          {
            ctes: [],
            projections: cols,
            sources: [],
            predicate: yes(),
            groups: [],
            having: yes(),
            orders: [],
            limit: Literal(Integer(-1L)),
            offset: Literal(Integer(0L)),
            distinct: false,
            compound: None,
            recursive: None,
            cte_names: None,
          },
        ),
      )
    }
  }
  if !arm {
    while ["union", "intersect", "except"].contains(p.peek()) {
      let operator = p.peek()
      p.position += 1
      let operator = if operator == "union" && p.take("all") {
        "union all"
      } else {
        operator
      }
      compound.push((operator, p.selection(arm=true)))
    }
  }
  let orders = if !arm && p.take("order") {
    p.expect("by")
    let orders = p.orderings()
    if FEATURE_WINDOWS && compound.is_empty() {
      orders.map(o => {
        ..o,
        expression: resolve_window_names(o.expression, windows),
      })
    } else {
      orders
    }
  } else {
    []
  }
  let limit = if !arm && p.take("limit") {
    explicit_limit(p.expression(1))
  } else {
    Literal(Integer(-1L))
  }
  let offset = if !arm && p.take("offset") {
    p.expression(1)
  } else {
    Literal(Integer(0L))
  }
  p.depth -= 1
  let parsed : Selection = {
    ctes,
    projections,
    sources,
    predicate,
    groups,
    having,
    orders,
    limit,
    offset,
    distinct,
    compound: if compound.is_empty() {
      None
    } else {
      Some(compound)
    },
    recursive,
    cte_names: if names.is_empty() {
      None
    } else {
      Some(names)
    },
  }
  if CAP_QUERY_CTE {
    resolve_with_clause(parsed, with_count)
  } else {
    parsed
  }
}

///|
/// A LIMIT written as `0xffffffffffffffff` is -1, the value that stands for
/// no LIMIT. SQLite still treats it as a LIMIT (it keeps the ORDER BY of a
/// FROM subquery and stops flattening), so it is kept apart by a unary `+`,
/// which leaves the value as it is.
fn explicit_limit(limit : Expr) -> Expr {
  if limit is Literal(Integer(-1L)) {
    Unary("+", limit)
  } else {
    limit
  }
}

///|
/// `SET (a, b) = …` assigns a row value: a list of the same width, or one
/// subquery whose first row supplies every column (NULL when it has no row).
/// Every `$row-column` of one assignment holds the same subquery node.
fn Parser::setters(p : Parser) -> Array[(String, Expr)] raise SqlError {
  let result : Array[(String, Expr)] = []
  while true {
    if p.take("(") {
      let names = [p.name()]
      while p.take(",") {
        names.push(p.name())
      }
      p.expect(")")
      p.expect("=")
      let value = p.expression(1)
      let width = names.length()
      match value {
        Call("$row", fields) => {
          guard fields.length() == width else {
            fail(row_assignment_mismatch(width, fields.length()))
          }
          for i, name in names {
            result.push((name, fields[i]))
          }
        }
        ScalarSelect(_) =>
          for i, name in names {
            result.push(
              (
                name,
                Call("$row-column", [
                  value,
                  Literal(Integer(i.to_int64())),
                  Literal(Integer(width.to_int64())),
                ]),
              ),
            )
          }
        _ => {
          guard width == 1 else { fail(row_assignment_mismatch(width, 1)) }
          result.push((names[0], value))
        }
      }
    } else {
      let name = p.name()
      p.expect("=")
      result.push((name, p.expression(1)))
    }
    if !p.take(",") {
      break
    }
  }
  result
}

///|
/// UPDATE after its keyword. An alias or a FROM goes in a `$update-from`
/// marker. A statement WITH is given to the subqueries and the FROM that name
/// its CTEs, and kept in a `$update-with` marker for prepare-time checks.
fn Parser::update_statement(
  p : Parser,
  nested : Bool,
  with_clause : ParsedWith?,
) -> ParsedStatement raise SqlError {
  let name = p.name()
  let target_alias = if p.take("as") { p.name() } else { name }
  p.expect("set")
  let setters = p.setters()
  let has_from = p.take("from")
  let extended = has_from || target_alias != name
  if extended {
    guard FEATURE_UPDATE_FROM else { fail("feature disabled: updateFrom") }
    // An alias alone keeps the ordinary UPDATE plan, also in a trigger body.
    guard !(nested && has_from) else {
      fail("unsupported UPDATE FROM in trigger body")
    }
  }
  let ctes : Array[(String, Selection)] = []
  let sources = if has_from { p.sources(ctes, update_from=true) } else { [] }
  let condition = if p.take("where") { p.expression(1) } else { yes() }
  let returning = if p.take("returning") { p.projections() } else { [] }
  let source = { ..empty_selection(), ctes, sources, predicate: condition, }
  let (setters, source, returning) = match with_clause {
    Some(w) => {
      guard CAP_QUERY_CTE else {
        fail("catalog capability disabled: query cte")
      }
      let scope = statement_ctes(w)
      (
        setters.map(pair => (pair.0, scope.expr(pair.1))),
        scope.selection(source),
        returning.map(p => { ..p, expression: scope.expr(p.expression), }),
      )
    }
    None => (setters, source, returning)
  }
  let predicate = if extended {
    Call("$update-from", [Literal(Text(target_alias)), ScalarSelect(source)])
  } else {
    source.predicate
  }
  let predicate = match with_clause {
    Some(w) =>
      Call("$update-with", [
        ScalarSelect({
          ..empty_selection(),
          ctes: w.ctes,
          recursive: w.recursive,
          cte_names: if w.names.is_empty() {
            None
          } else {
            Some(w.names)
          },
        }),
        predicate,
      ])
    None => predicate
  }
  Update(name, setters, predicate, returning)
}

///|
fn row_assignment_mismatch(columns : Int32, values : Int32) -> String {
  columns.to_string() + " columns assigned " + values.to_string() + " values"
}

///|
fn Parser::column_def(
  p : Parser,
) -> (ColumnDef, Bool, Bool, Array[Expr], ForeignReference?, Bool) raise SqlError {
  let name = p.name()
  let types : Array[String] = []
  while p.tokens[p.position].kind == 0 &&
        ![
          "primary", "not", "null", "unique", "check", "default", "references", "collate",
          "constraint", "generated", "as",
        ].contains(p.peek()) {
    types.push(trace_unmarked(p.name()))
  }
  let declared = types.join(" ").to_upper()
  let mut not_null = false
  let mut primary = false
  let mut primary_desc = false
  let mut unique = false
  let mut auto = false
  let mut default_value : Expr = Literal(Null)
  let mut default_source : String? = Some("")
  let mut generated : Expr? = None
  let mut stored = false
  let mut collation = "binary"
  let checks : Array[Expr] = []
  let mut foreign : ForeignReference? = None
  while ![",", ")", ";", ""].contains(p.peek()) {
    if p.take("constraint") {
      p.constraint_name()
    }
    if p.take("primary") {
      p.expect("key")
      primary = true
      primary_desc = p.take("desc")
      if !primary_desc {
        ignore(p.take("asc"))
      }
      auto = p.take("autoincrement")
    } else if p.take("not") {
      p.expect("null")
      not_null = true
    } else if p.take("null") {
      ()
    } else if p.take("unique") {
      unique = true
    } else if p.take("generated") || p.peek() == "as" {
      guard FEATURE_GENERATED_COLUMNS else {
        fail("feature disabled: generatedColumns")
      }
      if p.peek() != "as" {
        p.expect("always")
      }
      p.expect("as")
      p.expect("(")
      guard generated is None else {
        refuse_definition("duplicate generated column expression")
      }
      generated = Some(p.expression(1))
      p.expect(")")
      stored = p.take("stored")
      if !stored {
        ignore(p.take("virtual"))
      }
    } else if p.take("default") {
      let begin = p.position
      let token = p.tokens[begin]
      let start = token.start
      let parenthesized = p.take("(")
      default_value = if parenthesized {
        let e = p.expression(1)
        p.expect(")")
        // `sqlite3AddDefaultValue`: a name, parameter or subquery.
        guard !default_reads(e) else {
          refuse_definition(
            "default value of column [\{trace_unmarked(name)}] is not constant",
          )
        }
        guard !p.tokens[begin:p.position].any(t => t.kind == 2) else {
          fail("unsupported quoted DEFAULT expression")
        }
        e
      } else if token.kind == 2 {
        p.position += 1
        Literal(Text(token.word))
      } else {
        let e = p.expression(10)
        let count = p.position - begin
        if count == 1 && e is Column("", name) {
          Literal(Text(name))
        } else {
          guard (
              count == 1 &&
              (e is Literal(_) || e is TruthLiteral(_) || e is CurrentTime(_))
            ) ||
            (
              count == 2 &&
              (token.word == "+" || token.word == "-") &&
              p.tokens[begin + 1].kind == 3
            ) ||
            (
              count == 2 &&
              identifier(token.word) == "x" &&
              e is Literal(Blob(_)) &&
              token.end == p.tokens[begin + 1].start
            ) else {
            fail("SQL DEFAULT expression requires parentheses")
          }
          e
        }
      }
      let end = p.tokens[p.position - 1].end
      let raw = @utf8.decode_lossy(p.source[start:end])
      default_source = Some(
        if parenthesized {
          raw[1:raw.length() - 1].trim().to_owned()
        } else {
          raw
        },
      )
    } else if p.take("check") {
      p.expect("(")
      checks.push(p.expression(1))
      p.expect(")")
    } else if p.take("collate") {
      collation = identifier(p.name())
      guard ["binary", "nocase", "rtrim"].contains(collation) else {
        refuse_definition("unsupported SQL collation")
      }
    } else if p.take("references") {
      foreign = Some(p.foreign_reference())
    } else {
      fail("unsupported SQL column constraint: " + p.peek())
    }
  }
  if generated is Some(expression) {
    guard default_source == Some("") else {
      refuse_definition("cannot use DEFAULT on a generated column")
    }
    guard !primary else {
      refuse_definition("generated column cannot be PRIMARY KEY")
    }
    default_value = Call("$generated-virtual", [expression])
  }
  (
    {
      name,
      declared,
      not_null,
      primary: if primary {
        1
      } else {
        0
      },
      default_value,
      default_source,
      collation,
      primary_desc: if primary_desc {
        Some(true)
      } else {
        None
      },
    },
    unique,
    auto,
    checks,
    foreign,
    stored,
  )
}

///|
fn Parser::if_exists(p : Parser, create : Bool) -> Bool raise SqlError {
  if p.take("if") {
    if create {
      p.expect("not")
    }
    p.expect("exists")
    true
  } else {
    false
  }
}

///|
fn parse_statement(
  p : Parser,
  nested~ : Bool = false,
) -> ParsedStatement raise SqlError {
  let word = p.peek()
  let stmt : ParsedStatement = if word == "with" {
    p.position += 1
    // CTE bodies keep the depth they have inside a SELECT's own WITH.
    p.depth += 1
    let with_clause = p.with_clause()
    p.depth -= 1
    if p.take("update") {
      // SQLite's trigger grammar has no WITH before a body statement.
      guard !nested else { fail("unsupported WITH UPDATE in trigger body") }
      p.update_statement(nested, Some(with_clause))
    } else {
      Select(p.selection(with_clause=Some(with_clause)))
    }
  } else if word == "select" || word == "values" {
    Select(p.selection())
  } else if ["begin", "commit", "end", "rollback", "savepoint", "release"].contains(
      word,
    ) {
    p.position += 1
    if word == "begin" {
      if ["deferred", "immediate", "exclusive"].contains(p.peek()) {
        p.position += 1
      }
      ignore(p.take("transaction"))
      Transaction("begin", "")
    } else if word == "savepoint" || word == "release" {
      if word == "release" {
        ignore(p.take("savepoint"))
      }
      Transaction(word, p.name())
    } else if word == "rollback" {
      ignore(p.take("transaction"))
      if p.take("to") {
        ignore(p.take("savepoint"))
        Transaction("rollback to", p.name())
      } else {
        Transaction("rollback", "")
      }
    } else {
      ignore(p.take("transaction"))
      Transaction("commit", "")
    }
  } else if p.take("create") {
    let unique_index = p.take("unique")
    if p.take("table") {
      guard !unique_index else { fail("unsupported SQL CREATE UNIQUE TABLE") }
      let optional = p.if_exists(true)
      let name_start = p.tokens[p.position].start
      let name = p.name()
      let name_end = p.tokens[p.position - 1].end
      if p.take("as") {
        CreateTableAs(name, p.selection(), optional)
      } else {
        definition_refusal.val = None
        try {
          p.expect("(")
          let columns : Array[ColumnDef] = []
          let uniques : Array[Array[String]] = []
          let primary : Array[String] = []
          let checks : Array[Expr] = []
          let foreign_keys : Array[ForeignKey] = []
          let references : Array[(Array[String], ForeignReference)] = []
          let mut autoincrement = false
          while true {
            if p.take("constraint") {
              p.constraint_name()
            }
            if p.take("foreign") {
              p.expect("key")
              let names = p.names()
              p.listed.append(names)
              p.expect("references")
              references.push((names, p.foreign_reference()))
            } else if p.take("primary") {
              p.expect("key")
              guard primary.is_empty() else {
                refuse_definition(more_than_one_primary(name))
              }
              for n in p.names(ordered=true) {
                primary.push(n)
                p.listed.push(n)
              }
            } else if p.take("unique") {
              let names = p.names()
              p.listed.append(names)
              uniques.push(names)
            } else if p.take("check") {
              p.expect("(")
              checks.push(p.expression(1))
              p.expect(")")
            } else {
              let (col, unique, auto, col_checks, fk, stored) = p.column_def()
              guard !stored else { fail("unsupported STORED generated column") }
              guard !columns.any(c => identifier(c.name) == identifier(col.name)) else {
                refuse_definition(
                  "duplicate column name: " + trace_unmarked(col.name),
                )
              }
              let index = columns.length()
              columns.push(col)
              if col.primary > 0 {
                guard primary.is_empty() else {
                  refuse_definition(more_than_one_primary(name))
                }
                primary.push(col.name)
              }
              if unique {
                uniques.push([col.name])
              }
              autoincrement = autoincrement || auto
              for e in col_checks {
                checks.push(e)
              }
              if fk is Some(reference) {
                foreign_keys.push(
                  make_foreign_key([index], reference) catch {
                    SqlError(message) => refuse_definition(message)
                    error => raise error
                  },
                )
              }
            }
            if !p.take(",") {
              break
            }
          }
          p.expect(")")
          for (names, reference) in references {
            let indices = names.map(name => {
              let mut i = -1
              for pos, col in columns {
                if identifier(col.name) == identifier(name) {
                  i = pos
                  break
                }
              }
              guard i >= 0 else {
                refuse_definition(
                  "unknown column \"" +
                  trace_unmarked(name) +
                  "\" in foreign key definition",
                )
              }
              i
            })
            foreign_keys.push(
              make_foreign_key(indices, reference) catch {
                SqlError(message) => refuse_definition(message)
                error => raise error
              },
            )
          }
          let mut without_rowid = false
          let mut strict = false
          while true {
            if p.take("without") {
              guard !without_rowid else { fail("duplicate WITHOUT ROWID") }
              p.expect("rowid")
              without_rowid = true
            } else if p.take("strict") {
              guard !strict else { fail("duplicate STRICT") }
              strict = true
            } else {
              break
            }
            if !p.take(",") {
              break
            }
          }
          if strict {
            validate_strict_columns(name, columns) catch {
              SqlError(message) => refuse_definition(message)
              error => raise error
            }
          }
          guard !without_rowid || !primary.is_empty() else {
            refuse_definition(
              "PRIMARY KEY missing on table " + trace_unmarked(name),
            )
          }
          let end = p.tokens[p.position - 1].end
          let sql = "CREATE TABLE " +
            @utf8.decode_lossy(p.source[name_start:end])
          let table : Table = {
            name,
            sql,
            columns,
            unique_keys: [],
            checks,
            foreign_keys,
            without_rowid,
            strict: if strict {
              Some(true)
            } else {
              None
            },
            autoincrement,
            sequence: 0L,
            sequence_present: None,
            rows: row_pages([]),
          }
          for pos, name in primary {
            let index = column_index(table, name) catch {
              SqlError(message) => refuse_definition(message)
              error => raise error
            }
            table.columns[index].primary = pos + 1
          }
          if !primary.is_empty() {
            uniques.push(primary)
          }
          for names in uniques {
            table.unique_keys.push(names.map(n => column_index(table, n)))
          }
          guard !autoincrement ||
            (
              primary.length() == 1 &&
              table.columns[column_index(table, primary[0])].declared ==
              "INTEGER" &&
              !without_rowid &&
              integer_primary(table) >= 0
            ) else {
            // `sqlite3AddPrimaryKey` refuses another key while it parses;
            // `sqlite3EndTable` refuses WITHOUT ROWID after.
            let key = table.columns[column_index(table, primary[0])]
            guard primary.length() == 1 &&
              key.declared == "INTEGER" &&
              key.primary_desc != Some(true) else {
              refuse_definition(
                "AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY",
              )
            }
            refuse_definition(
              "AUTOINCREMENT not allowed on WITHOUT ROWID tables",
            )
          }
          CreateTable(table, optional)
        } catch {
          SqlError(message) as error => {
            guard p.deferring && definition_refusal.val == Some(message) else {
              raise error
            }
            definition_refusal.val = None
            // `sqlite3StartTable` checks the name first and, if it is taken,
            // defines nothing: the error waits for that check, and the rest
            // of the statement is not read for it.
            while p.peek() != ";" && p.peek() != "" {
              p.position += 1
            }
            RefusedTable(
              name,
              optional,
              "CREATE TABLE " +
              @utf8.decode_lossy(p.source[name_start:name_end]),
              message,
            )
          }
          error => raise error
        }
      }
    } else if p.take("index") {
      let optional = p.if_exists(true)
      let name_start = p.tokens[p.position].start
      let name = p.name()
      p.expect("on")
      let table = p.name()
      p.expect("(")
      let terms : Array[Ordering] = []
      let columns : Array[String] = []
      while true {
        let expression = p.expression(1)
        let column = match expression {
          Column("", n) | Collate(Column("", n), _) => n
          _ => ""
        }
        let descending = p.take("desc")
        if !descending {
          ignore(p.take("asc"))
        }
        terms.push({ expression, descending, })
        columns.push(column)
        if !p.take(",") {
          break
        }
      }
      p.expect(")")
      let index_predicate = if p.take("where") {
        Some(p.expression(1))
      } else {
        None
      }
      let end = p.tokens[p.position - 1].end
      CreateObject(
        {
          kind: "index",
          name,
          table,
          sql: "CREATE " +
          (if unique_index { "UNIQUE " } else { "" }) +
          "INDEX " +
          @utf8.decode_lossy(p.source[name_start:end]),
          unique: unique_index,
          columns,
          query: "",
          selection: None,
          index_terms: if terms.any(t => {
              t.descending || !(t.expression is Column("", _))
            }) {
            Some(terms)
          } else {
            None
          },
          index_predicate,
          trigger: None,
        },
        optional,
      )
    } else if p.take("view") {
      guard !unique_index else { fail("unsupported UNIQUE view") }
      let optional = p.if_exists(true)
      let start = p.tokens[p.position].start
      let name = p.name()
      p.expect("as")
      let query_start = p.tokens[p.position].start
      let selection = p.selection()
      let end = p.tokens[p.position - 1].end
      CreateObject(
        {
          kind: "view",
          name,
          table: name,
          sql: "CREATE VIEW " + @utf8.decode_lossy(p.source[start:end]),
          unique: false,
          columns: [],
          query: @utf8.decode_lossy(p.source[query_start:end]),
          selection: Some(selection),
          index_terms: None,
          index_predicate: None,
          trigger: None,
        },
        optional,
      )
    } else if p.take("trigger") {
      guard !unique_index else { fail("unsupported UNIQUE trigger") }
      let optional = p.if_exists(true)
      let start = p.tokens[p.position].start
      let name = p.name()
      let timing = if p.take("after") {
        "after"
      } else if p.take("instead") {
        // Refused when created: SQLite allows it only on a view.
        p.expect("of")
        "instead"
      } else {
        ignore(p.take("before"))
        "before"
      }
      let event = p.peek()
      guard ["insert", "update", "delete"].contains(event) else {
        fail("unsupported trigger event")
      }
      p.position += 1
      let columns : Array[String] = []
      if event == "update" && p.take("of") {
        columns.push(p.name())
        while p.take(",") {
          columns.push(p.name())
        }
      }
      p.expect("on")
      let table = p.name()
      if p.take("for") {
        p.expect("each")
        p.expect("row")
      }
      let condition = if p.take("when") { p.expression(1) } else { yes() }
      p.expect("begin")
      let body : Array[DataStatement] = []
      while !p.take("end") {
        guard body.length() < 1000 else { fail("trigger body resource limit") }
        let statement = parse_statement(p, nested=true)
        let data = match statement {
          Select(select) => PreparedSelect(select)
          Insert(insert) => {
            guard insert.returning.is_empty() &&
              !(insert.values.length() == 1 && insert.values[0].is_empty()) else {
              fail("unsupported trigger INSERT clause")
            }
            PreparedInsert(insert)
          }
          Update(name, setters, predicate, returning) => {
            guard returning.is_empty() else {
              fail("RETURNING is not allowed in triggers")
            }
            PreparedUpdate(name, setters, predicate, [])
          }
          Delete(name, predicate, returning) => {
            guard returning.is_empty() else {
              fail("RETURNING is not allowed in triggers")
            }
            PreparedDelete(name, predicate, [])
          }
          _ => fail("unsupported trigger body statement")
        }
        guard timing != "before" || data_readonly(data) else {
          fail("BEFORE triggers currently support validation SELECT only")
        }
        body.push(data)
        p.expect(";")
      }
      guard !body.is_empty() && p.parameter == 0 else {
        fail("invalid trigger body or parameter")
      }
      let end = p.tokens[p.position - 1].end
      CreateObject(
        {
          kind: "trigger",
          name,
          table,
          sql: "CREATE TRIGGER " + @utf8.decode_lossy(p.source[start:end]),
          unique: false,
          columns: [],
          query: "",
          selection: None,
          index_terms: None,
          index_predicate: None,
          trigger: Some({ timing, event, columns, condition, body, }),
        },
        optional,
      )
    } else {
      fail("unsupported SQL CREATE " + p.peek())
    }
  } else if p.take("drop") {
    let kind = p.peek()
    guard ["table", "view", "index", "trigger"].contains(kind) else {
      fail("unsupported SQL DROP")
    }
    p.position += 1
    let optional = p.if_exists(false)
    Drop(kind, p.name(), optional)
  } else if p.take("insert") || p.take("replace") {
    let mut conflict_override : String? = None
    let conflict = if word == "replace" {
      conflict_override = Some("replace")
      "replace"
    } else if p.take("or") {
      let c = p.peek()
      p.position += 1
      guard ["ignore", "replace", "abort"].contains(c) else {
        fail("unsupported conflict algorithm")
      }
      conflict_override = Some(c)
      c
    } else {
      "abort"
    }
    p.expect("into")
    let table = p.name()
    let columns = if p.peek() == "(" { p.names() } else { [] }
    let values : Array[Array[Expr]] = []
    let mut selection : Selection? = None
    if p.peek() == "select" || p.peek() == "with" {
      selection = Some(p.selection())
    } else if p.take("default") {
      p.expect("values")
      values.push([])
    } else {
      p.expect("values")
      while true {
        p.expect("(")
        let row : Array[Expr] = []
        row.push(p.expression(1))
        while p.take(",") {
          row.push(p.expression(1))
        }
        p.expect(")")
        values.push(row)
        if !p.take(",") {
          break
        }
      }
    }
    let mut target : Array[String] = []
    let mut target_predicate : Expr? = None
    let mut updates : Array[(String, Expr)] = []
    let mut predicate = yes()
    let mut conflict = conflict
    if p.take("on") {
      p.expect("conflict")
      if p.peek() == "(" {
        target = p.names(qualifier=table, ordered=true)
        if p.take("where") {
          target_predicate = Some(p.expression(1))
        }
      }
      p.expect("do")
      if p.take("nothing") {
        conflict = "nothing"
      } else {
        p.expect("update")
        p.expect("set")
        conflict = "update"
        updates = p.setters()
        if p.take("where") {
          predicate = p.expression(1)
        }
      }
    }
    let returning = if p.take("returning") { p.projections() } else { [] }
    Insert({
      table,
      columns,
      values,
      conflict,
      target,
      updates,
      predicate,
      returning,
      conflict_override,
      target_predicate,
      selection,
    })
  } else if p.take("update") {
    p.update_statement(nested, None)
  } else if p.take("delete") {
    p.expect("from")
    let name = p.name()
    let predicate = if p.take("where") { p.expression(1) } else { yes() }
    let returning = if p.take("returning") { p.projections() } else { [] }
    Delete(name, predicate, returning)
  } else if p.take("pragma") {
    p.pragma()
  } else if p.take("alter") {
    p.expect("table")
    let first = p.alter_name()
    let target : AlterTarget = if p.take(".") {
      { schema: first, name: p.alter_name(), }
    } else {
      { schema: "", name: first, }
    }
    if p.take("add") {
      ignore(p.take("column"))
      let start = p.tokens[p.position].start
      let (column, unique, _, checks, foreign, stored) = p.column_def()
      // SQLite inserts the text from the name to the end of the statement,
      // comments included, less a final `;` and white space.
      let next = p.tokens[p.position]
      let mut end = if next.word == ";" || next.word == "" {
        next.end
      } else {
        p.tokens[p.position - 1].end
      }
      while end > start &&
            (
              p.source[end - 1] == b';' ||
              p.source[end - 1] == b' ' ||
              (p.source[end - 1] >= b'\t' && p.source[end - 1] <= b'\r')
            ) {
        end -= 1
      }
      AddColumn(target, {
        column,
        unique,
        checks: !checks.is_empty(),
        foreign: foreign is Some(_),
        stored,
        definition: @utf8.decode_lossy(p.source[start:end]),
      })
    } else if p.take("drop") {
      ignore(p.take("column"))
      let token = p.tokens[p.position]
      let name = p.alter_name()
      DropColumn(
        target,
        @utf8.decode_lossy(p.source[token.start:token.end]),
        name,
      )
    } else {
      p.expect("rename")
      if p.take("to") {
        RenameTable(target, p.alter_name())
      } else {
        ignore(p.take("column"))
        let token = p.tokens[p.position]
        let old = p.alter_name()
        p.expect("to")
        let quoted = p.tokens[p.position].kind == 1 ||
          p.tokens[p.position].kind == 2
        RenameColumn(
          target,
          @utf8.decode_lossy(p.source[token.start:token.end]),
          old,
          p.alter_name(),
          quoted,
        )
      }
    }
  } else {
    fail("unsupported SQL statement: " + word)
  }
  if !nested {
    ignore(p.take(";"))
    guard p.peek() == "" else {
      fail("unsupported or trailing SQL: " + p.tokens[p.position].word)
    }
  }
  stmt
}
