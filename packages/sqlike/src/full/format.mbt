///|
/// Deliberately bounded portable subset of SQLite's SQL formatter. Floating
/// conversions and newer escaping dialects fail explicitly until differential
/// tests establish their exact output across supported SQLite versions.
const FORMAT_OUTPUT_LIMIT : Int32 = 1048576

///|
priv struct FormatArguments {
  values : Array[Value]
  mut index : Int32
}

///|
fn FormatArguments::next(self : FormatArguments) -> Value {
  let index = self.index
  self.index += 1
  self.values.get(index).unwrap_or(Null)
}

///|
fn format_extent(value : Int64) -> Int32 raise SqlError {
  guard value >= -1048576L && value <= 1048576L else {
    fail("format output limit exceeded")
  }
  value.abs().to_int()
}

///|
fn format_repeat(text : String, count : Int32) -> String raise SqlError {
  let bytes = @utf8.encode(text).length()
  guard count >= 0 && (bytes == 0 || count <= FORMAT_OUTPUT_LIMIT / bytes) else {
    fail("format output limit exceeded")
  }
  let out = StringBuilder()
  for _ in 0..<count {
    out.write_string(text)
  }
  out.to_string()
}

///|
fn format_terminated(text : String) -> String {
  let out = StringBuilder()
  for c in text.iter() {
    if c == '\u{0}' {
      break
    }
    out.write_char(c)
  }
  out.to_string()
}

///|
fn format_number(
  chars : Array[Char],
  start : Int32,
) -> (Int32, Int32) raise SqlError {
  let mut value = 0
  let mut i = start
  while i < chars.length() && chars[i] >= '0' && chars[i] <= '9' {
    value = value * 10 + chars[i].to_int() - 48
    guard value <= FORMAT_OUTPUT_LIMIT else {
      fail("format output limit exceeded")
    }
    i += 1
  }
  (value, i)
}

///|
fn format_string_slice(
  text : String,
  precision : Int32,
  characters : Bool,
) -> String raise SqlError {
  if precision < 0 {
    return text
  }
  if characters {
    let chars = text.iter().to_array()
    return String::from_iter(chars[0:precision].iter())
  }
  let bytes = @utf8.encode(text)
  @utf8.decode(bytes[0:precision].to_owned()) catch {
    _ => fail("unsupported format: precision splits a UTF-8 character")
  }
}

///|
fn format_integer(
  value : Value,
  kind : Char,
  width : Int32,
  precision : Int32,
  zero : Bool,
  plus : Bool,
  space : Bool,
  alternate : Bool,
  comma : Bool,
) -> String raise SqlError {
  let n = integer_value(value)
  let signed = kind == 'd' || kind == 'i' || kind == 'r'
  let magnitude = if signed && n < 0L {
    0UL - n.reinterpret_as_uint64()
  } else {
    n.reinterpret_as_uint64()
  }
  let sign = if signed {
    if n < 0L {
      "-"
    } else if plus {
      "+"
    } else if space {
      " "
    } else {
      ""
    }
  } else {
    ""
  }
  let base = if kind == 'o' {
    8UL
  } else if ['x', 'X', 'p'].contains(kind) {
    16UL
  } else {
    10UL
  }
  let alphabet = if kind == 'X' || kind == 'p' {
    b"0123456789ABCDEF"
  } else {
    b"0123456789abcdef"
  }
  let mut remaining = magnitude
  let mut digits = ""
  while true {
    digits = alphabet[(remaining % base).to_int()]
      .to_int()
      .unsafe_to_char()
      .to_string() +
      digits
    remaining = remaining / base
    if remaining == 0UL {
      break
    }
  }
  if kind == 'r' {
    // SQLite counts the ordinal suffix as part of the zero-padded digits.
    let last = (magnitude % 10UL).to_int()
    let index = if last >= 4 || magnitude / 10UL % 10UL == 1UL {
      0
    } else {
      last
    }
    digits = digits + ["th", "st", "nd", "rd"][index]
  }
  let precision = if zero {
    precision.max(width - sign.length())
  } else {
    precision
  }
  digits = format_repeat("0", (precision - digits.length()).max(0)) + digits
  if comma && base == 10UL && kind != 'r' {
    let out = StringBuilder()
    for i, c in digits.iter().to_array() {
      if i > 0 && (digits.length() - i) % 3 == 0 {
        out.write_char(',')
      }
      out.write_char(c)
    }
    digits = out.to_string()
  }
  let prefix = if alternate && magnitude != 0UL {
    if kind == 'o' {
      "0"
    } else if kind == 'x' || kind == 'p' {
      "0x"
    } else if kind == 'X' {
      "0X"
    } else {
      ""
    }
  } else {
    ""
  }
  prefix + sign + digits
}

///|
/// SQLite's %#q / %#Q: unistr()-style escapes for control characters and
/// backslashes. %#Q falls back to plain quoting when no control character
/// is present.
fn format_unistr_escape(text : String, quoted : Bool) -> String raise SqlError {
  if quoted && !text.iter().any(c => c.to_int() <= 0x1f) {
    return "'" + text.replace_all(old="'", new="''") + "'"
  }
  guard @utf8.encode(text).length() <= (FORMAT_OUTPUT_LIMIT - 10) / 6 else {
    fail("format output limit exceeded")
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
fn format_value(values : Array[Value]) -> Value raise SqlError {
  if values.is_empty() || values[0] is Null {
    return Null
  }
  let template = format_terminated(checked_text_value(values[0]))
  if template.is_empty() {
    fail("unsupported SQL: empty format differs across SQLite versions")
  }
  guard @utf8.encode(template).length() <= FORMAT_OUTPUT_LIMIT else {
    fail("format output limit exceeded")
  }
  let chars = template.iter().to_array()
  let args : FormatArguments = { values, index: 1, }
  let out = StringBuilder()
  let mut size = 0
  let mut i = 0
  while i < chars.length() {
    if chars[i] != '%' {
      let start = i
      while i < chars.length() && chars[i] != '%' {
        i += 1
      }
      let text = String::from_iter(chars[start:i].iter())
      size += @utf8.encode(text).length()
      guard size <= FORMAT_OUTPUT_LIMIT else {
        fail("format output limit exceeded")
      }
      out.write_string(text)
      continue
    }
    i += 1
    if i == chars.length() {
      guard size < FORMAT_OUTPUT_LIMIT else {
        fail("format output limit exceeded")
      }
      out.write_char('%')
      break
    }
    let mut left = false
    let mut zero = false
    let mut plus = false
    let mut space = false
    let mut alternate = false
    let mut characters = false
    let mut comma = false
    while i < chars.length() {
      match chars[i] {
        '-' => left = true
        '0' => zero = true
        // SQLite keeps only the last sign flag.
        '+' => {
          plus = true
          space = false
        }
        ' ' => {
          space = true
          plus = false
        }
        '#' => alternate = true
        '!' => characters = true
        ',' => comma = true
        _ => break
      }
      i += 1
    }
    let width = if i < chars.length() && chars[i] == '*' {
      i += 1
      let n = integer_value(args.next())
      if n < 0L {
        left = true
      }
      format_extent(n)
    } else {
      let (n, next) = format_number(chars, i)
      i = next
      n
    }
    let precision = if i < chars.length() && chars[i] == '.' {
      i += 1
      if i < chars.length() && chars[i] == '*' {
        i += 1
        format_extent(integer_value(args.next()))
      } else {
        let (n, next) = format_number(chars, i)
        i = next
        n
      }
    } else {
      -1
    }
    if i < chars.length() && chars[i] == 'l' {
      i += 1
      if i < chars.length() && chars[i] == 'l' {
        i += 1
      }
    }
    guard i < chars.length() else {
      fail("unsupported format: incomplete substitution")
    }
    let kind = chars[i]
    i += 1
    if kind == 'n' {
      continue
    }
    let value : Value = if kind == '%' { Null } else { args.next() }
    let text = if ['d', 'i', 'u', 'x', 'X', 'o', 'p', 'r'].contains(kind) {
      format_integer(
        value, kind, width, precision, zero, plus, space, alternate, comma,
      )
    } else if ['f', 'e', 'E', 'g', 'G'].contains(kind) {
      format_float(
        value,
        kind,
        width,
        precision,
        left,
        zero,
        if plus {
          '+'
        } else if space {
          ' '
        } else {
          '\u{0}'
        },
        alternate,
        characters,
        comma,
      )
    } else if kind == '%' {
      "%"
    } else if kind == 'c' {
      let text = format_terminated(checked_text_value(value))
      let first = text.iter().next().unwrap_or('\u{0}')
      format_repeat(first.to_string(), precision.max(1))
    } else if ['s', 'z', 'q', 'Q', 'w'].contains(kind) {
      if value is Null && kind == 'Q' {
        format_string_slice("NULL", precision, characters)
      } else {
        let text = if value is Null {
          if kind == 'q' || kind == 'w' {
            "(NULL)"
          } else {
            ""
          }
        } else {
          format_terminated(checked_text_value(value))
        }
        guard @utf8.encode(text).length() <= FORMAT_OUTPUT_LIMIT else {
          fail("format output limit exceeded")
        }
        let text = format_string_slice(text, precision, characters)
        if kind == 'q' || kind == 'Q' || kind == 'w' {
          // Quote escaping can double the retained bytes. Check before replacing.
          guard @utf8.encode(text).length() <= (FORMAT_OUTPUT_LIMIT - 2) / 2 else {
            fail("format output limit exceeded")
          }
          if alternate && kind != 'w' {
            format_unistr_escape(text, kind == 'Q')
          } else {
            let text = if kind == 'w' {
              text.replace_all(old="\"", new="\"\"")
            } else {
              text.replace_all(old="'", new="''")
            }
            if kind == 'Q' {
              "'" + text + "'"
            } else {
              text
            }
          }
        } else {
          text
        }
      }
    } else {
      fail("unsupported format conversion: " + kind.to_string())
    }
    let length = if kind == 'c' || characters {
      text.iter().count()
    } else {
      @utf8.encode(text).length()
    }
    let padding = (width - length).max(0)
    let bytes = @utf8.encode(text).length()
    guard padding <= FORMAT_OUTPUT_LIMIT - size &&
      bytes <= FORMAT_OUTPUT_LIMIT - size - padding else {
      fail("format output limit exceeded")
    }
    let spaces = format_repeat(" ", padding)
    if !left {
      out.write_string(spaces)
    }
    out.write_string(text)
    if left {
      out.write_string(spaces)
    }
    size += bytes + padding
  }
  Text(out.to_string())
}

///|
/// SQLite printf etFLOAT / etEXP / etGENERIC rendering, including its own
/// field padding. Infinity without zero padding is returned unpadded because
/// SQLite pads it with the generic space padding.
fn format_float(
  value : Value,
  kind : Char,
  width : Int32,
  precision : Int32,
  left : Bool,
  zero : Bool,
  sign_flag : Char,
  alternate : Bool,
  altform2 : Bool,
  comma : Bool,
) -> String raise SqlError {
  let mut precision = if precision < 0 { 6 } else { precision }
  let generic = kind == 'g' || kind == 'G'
  let fixed = kind == 'f'
  let round = if fixed {
    -precision
  } else if generic {
    if precision == 0 {
      precision = 1
    }
    precision
  } else {
    precision + 1
  }
  let decoded = fp_decode(
    as_double(value),
    round,
    if altform2 {
      20
    } else {
      16
    },
  )
  let mut digits = decoded.digits
  let mut point = decoded.point
  if decoded.special == 2 {
    return if zero { "null" } else { "NaN" }
  }
  if decoded.special == 1 {
    if !zero {
      return if decoded.negative {
        "-Inf"
      } else if sign_flag != '\u{0}' {
        sign_flag.to_string() + "Inf"
      } else {
        "Inf"
      }
    }
    digits = [9]
    point = 1000
  }
  let prefix = if decoded.negative {
    if alternate && sign_flag == '\u{0}' && fixed && point <= round {
      '\u{0}'
    } else {
      '-'
    }
  } else {
    sign_flag
  }
  let n = digits.length()
  let mut exponent_form = kind == 'e' || kind == 'E'
  let rtz = if generic {
    precision -= 1
    if point - 1 < -4 || point - 1 > precision {
      exponent_form = true
    } else {
      precision -= point - 1
    }
    !alternate
  } else {
    altform2
  }
  // Zero runs are bounded by format_repeat; the caller checks the final size.
  let mut e2 = if exponent_form { 0 } else { point - 1 }
  let out = StringBuilder()
  if prefix != '\u{0}' {
    out.write_char(prefix)
  }
  let mut j = 0
  if e2 < 0 {
    out.write_char('0')
  } else if comma {
    while e2 >= 0 {
      if j < n {
        out.write_char((digits[j] + 48).unsafe_to_char())
        j += 1
      } else {
        out.write_char('0')
      }
      if e2 % 3 == 0 && e2 > 1 {
        out.write_char(',')
      }
      e2 -= 1
    }
  } else {
    j = (e2 + 1).min(n)
    for k in 0..<j {
      out.write_char((digits[k] + 48).unsafe_to_char())
    }
    e2 -= j
    if e2 >= 0 {
      out.write_string(format_repeat("0", e2 + 1))
      e2 = -1
    }
  }
  let dot = precision > 0 || alternate || altform2
  if dot {
    out.write_char('.')
  }
  if e2 < -1 && precision > 0 {
    let zeros = (-1 - e2).min(precision)
    out.write_string(format_repeat("0", zeros))
    precision -= zeros
  }
  if precision > 0 {
    let count = (n - j).min(precision)
    if count > 0 {
      for k in j..<(j + count) {
        out.write_char((digits[k] + 48).unsafe_to_char())
      }
      precision -= count
    }
    if precision > 0 && !rtz {
      out.write_string(format_repeat("0", precision))
    }
  }
  let mut text = out.to_string()
  if rtz && dot {
    let mut end = text.length()
    while text[end - 1] == '0' {
      end -= 1
    }
    text = if text[end - 1] == '.' {
      if altform2 {
        text[0:end].to_owned() + "0"
      } else {
        text[0:end - 1].to_owned()
      }
    } else {
      text[0:end].to_owned()
    }
  }
  if exponent_form {
    let mut exponent = point - 1
    let suffix = StringBuilder()
    suffix.write_char(if kind == 'e' || kind == 'g' { 'e' } else { 'E' })
    if exponent < 0 {
      suffix.write_char('-')
      exponent = -exponent
    } else {
      suffix.write_char('+')
    }
    if exponent >= 100 {
      suffix.write_char((exponent / 100 + 48).unsafe_to_char())
      exponent %= 100
    }
    suffix.write_char((exponent / 10 + 48).unsafe_to_char())
    suffix.write_char((exponent % 10 + 48).unsafe_to_char())
    text = text + suffix.to_string()
  }
  let length = text.length()
  if length >= width {
    return text
  }
  let padding = width - length
  if left {
    text + format_repeat(" ", padding)
  } else if !zero {
    format_repeat(" ", padding) + text
  } else {
    let adjust = if prefix != '\u{0}' { 1 } else { 0 }
    text[0:adjust].to_owned() +
    format_repeat("0", padding) +
    text[adjust:].to_owned()
  }
}
