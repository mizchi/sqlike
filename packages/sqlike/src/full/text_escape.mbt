///|
fn unistr_hex_digit(c : Char) -> Int32? {
  let code = c.to_int()
  if code >= 48 && code <= 57 {
    Some(code - 48)
  } else if code >= 97 && code <= 102 {
    Some(code - 87)
  } else if code >= 65 && code <= 70 {
    Some(code - 55)
  } else {
    None
  }
}

///|
/// The value of count hex digits at chars[start:], as SQLite's isNHex().
fn unistr_hex(
  chars : Array[Char],
  start : Int32,
  count : Int32,
) -> UInt32 raise SqlError {
  let mut value = 0U
  for i in start..<(start + count) {
    guard i < chars.length() && unistr_hex_digit(chars[i]) is Some(digit) else {
      fail("invalid Unicode escape")
    }
    value = (value << 4) + digit.reinterpret_as_uint()
  }
  value
}

///|
/// SQLite's unistr(): \XXXX, \+XXXXXX, \uXXXX, \UXXXXXXXX and \\ escapes.
/// Like SQLite's strchr() scan, text after an embedded NUL is copied as is.
/// SQLite writes surrogates and values above U+10FFFF as non-UTF-8 bytes;
/// portable TEXT cannot hold them, so they are rejected.
fn unistr_value(value : Value) -> Value raise SqlError {
  if value is Null {
    return Null
  }
  let chars = checked_text_value(value).iter().to_array()
  let out = StringBuilder()
  let mut i = 0
  while i < chars.length() {
    let c = chars[i]
    if c == '\u{0}' {
      for rest in chars[i:] {
        out.write_char(rest)
      }
      break
    }
    if c != '\\' {
      out.write_char(c)
      i += 1
      continue
    }
    let next = if i + 1 < chars.length() { chars[i + 1] } else { '\u{0}' }
    let code = if next == '\\' {
      i += 2
      0x5cU
    } else if unistr_hex_digit(next) is Some(_) {
      let v = unistr_hex(chars, i + 1, 4)
      i += 5
      v
    } else if next == '+' {
      let v = unistr_hex(chars, i + 2, 6)
      i += 8
      v
    } else if next == 'u' {
      let v = unistr_hex(chars, i + 2, 4)
      i += 6
      v
    } else if next == 'U' {
      let v = unistr_hex(chars, i + 2, 8)
      i += 10
      v
    } else {
      fail("invalid Unicode escape")
    }
    guard code <= 0x10ffffU && (code < 0xd800U || code > 0xdfffU) else {
      fail("unsupported SQL: unistr escape is not a Unicode scalar value")
    }
    out.write_char(code.reinterpret_as_int().unsafe_to_char())
  }
  Text(out.to_string())
}

///|
/// SQLite's %#q / %#Q and unistr_quote() text escaping: \u00XX for control
/// characters and \\ for backslash. With quoted, text without control
/// characters keeps plain '...' quoting and other text becomes unistr('...').
fn unistr_escape(text : String, quoted : Bool) -> String {
  if quoted && !text.iter().any(c => c.to_int() <= 0x1f) {
    return "'" + text.replace_all(old="'", new="''") + "'"
  }
  let out = StringBuilder()
  if quoted {
    out.write_string("unistr('")
  }
  for c in text.iter() {
    let code = c.to_int()
    if c == '\'' {
      out.write_string("''")
    } else if c == '\\' {
      out.write_string("\\\\")
    } else if code <= 0x1f {
      out.write_string("\\u00")
      out.write_char(if code >= 0x10 { '1' } else { '0' })
      out.write_char(b"0123456789abcdef"[code & 0xf].to_int().unsafe_to_char())
    } else {
      out.write_char(c)
    }
  }
  if quoted {
    out.write_string("')")
  }
  out.to_string()
}

///|
/// unistr_quote(): quote() with %#Q text escaping.
fn unistr_quote_value(value : Value) -> String {
  match value {
    Text(s) => {
      let out = StringBuilder()
      for c in s.iter() {
        if c == '\u{0}' {
          break
        }
        out.write_char(c)
      }
      unistr_escape(out.to_string(), true)
    }
    _ => sql_quote_value(value)
  }
}

///|
fn unhex_read_353(c : Char) -> Char {
  if c == '\u{FFFE}' || c == '\u{FFFF}' {
    '\u{FFFD}'
  } else {
    c
  }
}

///|
/// SQLite's unhex(): pairs of hex digits, optionally separated by characters
/// from the second argument. Any other character, or a separator inside a
/// pair, gives NULL. Decoding stops at an embedded NUL.
fn unhex_value(values : Array[Value]) -> Value raise SqlError {
  if values.any(v => v is Null) {
    return Null
  }
  let hex = checked_text_value(values[0]).iter().to_array()
  let pass = if values.length() == 2 {
    checked_text_value(values[1]).iter().to_array()
  } else {
    []
  }
  let result = unhex_decode(hex, pass, c => c)
  // SQLite 3.53.4's UTF-8 reader turns U+FFFE and U+FFFF into U+FFFD in both
  // arguments, and 3.54.1 keeps them; SQLike answers only where both agree.
  let special = (c : Char) => c == '\u{FFFE}' || c == '\u{FFFF}'
  if hex.any(special) || pass.any(special) {
    let same = match (result, unhex_decode(hex, pass, unhex_read_353)) {
      (Null, Null) => true
      (Blob(a), Blob(b)) => a == b
      _ => false
    }
    guard same else {
      fail(
        "unsupported SQL: unhex separator U+FFFE / U+FFFF differs across SQLite versions",
      )
    }
  }
  result
}

///|
/// unhex() of `hex` with the separators in `pass`, each character of both
/// read through `read`.
fn unhex_decode(
  hex : Array[Char],
  pass : Array[Char],
  read : (Char) -> Char,
) -> Value {
  let separators : Map[Char, Bool] = Map([])
  for c in pass {
    separators[read(c)] = true
  }
  let out = @buffer.Buffer()
  let mut i = 0
  while i < hex.length() && hex[i] != '\u{0}' {
    while unistr_hex_digit(hex[i]) is None {
      if !separators.contains(read(hex[i])) {
        return Null
      }
      i += 1
      if i == hex.length() || hex[i] == '\u{0}' {
        return Blob(out.to_bytes())
      }
    }
    let high = unistr_hex_digit(hex[i]).unwrap()
    i += 1
    guard i < hex.length() && unistr_hex_digit(hex[i]) is Some(low) else {
      return Null
    }
    i += 1
    out.write_byte((high * 16 + low).to_byte())
  }
  Blob(out.to_bytes())
}
