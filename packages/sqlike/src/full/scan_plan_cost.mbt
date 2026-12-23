///|
/// SQLite's query planner for one table: which index a SELECT reads, and in
/// which direction. Rows of an index scan come out in index order, and the
/// stable sorts, first-occurrence DISTINCT and groups that follow keep that
/// order among ties, as SQLite's sorter does. The planner ports where.c's
/// costs without STAT4 or sqlite_stat1, and gives up (`None`) on anything it
/// does not model; the caller then keeps reading the table in rowid order.

///|
/// LogEst: 10*log2(x), as sqlite3LogEst.
fn log_est(value : Int64) -> Int32 {
  let digits : FixedArray[Int32] = [0, 2, 3, 5, 6, 7, 8, 9]
  let mut x = value
  let mut y = 40
  if x < 8L {
    if x < 2L {
      return 0
    }
    while x < 8L {
      y -= 10
      x = x << 1
    }
  } else {
    while x > 255L {
      y += 40
      x = x >> 4
    }
    while x > 15L {
      y += 10
      x = x >> 1
    }
  }
  digits[(x & 7L).to_int()] + y - 10
}

///|
fn log_est_add(a : Int32, b : Int32) -> Int32 {
  let steps : FixedArray[Int32] = [
    10, 10, 9, 9, 8, 8, 7, 7, 7, 6, 6, 6, 5, 5, 5, 4, 4, 4, 4, 3, 3, 3, 3, 3, 3,
    2, 2, 2, 2, 2, 2, 2,
  ]
  if a >= b {
    if a > b + 49 {
      a
    } else if a > b + 31 {
      a + 1
    } else {
      a + steps[a - b]
    }
  } else if b > a + 49 {
    b
  } else if b > a + 31 {
    b + 1
  } else {
    b + steps[b - a]
  }
}

///|
fn est_log(n : Int32) -> Int32 {
  if n <= 10 {
    0
  } else {
    log_est(n.to_int64()) - 33
  }
}

///|
/// `Column.szEst` from sqlite3AffinityType: a 32-bit window of the last four
/// lower-cased characters of the declared type.
fn plan_column_size(declared : String) -> Int32 {
  let word = (a : Char, b : Char, c : Char, d : Char) => {
    (a.to_int() << 24) | (b.to_int() << 16) | (c.to_int() << 8) | d.to_int()
  }
  // Bytes as sqlite3UpperToLower sees them: no non-ASCII byte is part of a
  // match, so one placeholder per character gives the same matches.
  let chars = declared
    .to_array()
    .map(ch => {
      if ch >= 'A' && ch <= 'Z' {
        (ch.to_int() + 32).unsafe_to_char()
      } else if ch.to_int() >= 128 {
        '\u{80}'
      } else {
        ch
      }
    })
  if chars.is_empty() {
    return 1
  }
  let mut h = 0
  // 0 numeric, 1 text, 2 blob, 3 real, 4 integer
  let mut affinity = 0
  let mut char_at = -1
  for i, ch in chars {
    h = (h << 8) + (ch.to_int() & 0xff)
    let next = i + 1
    if h == word('c', 'h', 'a', 'r') {
      affinity = 1
      char_at = next
    } else if h == word('c', 'l', 'o', 'b') || h == word('t', 'e', 'x', 't') {
      affinity = 1
    } else if h == word('b', 'l', 'o', 'b') && (affinity == 0 || affinity == 3) {
      affinity = 2
      if next < chars.length() && chars[next] == '(' {
        char_at = next
      }
    } else if (
        h == word('r', 'e', 'a', 'l') ||
        h == word('f', 'l', 'o', 'a') ||
        h == word('d', 'o', 'u', 'b')
      ) &&
      affinity == 0 {
      affinity = 3
    } else if (h & 0xFFFFFF) == word('\u{0}', 'i', 'n', 't') {
      affinity = 4
      break
    }
  }
  let mut v = 0
  if affinity == 1 || affinity == 2 {
    if char_at >= 0 {
      let mut i = char_at
      while i < chars.length() {
        if chars[i] >= '0' && chars[i] <= '9' {
          // sqlite3GetInt32: the digit run, 0 when it overflows.
          let mut n = 0L
          let mut j = i
          while j < chars.length() &&
                chars[j] >= '0' &&
                chars[j] <= '9' &&
                n <= 2147483647L {
            n = n * 10L + (chars[j].to_int() - '0'.to_int()).to_int64()
            j += 1
          }
          v = if n > 2147483647L { 0 } else { n.to_int() }
          break
        }
        i += 1
      }
    } else {
      v = 16
    }
  }
  let size = v / 4 + 1
  if size > 255 {
    255
  } else {
    size
  }
}

///|
/// `Table.szTabRow`.
fn plan_table_width(table : Table, ipk : Int32) -> Int32 {
  let mut width = 0L
  for column in table.columns {
    width += plan_column_size(column.declared).to_int64()
  }
  if ipk < 0 {
    width += 1L
  }
  log_est(width * 4L)
}

///|
/// `Index.szIdxRow` over the index's columns, -1 for the rowid.
fn plan_index_width(table : Table, columns : Array[Int32]) -> Int32 {
  let mut width = 0L
  for column in columns {
    width += if column < 0 {
      1L
    } else {
      plan_column_size(table.columns[column].declared).to_int64()
    }
  }
  log_est(width * 4L)
}
