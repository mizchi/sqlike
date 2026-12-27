///|
/// The date and time functions follow SQLite's date.c (3.53.4). A value is a
/// julian day in milliseconds (jd) and the broken-down fields read or derived
/// from it, each with its own validity flag; modifiers update whichever form
/// date.c updates, so rounding, day-of-month overflow and fractional seconds
/// come out as in SQLite. Arithmetic is Gregorian UTC, independent of the
/// host's Date and time zone APIs.
///
/// Where 3.54.1 gives another result (hour 24, "end of" and "weekday" with a
/// minus sign) the call fails explicitly, as does a conversion that needs the
/// host time zone ("localtime", and "utc" of a time not known to be UTC).
priv struct DateTime {
  mut jd : Int64
  mut year : Int32
  mut month : Int32
  mut day : Int32
  mut hour : Int32
  mut minute : Int32
  mut tz : Int32
  mut second : Double
  mut valid_jd : Bool
  mut valid_ymd : Bool
  mut valid_hms : Bool
  mut floor_days : Int32
  mut raw : Bool
  mut error : Bool
  mut subsec : Bool
  mut utc : Bool
}

///|
fn DateTime::new() -> DateTime {
  {
    jd: 0L,
    year: 0,
    month: 0,
    day: 0,
    hour: 0,
    minute: 0,
    tz: 0,
    second: 0.0,
    valid_jd: false,
    valid_ymd: false,
    valid_hms: false,
    floor_days: 0,
    raw: false,
    error: false,
    subsec: false,
    utc: false,
  }
}

///|
fn DateTime::copy(self : DateTime) -> DateTime {
  { ..self, }
}

///|
/// datetimeError: every field cleared, with the error flag kept.
fn DateTime::fail(self : DateTime) -> Unit {
  self.jd = 0L
  self.year = 0
  self.month = 0
  self.day = 0
  self.hour = 0
  self.minute = 0
  self.tz = 0
  self.second = 0.0
  self.valid_jd = false
  self.valid_ymd = false
  self.valid_hms = false
  self.floor_days = 0
  self.raw = false
  self.subsec = false
  self.utc = false
  self.error = true
}

///|
/// The julian day of 9999-12-31 23:59:59.999 in milliseconds.
const DATE_MAX_JD : Int64 = 464269060799999L

///|
/// Milliseconds from the julian day epoch to 1970-01-01.
const DATE_UNIX_JD : Int64 = 210866760000000L

///|
/// A byte of a C string: 0 at and after its end.
fn date_byte(b : Bytes, i : Int32) -> Int32 {
  if i >= 0 && i < b.length() {
    b[i].to_int()
  } else {
    0
  }
}

///|
fn date_space(c : Int32) -> Bool {
  c == 32 || (c >= 9 && c <= 13)
}

///|
fn date_digit(c : Int32) -> Bool {
  c >= 48 && c <= 57
}

///|
/// sqlite3_strnicmp against an ASCII lower-case word, or sqlite3_stricmp when
/// whole is true.
fn date_word(b : Bytes, start : Int32, word : Bytes, whole : Bool) -> Bool {
  for i in 0..<word.length() {
    let c = date_byte(b, start + i)
    let lower = if c >= 65 && c <= 90 { c + 32 } else { c }
    if lower != word[i].to_int() {
      return false
    }
  }
  !whole || date_byte(b, start + word.length()) == 0
}

///|
/// The text SQLite's C code reads: the value's UTF-8 up to its first NUL.
fn date_text(value : Value) -> Bytes {
  let b = @utf8.encode(text_value(value))
  for i in 0..<b.length() {
    if b[i] == b'\x00' {
      return Bytes::from_array(b[0:i].to_array())
    }
  }
  b
}

///|
/// getDigits: each spec is (digits, minimum, maximum, separator), and the
/// last one has no separator. Returns the values converted before the first
/// failure.
fn date_digits(
  b : Bytes,
  start : Int32,
  specs : Array[(Int32, Int32, Int32, Int32)],
) -> Array[Int32] {
  let out = []
  let mut i = start
  for spec in specs {
    let (count, min, max, next) = spec
    let mut value = 0
    for _ in 0..<count {
      let c = date_byte(b, i)
      if !date_digit(c) {
        return out
      }
      value = value * 10 + c - 48
      i += 1
    }
    if value < min || value > max || (next != 0 && next != date_byte(b, i)) {
      return out
    }
    out.push(value)
    i += 1
  }
  out
}

///|
/// sqlite3AtoF(z) > 0 for bytes start..<end: a decimal number with only
/// whitespace around it.
fn date_number(b : Bytes, start : Int32, end : Int32) -> Double? {
  let mut i = start
  while i < end && date_space(b[i].to_int()) {
    i += 1
  }
  let first = i
  if i < end && (b[i] == b'+' || b[i] == b'-') {
    i += 1
  }
  let mut digits = 0
  while i < end && date_digit(b[i].to_int()) {
    i += 1
    digits += 1
  }
  if i < end && b[i] == b'.' {
    i += 1
    while i < end && date_digit(b[i].to_int()) {
      i += 1
      digits += 1
    }
  }
  if digits == 0 {
    return None
  }
  if i < end && (b[i] == b'e' || b[i] == b'E') {
    let mark = i
    i += 1
    if i < end && (b[i] == b'+' || b[i] == b'-') {
      i += 1
    }
    let exponent = i
    while i < end && date_digit(b[i].to_int()) {
      i += 1
    }
    if i == exponent {
      i = mark
    }
  }
  let stop = i
  while i < end && date_space(b[i].to_int()) {
    i += 1
  }
  if i != end {
    return None
  }
  let value = parse_number(@utf8.decode_lossy(b[first:stop])) catch {
    _ => return None
  }
  match value {
    Integer(n) => Some(n.to_double())
    Real(r) => Some(r)
    _ => None
  }
}

///|
fn date_hour_24() -> Unit raise SqlError {
  fail("unsupported SQL: hour 24 differs across SQLite versions")
}

///|
/// parseTimezone: optional (+|-)HH:MM or Z, then only whitespace.
fn date_parse_timezone(b : Bytes, start : Int32, p : DateTime) -> Bool {
  let mut i = start
  while date_space(date_byte(b, i)) {
    i += 1
  }
  p.tz = 0
  let c = date_byte(b, i)
  if c == 90 || c == 122 {
    i += 1
    p.utc = true
  } else if c == 43 || c == 45 {
    let sign = if c == 45 { -1 } else { 1 }
    i += 1
    let v = date_digits(b, i, [(2, 0, 14, 58), (2, 0, 59, 0)])
    if v.length() != 2 {
      return false
    }
    i += 5
    p.tz = sign * (v[1] + v[0] * 60)
    if p.tz == 0 {
      p.utc = true
    }
  } else {
    return c == 0
  }
  while date_space(date_byte(b, i)) {
    i += 1
  }
  date_byte(b, i) == 0
}

///|
/// parseHhMmSs: HH:MM, HH:MM:SS or HH:MM:SS.F... and an optional time zone.
/// Fractional seconds stop at .999.
fn date_parse_hms(
  b : Bytes,
  start : Int32,
  p : DateTime,
) -> Bool raise SqlError {
  let v = date_digits(b, start, [(2, 0, 24, 58), (2, 0, 59, 0)])
  if v.length() != 2 {
    return false
  }
  let mut i = start + 5
  let mut s = 0
  let mut ms = 0.0
  if date_byte(b, i) == 58 {
    i += 1
    let sec = date_digits(b, i, [(2, 0, 59, 0)])
    if sec.length() != 1 {
      return false
    }
    s = sec[0]
    i += 2
    if date_byte(b, i) == 46 && date_digit(date_byte(b, i + 1)) {
      let mut scale = 1.0
      i += 1
      while date_digit(date_byte(b, i)) {
        ms = ms * 10.0 + (date_byte(b, i) - 48).to_double()
        scale *= 10.0
        i += 1
      }
      ms /= scale
      if ms > 0.999 {
        ms = 0.999
      }
    }
  }
  p.valid_jd = false
  p.raw = false
  p.valid_hms = true
  p.hour = v[0]
  p.minute = v[1]
  p.second = s.to_double() + ms
  if !date_parse_timezone(b, i, p) {
    return false
  }
  if v[0] == 24 {
    date_hour_24()
  }
  // A fraction too long for a double makes the seconds NaN, which C turns
  // into an int64 by the platform's rule (INT64_MIN on x86-64, 0 on WASM).
  if ms.is_nan() {
    fail(
      "unsupported SQL: a fraction of a second beyond a double's range differs across SQLite versions",
    )
  }
  true
}

///|
/// computeJD: Meeus' formula for the Gregorian date, then the time of day
/// and the time zone.
fn DateTime::compute_jd(self : DateTime) -> Unit {
  if self.valid_jd {
    return
  }
  let (year, month, d) = if self.valid_ymd {
    (self.year, self.month, self.day)
  } else {
    (2000, 1, 1)
  }
  let mut y = year
  let mut m = month
  if y < -4713 || y > 9999 || self.raw {
    self.fail()
    return
  }
  if m <= 2 {
    y -= 1
    m += 12
  }
  let a = (y + 4800) / 100
  let b = 38 - a + a / 4
  let x1 = 36525 * (y + 4716) / 100
  let x2 = 306001 * (m + 1) / 10000
  self.jd = (((x1 + x2 + d + b).to_double() - 1524.5) * 86400000.0).to_int64()
  self.valid_jd = true
  if self.valid_hms {
    self.jd += self.hour.to_int64() * 3600000L +
      self.minute.to_int64() * 60000L +
      (self.second * 1000.0 + 0.5).to_int64()
    if self.tz != 0 {
      self.jd -= self.tz.to_int64() * 60000L
      self.valid_ymd = false
      self.valid_hms = false
      self.tz = 0
      self.utc = true
    }
  }
}

///|
/// computeFloor: the days past the end of the month.
fn DateTime::compute_floor(self : DateTime) -> Unit {
  let d = self.day
  let m = self.month
  let y = self.year
  self.floor_days = if d <= 28 {
    0
  } else if ((1 << m) & 0x15aa) != 0 {
    0
  } else if m != 2 {
    if d == 31 {
      1
    } else {
      0
    }
  } else if y % 4 != 0 || (y % 100 == 0 && y % 400 != 0) {
    d - 28
  } else {
    d - 29
  }
}

///|
/// parseYyyyMmDd: [-]YYYY-MM-DD, then spaces or T and an optional time.
fn date_parse_ymd(b : Bytes, p : DateTime) -> Bool raise SqlError {
  let negative = date_byte(b, 0) == 45
  let start = if negative { 1 } else { 0 }
  let v = date_digits(b, start, [
    (4, 0, 14712, 45),
    (2, 1, 12, 45),
    (2, 1, 31, 0),
  ])
  if v.length() != 3 {
    return false
  }
  let mut i = start + 10
  while date_space(date_byte(b, i)) || date_byte(b, i) == 84 {
    i += 1
  }
  if date_parse_hms(b, i, p) {
    ()
  } else if date_byte(b, i) == 0 {
    p.valid_hms = false
  } else {
    return false
  }
  p.valid_jd = false
  p.valid_ymd = true
  p.year = if negative { -v[0] } else { v[0] }
  p.month = v[1]
  p.day = v[2]
  p.compute_floor()
  if p.tz != 0 {
    p.compute_jd()
  }
  true
}

///|
fn DateTime::set_current(self : DateTime, clock : Int64?) -> Bool {
  guard clock is Some(ms) && ms + DATE_UNIX_JD > 0L else { return false }
  self.jd = ms + DATE_UNIX_JD
  self.valid_jd = true
  self.utc = true
  self.clear()
  true
}

///|
/// setRawDateNumber: a julian day when it is in range; the number is kept for
/// "unixepoch" and "auto".
fn DateTime::set_raw(self : DateTime, r : Double) -> Unit {
  self.second = r
  self.raw = true
  if r >= 0.0 && r < 5373484.5 {
    self.jd = (r * 86400000.0 + 0.5).to_int64()
    self.valid_jd = true
  }
}

///|
fn date_parse_input(
  b : Bytes,
  p : DateTime,
  clock : Int64?,
) -> Bool raise SqlError {
  if date_parse_ymd(b, p) {
    true
  } else if date_parse_hms(b, 0, p) {
    true
  } else if date_word(b, 0, b"now", true) {
    p.set_current(clock)
  } else if date_number(b, 0, b.length()) is Some(r) {
    p.set_raw(r)
    true
  } else if date_word(b, 0, b"subsec", true) ||
    date_word(b, 0, b"subsecond", true) {
    p.subsec = true
    p.set_current(clock)
  } else {
    false
  }
}

///|
fn date_valid_jd(jd : Int64) -> Bool {
  jd >= 0L && jd <= DATE_MAX_JD
}

///|
fn DateTime::compute_ymd(self : DateTime) -> Unit {
  if self.valid_ymd {
    return
  }
  if !self.valid_jd {
    self.year = 2000
    self.month = 1
    self.day = 1
  } else if !date_valid_jd(self.jd) {
    self.fail()
    return
  } else {
    let z = ((self.jd + 43200000L) / 86400000L).to_int()
    let alpha = ((z.to_double() + 32044.75) / 36524.25).to_int() - 52
    let a = z + 1 + alpha - (alpha + 100) / 4 + 25
    let b = a + 1524
    let c = ((b.to_double() - 122.1) / 365.25).to_int()
    let d = 36525 * (c & 32767) / 100
    let e = ((b - d).to_double() / 30.6001).to_int()
    let x1 = (30.6001 * e.to_double()).to_int()
    self.day = b - d - x1
    self.month = if e < 14 { e - 1 } else { e - 13 }
    self.year = if self.month > 2 { c - 4716 } else { c - 4715 }
  }
  self.valid_ymd = true
}

///|
fn DateTime::compute_hms(self : DateTime) -> Unit {
  if self.valid_hms {
    return
  }
  self.compute_jd()
  let day_ms = ((self.jd + 43200000L) % 86400000L).to_int()
  self.second = (day_ms % 60000).to_double() / 1000.0
  let day_min = day_ms / 60000
  self.minute = day_min % 60
  self.hour = day_min / 60
  self.raw = false
  self.valid_hms = true
}

///|
fn DateTime::compute_ymd_hms(self : DateTime) -> Unit {
  self.compute_ymd()
  self.compute_hms()
}

///|
/// clearYMD_HMS_TZ
fn DateTime::clear(self : DateTime) -> Unit {
  self.valid_ymd = false
  self.valid_hms = false
  self.tz = 0
}

///|
/// autoAdjustDate: a raw number outside the julian day range is unix seconds.
fn DateTime::auto_adjust(self : DateTime) -> Unit {
  if !self.raw || self.valid_jd {
    self.raw = false
  } else if self.second >= -210866760000.0 && self.second <= 253402300799.0 {
    let r = self.second * 1000.0 + 210866760000000.0
    self.clear()
    self.jd = (r + 0.5).to_int64()
    self.valid_jd = true
    self.raw = false
  }
}

///|
/// aXformType: unit name, limit of NNN (a C float) and seconds per unit.
let date_units : Array[(Bytes, Double, Double)] = [
  (b"second", 464269992787968.0, 1.0),
  (b"minute", 7737900007424.0, 60.0),
  (b"hour", 128969998336.0, 3600.0),
  (b"day", 5373485.0, 86400.0),
  (b"month", 176546.0, 2592000.0),
  (b"year", 14713.0, 31536000.0),
]

///|
/// The (Y, M) of a month count normalized as date.c does.
fn DateTime::normalize_month(self : DateTime) -> Unit {
  let x = if self.month > 0 {
    (self.month - 1) / 12
  } else {
    (self.month - 12) / 12
  }
  self.year += x
  self.month -= x * 12
}

///|
/// parseModifier. Returns false where SQLite's result is NULL.
fn date_modifier(p : DateTime, z : Bytes, idx : Int32) -> Bool raise SqlError {
  let first = date_byte(z, 0)
  let lower = if first >= 65 && first <= 90 { first + 32 } else { first }
  match lower {
    97 =>
      // auto
      if date_word(z, 0, b"auto", true) {
        if idx > 1 {
          return false
        }
        p.auto_adjust()
        true
      } else {
        false
      }
    99 =>
      // ceiling
      if date_word(z, 0, b"ceiling", true) {
        p.compute_jd()
        p.clear()
        p.floor_days = 0
        true
      } else {
        false
      }
    102 =>
      // floor
      if date_word(z, 0, b"floor", true) {
        p.compute_jd()
        p.jd -= p.floor_days.to_int64() * 86400000L
        p.clear()
        true
      } else {
        false
      }
    106 =>
      // julianday
      if date_word(z, 0, b"julianday", true) {
        if idx > 1 {
          return false
        }
        if p.valid_jd && p.raw {
          p.raw = false
          true
        } else {
          false
        }
      } else {
        false
      }
    108 =>
      if date_word(z, 0, b"localtime", true) {
        fail("unsupported date and time modifier: localtime")
      } else {
        false
      }
    117 =>
      if date_word(z, 0, b"unixepoch", true) && p.raw {
        if idx > 1 {
          return false
        }
        let r = p.second * 1000.0 + 210866760000000.0
        if r >= 0.0 && r < 464269060800000.0 {
          p.clear()
          p.jd = (r + 0.5).to_int64()
          p.valid_jd = true
          p.raw = false
          true
        } else {
          false
        }
      } else if date_word(z, 0, b"utc", true) {
        // A time known to be UTC is left as it is; another needs the host's
        // time zone.
        guard p.utc else { fail("unsupported date and time modifier: utc") }
        true
      } else {
        false
      }
    119 => date_weekday(p, z)
    115 =>
      if !date_word(z, 0, b"start of ", false) {
        if date_word(z, 0, b"subsec", true) ||
          date_word(z, 0, b"subsecond", true) {
          p.subsec = true
          true
        } else {
          false
        }
      } else if !p.valid_jd && !p.valid_ymd && !p.valid_hms {
        false
      } else {
        p.compute_ymd()
        p.valid_hms = true
        p.hour = 0
        p.minute = 0
        p.second = 0.0
        p.raw = false
        p.tz = 0
        p.valid_jd = false
        if date_word(z, 9, b"month", true) {
          p.day = 1
          true
        } else if date_word(z, 9, b"year", true) {
          p.month = 1
          p.day = 1
          true
        } else {
          date_word(z, 9, b"day", true)
        }
      }
    101 => {
      // "end of day / month / year" exists from SQLite 3.54.
      if date_word(z, 0, b"end of ", false) &&
        (p.valid_jd || p.valid_ymd || p.valid_hms) &&
        (
          date_word(z, 7, b"day", true) ||
          date_word(z, 7, b"month", true) ||
          date_word(z, 7, b"year", true)
        ) {
        fail(
          "unsupported SQL: end of day, month or year differs across SQLite versions",
        )
      }
      false
    }
    43 | 45 | 48 | 49 | 50 | 51 | 52 | 53 | 54 | 55 | 56 | 57 =>
      date_offset(p, z)
    _ => false
  }
}

///|
/// weekday N. SQLite 3.54 also accepts -6..-0 and moves backwards when the
/// number contains a minus sign; such calls fail unless both versions agree.
fn date_weekday(p : DateTime, z : Bytes) -> Bool raise SqlError {
  guard date_word(z, 0, b"weekday ", false) &&
    date_number(z, 8, z.length()) is Some(r) else {
    return false
  }
  let old = r >= 0.0 && r < 7.0 && r.to_int().to_double() == r
  let minus = z[8:].to_array().contains(b'-')
  let new = minus && r >= -6.0 && r <= 6.0 && r.to_int().to_double() == r
  if !old && !new {
    return false
  }
  if minus && old != new {
    fail(
      "unsupported SQL: weekday with a minus sign differs across SQLite versions",
    )
  }
  let n = r.to_int().to_int64()
  p.compute_ymd_hms()
  p.tz = 0
  p.valid_jd = false
  p.compute_jd()
  let mut weekday = (p.jd + 129600000L) / 86400000L % 7L
  if minus && !p.error && weekday != n.abs() {
    fail(
      "unsupported SQL: weekday with a minus sign differs across SQLite versions",
    )
  }
  if weekday > n {
    weekday -= 7L
  }
  p.jd += (n - weekday) * 86400000L
  p.clear()
  true
}

///|
/// The modifiers that start with a sign or a digit: NNN units,
/// (+|-)HH:MM[:SS[.FFF]] and (+|-)YYYY-MM-DD [HH:MM[:SS[.FFF]]].
fn date_offset(p : DateTime, z : Bytes) -> Bool raise SqlError {
  let sign = z[0].to_int()
  let mut n = 1
  while date_byte(z, n) != 0 {
    let c = date_byte(z, n)
    if c == 58 || date_space(c) {
      break
    }
    if c == 45 {
      if n == 5 && date_digits(z, 1, [(4, 0, 14712, 0)]).length() == 1 {
        break
      }
      if n == 6 && date_digits(z, 1, [(5, 0, 14712, 0)]).length() == 1 {
        break
      }
    }
    n += 1
  }
  guard date_number(z, 0, n) is Some(r) else { return false }
  let mut time = 0
  let mut time_n = n
  if date_byte(z, n) == 45 {
    // (+|-)YYYY-MM-DD adds or subtracts years, months (0-11) and days (0-30).
    if sign != 43 && sign != 45 {
      return false
    }
    let base = if n == 5 { 0 } else { 1 }
    let v = date_digits(z, 1, [
      (4 + base, 0, 14712, 45),
      (2, 0, 12, 45),
      (2, 0, 31, 0),
    ])
    if v.length() != 3 || v[1] >= 12 || v[2] >= 31 {
      return false
    }
    p.compute_ymd_hms()
    p.valid_jd = false
    let mut d = v[2]
    if sign == 45 {
      p.year -= v[0]
      p.month -= v[1]
      d = -d
    } else {
      p.year += v[0]
      p.month += v[1]
    }
    p.normalize_month()
    p.compute_floor()
    p.compute_jd()
    p.valid_hms = false
    p.valid_ymd = false
    p.jd += d.to_int64() * 86400000L
    let end = 11 + base
    if date_byte(z, end) == 0 {
      return true
    }
    if date_space(date_byte(z, end)) &&
      date_digits(z, end + 1, [(2, 0, 24, 58), (2, 0, 59, 0)]).length() == 2 {
      time = end + 1
      time_n = 2
    } else {
      return false
    }
  }
  if date_byte(z, time + time_n) == 58 {
    // (+|-)HH:MM[:SS[.FFF]] adds or subtracts a time of day.
    let start = if date_digit(date_byte(z, time)) { time } else { time + 1 }
    let tx = DateTime::new()
    if !date_parse_hms(z, start, tx) {
      return false
    }
    tx.compute_jd()
    tx.jd -= 43200000L
    let day = tx.jd / 86400000L
    tx.jd -= day * 86400000L
    if sign == 45 {
      tx.jd = -tx.jd
    }
    p.compute_jd()
    p.clear()
    p.jd += tx.jd
    return true
  }
  // NNN units
  let mut i = n
  while date_space(date_byte(z, i)) {
    i += 1
  }
  let mut len = z.length() - i
  if len < 3 || len > 10 {
    return false
  }
  let last = date_byte(z, i + len - 1)
  if last == 115 || last == 83 {
    len -= 1
  }
  p.compute_jd()
  let rounder = if r < 0.0 { -0.5 } else { 0.5 }
  p.floor_days = 0
  let mut done = false
  let mut r = r
  for k, unit in date_units {
    let (name, limit, seconds) = unit
    if name.length() == len &&
      date_word(z, i, name, false) &&
      r > -limit &&
      r < limit {
      if k == 4 {
        p.compute_ymd_hms()
        p.month += r.to_int()
        p.normalize_month()
        p.compute_floor()
        p.valid_jd = false
        r -= r.to_int().to_double()
      } else if k == 5 {
        let y = r.to_int()
        p.compute_ymd_hms()
        p.year += y
        p.compute_floor()
        p.valid_jd = false
        r -= y.to_double()
      }
      p.compute_jd()
      p.jd += (r * 1000.0 * seconds + rounder).to_int64()
      done = true
      break
    }
  }
  p.clear()
  done
}

///|
/// isDate: the time value and its modifiers, or None where SQLite's result
/// is NULL.
fn date_value(args : Array[Value], clock : Int64?) -> DateTime? raise SqlError {
  let p = DateTime::new()
  // A NULL time value or modifier makes the result NULL.
  if args.iter().any(fn(arg) { arg is Null }) {
    return None
  }
  if args.is_empty() {
    return if p.set_current(clock) { Some(p) } else { None }
  }
  match args[0] {
    Integer(n) => p.set_raw(n.to_double())
    Real(r) => p.set_raw(r)
    value => if !date_parse_input(date_text(value), p, clock) { return None }
  }
  for i in 1..<args.length() {
    if !date_modifier(p, date_text(args[i]), i) {
      return None
    }
  }
  p.compute_jd()
  if p.error || !date_valid_jd(p.jd) {
    return None
  }
  if args.length() == 1 && p.valid_ymd && p.day > 28 {
    // A YYYY-MM-DD alone is normalized: 2023-02-31 is 2023-03-03.
    p.valid_ymd = false
  }
  Some(p)
}

///|
/// printf %0Nd (zero) or %Nd.
fn date_int(n : Int32, width : Int32, zero : Bool) -> String {
  let digits = n.abs().to_string()
  let sign = if n < 0 { "-" } else { "" }
  let pad = width - digits.length() - sign.length()
  if pad <= 0 {
    sign + digits
  } else if zero {
    sign + "0".repeat(pad) + digits
  } else {
    " ".repeat(pad) + sign + digits
  }
}

///|
/// HH:MM:SS, or HH:MM:SS.SSS under "subsec".
fn DateTime::hms_text(self : DateTime) -> String {
  let hm = date_int(self.hour, 2, true) + ":" + date_int(self.minute, 2, true)
  if self.subsec {
    let s = (1000.0 * self.second + 0.5).to_int()
    hm +
    ":" +
    date_int(s / 1000 % 100, 2, true) +
    "." +
    date_int(s % 1000, 3, true)
  } else {
    hm + ":" + date_int(self.second.to_int() % 100, 2, true)
  }
}

///|
/// [-]YYYY-MM-DD
fn DateTime::ymd_text(self : DateTime) -> String {
  (if self.year < 0 { "-" } else { "" }) +
  date_int(self.year.abs() % 10000, 4, true) +
  "-" +
  date_int(self.month % 100, 2, true) +
  "-" +
  date_int(self.day % 100, 2, true)
}

///|
fn DateTime::days_after_jan01(self : DateTime) -> Int32 {
  let jan01 = self.copy()
  jan01.valid_jd = false
  jan01.month = 1
  jan01.day = 1
  jan01.compute_jd()
  ((self.jd - jan01.jd + 43200000L) / 86400000L).to_int()
}

///|
fn DateTime::days_after_monday(self : DateTime) -> Int32 {
  ((self.jd + 43200000L) / 86400000L % 7L).to_int()
}

///|
fn DateTime::days_after_sunday(self : DateTime) -> Int32 {
  ((self.jd + 129600000L) / 86400000L % 7L).to_int()
}

///|
/// The Thursday of the ISO week, for %G, %g and %V.
fn DateTime::thursday(self : DateTime) -> DateTime {
  let y = self.copy()
  y.jd += (3 - self.days_after_monday()).to_int64() * 86400000L
  y.valid_ymd = false
  y.compute_ymd()
  y
}

///|
/// Seconds since 1970 with three decimals, for unixepoch's %s under "subsec".
fn date_unix_millis(ms : Int64) -> String {
  let sign = if ms < 0L { "-" } else { "" }
  let a = ms.abs()
  sign + (a / 1000L).to_string() + "." + date_int((a % 1000L).to_int(), 3, true)
}

///|
fn date_strftime(format : Bytes, x : DateTime) -> Value raise SqlError {
  x.compute_jd()
  x.compute_ymd_hms()
  let out = @buffer.Buffer()
  let mut i = 0
  while i < format.length() {
    if format[i] != b'%' {
      out.write_byte(format[i])
      i += 1
      continue
    }
    i += 1
    let text = match date_byte(format, i) {
      100 => date_int(x.day, 2, true)
      101 => date_int(x.day, 2, false)
      102 => {
        let s = if x.second > 59.999 { 59.999 } else { x.second }
        format_float(
          Real(s),
          'f',
          6,
          3,
          false,
          true,
          '\u{0}',
          false,
          false,
          false,
        )
      }
      70 =>
        date_int(x.year, 4, true) +
        "-" +
        date_int(x.month, 2, true) +
        "-" +
        date_int(x.day, 2, true)
      71 => date_int(x.thursday().year, 4, true)
      103 => date_int(x.thursday().year % 100, 2, true)
      72 => date_int(x.hour, 2, true)
      107 => date_int(x.hour, 2, false)
      73 | 108 => {
        let h = if x.hour > 12 {
          x.hour - 12
        } else if x.hour == 0 {
          12
        } else {
          x.hour
        }
        date_int(h, 2, date_byte(format, i) == 73)
      }
      106 => date_int(x.days_after_jan01() + 1, 3, true)
      74 =>
        format_float(
          Real(x.jd.to_double() / 86400000.0),
          'g',
          0,
          16,
          false,
          false,
          '\u{0}',
          false,
          false,
          false,
        )
      109 => date_int(x.month, 2, true)
      77 => date_int(x.minute, 2, true)
      112 => if x.hour >= 12 { "PM" } else { "AM" }
      80 => if x.hour >= 12 { "pm" } else { "am" }
      82 => date_int(x.hour, 2, true) + ":" + date_int(x.minute, 2, true)
      115 =>
        if x.subsec {
          date_unix_millis(x.jd - DATE_UNIX_JD)
        } else {
          (x.jd / 1000L - DATE_UNIX_JD / 1000L).to_string()
        }
      83 => date_int(x.second.to_int(), 2, true)
      84 =>
        date_int(x.hour, 2, true) +
        ":" +
        date_int(x.minute, 2, true) +
        ":" +
        date_int(x.second.to_int(), 2, true)
      117 => {
        let d = x.days_after_sunday()
        (if d == 0 { 7 } else { d }).to_string()
      }
      119 => x.days_after_sunday().to_string()
      85 =>
        date_int(
          (x.days_after_jan01() - x.days_after_sunday() + 7) / 7,
          2,
          true,
        )
      86 => date_int(x.thursday().days_after_jan01() / 7 + 1, 2, true)
      87 =>
        date_int(
          (x.days_after_jan01() - x.days_after_monday() + 7) / 7,
          2,
          true,
        )
      89 => date_int(x.year, 4, true)
      37 => "%"
      _ => return Null
    }
    out.write_bytes(@utf8.encode(text))
    i += 1
  }
  Text(@utf8.decode_lossy(out.to_bytes()))
}

///|
fn datetime_arity(name : String, _count : Int32) -> Bool {
  ["date", "time", "datetime", "julianday", "unixepoch", "strftime"].contains(
    name,
  )
}

///|
fn datetime_call(
  name : String,
  values : Array[Value],
  clock : Int64?,
) -> Value raise SqlError {
  for value in values {
    if value is Blob(_) {
      ignore(checked_text_value(value))
    }
  }
  if name == "strftime" {
    if values.is_empty() || values[0] is Null {
      return Null
    }
    let format = date_text(values[0])
    return match date_value(values[1:].to_owned(), clock) {
      Some(x) => date_strftime(format, x)
      None => Null
    }
  }
  guard date_value(values, clock) is Some(x) else { return Null }
  match name {
    "julianday" => {
      x.compute_jd()
      Real(x.jd.to_double() / 86400000.0)
    }
    "unixepoch" => {
      x.compute_jd()
      if x.subsec {
        Real((x.jd - DATE_UNIX_JD).to_double() / 1000.0)
      } else {
        Integer(x.jd / 1000L - DATE_UNIX_JD / 1000L)
      }
    }
    "date" => {
      x.compute_ymd()
      Text(x.ymd_text())
    }
    "time" => {
      x.compute_hms()
      Text(x.hms_text())
    }
    _ => {
      x.compute_ymd_hms()
      Text(x.ymd_text() + " " + x.hms_text())
    }
  }
}

///|
/// One clock instant is supplied by the host before executing a statement.
pub fn database_set_clock(db : Database, milliseconds : String) -> String {
  try {
    let value = @string.parse_int64(milliseconds)
    db.store.triggers.clock = Some(value)
    "{}"
  } catch {
    e => public_error_json(e).stringify()
  }
}
