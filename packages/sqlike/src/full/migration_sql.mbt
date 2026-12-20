///|
/// Lex `sql` with every name token in `names` marked by its ordinal, so the
/// parse says which tokens a schema object resolves to (SQLite records the
/// token of each name while it parses an object for ALTER TABLE). None when
/// no token has one of the names.
fn trace_lex(sql : String, names : Array[String]) -> Parser? raise SqlError {
  let p = lex(sql)
  let mut marked = false
  for i, token in p.tokens {
    if (token.kind == 0 || token.kind == 2) &&
      names.contains(identifier(token.word)) {
      p.tokens[i] = { ..token, word: token.word + "\u{0}" + i.to_string(), }
      marked = true
    }
  }
  if marked {
    Some(p)
  } else {
    None
  }
}

///|
/// `renameEditSql`: each token becomes the new name. A table's new name is
/// always quoted; a column's is bare where both the old token and the new
/// name in the ALTER statement are bare. A quoted name gets a space when a
/// quote follows the token.
fn rename_edit_sql(
  sql : String,
  tokens : Array[Token],
  hits : Array[Int32],
  name : String,
  quote : Bool,
) -> String {
  if hits.is_empty() {
    return sql
  }
  let source = @utf8.encode(sql)
  let ordered = hits.map(i => tokens[i])
  ordered.sort_by((a, b) => a.start.compare(b.start))
  let quoted = "\"" + name.replace_all(old="\"", new="\"\"") + "\""
  let out = @buffer.Buffer()
  let mut cursor = 0
  for token in ordered {
    out.write_bytes(source[cursor:token.start].to_owned())
    let first = source[token.start]
    let bare = first != b'"' && first != b'[' && first != b'`' && first != b'\''
    if !quote && bare {
      out.write_bytes(@utf8.encode(name))
    } else {
      out.write_bytes(@utf8.encode(quoted))
      if token.end < source.length() && source[token.end] == b'"' {
        out.write_byte(b' ')
      }
    }
    cursor = token.end
  }
  out.write_bytes(source[cursor:].to_owned())
  @utf8.decode_lossy(out.to_bytes())
}

///|
/// Where CREATE TABLE text has its column definitions: the byte offset of
/// each definition's name, whether it has a column UNIQUE constraint, and
/// SQLite's `addColOffset` (the comma before the first table constraint, or
/// the closing parenthesis).
priv struct TableLayout {
  names : Array[Int32]
  unique : Array[Bool]
  offset : Int32
}

///|
fn table_layout(sql : String) -> TableLayout raise SqlError {
  let tokens = lex(sql).tokens
  let mut i = 0
  while i < tokens.length() && !(tokens[i].kind == 4 && tokens[i].word == "(") {
    i += 1
  }
  let names : Array[Int32] = []
  let unique : Array[Bool] = []
  let mut depth = 0
  let mut item = true
  let mut column = false
  let mut offset = -1
  for j in (i + 1)..<tokens.length() {
    let token = tokens[j]
    if depth == 0 && item {
      item = false
      let word = if token.kind == 0 { identifier(token.word) } else { "" }
      if ["constraint", "primary", "unique", "check", "foreign"].contains(word) {
        if offset < 0 {
          offset = tokens[j - 1].start
        }
        column = false
      } else {
        names.push(token.start)
        unique.push(false)
        column = true
        continue
      }
    }
    if token.kind != 4 {
      if depth == 0 &&
        column &&
        token.kind == 0 &&
        identifier(token.word) == "unique" {
        unique[unique.length() - 1] = true
      }
    } else if token.word == "(" {
      depth += 1
    } else if token.word == ")" {
      if depth == 0 {
        if offset < 0 {
          offset = token.start
        }
        break
      }
      depth -= 1
    } else if depth == 0 && token.word == "," {
      item = true
    }
  }
  guard offset >= 0 && !names.is_empty() else { fail("corrupt table SQL") }
  { names, unique, offset, }
}

///|
/// `sqlite_drop_column`: from the column's name to the next column's name,
/// or for the last column from the comma before it to `addColOffset`.
fn drop_column_sql(sql : String, index : Int32) -> String raise SqlError {
  let layout = table_layout(sql)
  let source = @utf8.encode(sql)
  guard index < layout.names.length() else { fail("corrupt table SQL") }
  let mut start = layout.names[index]
  let end = if index + 1 < layout.names.length() {
    layout.names[index + 1]
  } else {
    while start > 0 && source[start] != b',' {
      start -= 1
    }
    layout.offset
  }
  @utf8.decode_lossy(source[0:start]) + @utf8.decode_lossy(source[end:])
}

///|
/// `sqlite3AlterFinishAddColumn`: the definition after `addColOffset`.
fn add_column_sql(sql : String, definition : String) -> String raise SqlError {
  let offset = table_layout(sql).offset
  let source = @utf8.encode(sql)
  @utf8.decode_lossy(source[0:offset]) +
  ", " +
  definition +
  @utf8.decode_lossy(source[offset:])
}
