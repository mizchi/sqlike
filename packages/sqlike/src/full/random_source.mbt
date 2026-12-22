///|
/// SQLite's PRNG (`random.c`): a ChaCha20 keystream keyed once from 44 bytes
/// of host entropy, each 64-byte block read from its end. One per runtime
/// instance, shared by its connections and their copies, and never rolled
/// back, copied or serialized, like `sqlite3Prng`. The engine has no entropy
/// of its own: random() fails until the host seeds it.
priv struct RandomSource {
  state : FixedArray[UInt32]
  out : FixedArray[Byte]
  mut available : Int32
  mut seeded : Bool
}

///|
let random_source : RandomSource = {
  state: FixedArray::make(16, 0U),
  out: FixedArray::make(64, b'\x00'),
  available: 0,
  seeded: false,
}

///|
/// Keys the generator from 44 bytes as hex: `sqlite3_randomness` copies them
/// over state words 4–14, moves word 12 to 15 and starts the block counter at
/// 0. A later seed replaces the key and drops the unread output.
fn random_seed(hex : String) -> Unit raise SqlError {
  let text = hex.to_array()
  guard text.length() == 88 else { fail("random seed must be 44 bytes of hex") }
  fn digit(c : Char) -> UInt32 raise SqlError {
    let code = c.to_int()
    if code >= 48 && code <= 57 {
      (code - 48).reinterpret_as_uint()
    } else if code >= 97 && code <= 102 {
      (code - 87).reinterpret_as_uint()
    } else if code >= 65 && code <= 70 {
      (code - 55).reinterpret_as_uint()
    } else {
      fail("random seed must be 44 bytes of hex")
    }
  }

  let words = FixedArray::make(11, 0U)
  for i = 0; i < 44; i = i + 1 {
    let byte = (digit(text[i * 2]) << 4) | digit(text[i * 2 + 1])
    words[i / 4] = words[i / 4] | (byte << (8 * (i % 4)))
  }
  let s = random_source.state
  s[0] = 0x61707865U
  s[1] = 0x3320646eU
  s[2] = 0x79622d32U
  s[3] = 0x6b206574U
  for i = 0; i < 11; i = i + 1 {
    s[4 + i] = words[i]
  }
  s[15] = s[12]
  s[12] = 0U
  random_source.available = 0
  random_source.seeded = true
}

///|
/// One ChaCha20 block of `random_source.state` into `random_source.out`.
fn random_block() -> Unit {
  let input = random_source.state
  let x = FixedArray::makei(16, i => input[i])
  fn quarter(a : Int32, b : Int32, c : Int32, d : Int32) {
    x[a] = x[a] + x[b]
    x[d] = x[d] ^ x[a]
    x[d] = (x[d] << 16) | (x[d] >> 16)
    x[c] = x[c] + x[d]
    x[b] = x[b] ^ x[c]
    x[b] = (x[b] << 12) | (x[b] >> 20)
    x[a] = x[a] + x[b]
    x[d] = x[d] ^ x[a]
    x[d] = (x[d] << 8) | (x[d] >> 24)
    x[c] = x[c] + x[d]
    x[b] = x[b] ^ x[c]
    x[b] = (x[b] << 7) | (x[b] >> 25)
  }

  for round = 0; round < 10; round = round + 1 {
    quarter(0, 4, 8, 12)
    quarter(1, 5, 9, 13)
    quarter(2, 6, 10, 14)
    quarter(3, 7, 11, 15)
    quarter(0, 5, 10, 15)
    quarter(1, 6, 11, 12)
    quarter(2, 7, 8, 13)
    quarter(3, 4, 9, 14)
  }
  for i = 0; i < 16; i = i + 1 {
    let word = x[i] + input[i]
    for j = 0; j < 4; j = j + 1 {
      random_source.out[i * 4 + j] = ((word >> (8 * j)) & 0xffU).to_byte()
    }
  }
}

///|
/// `sqlite3_randomness`: the unread end of the current block first, then new
/// blocks. The 32-bit block counter carries into word 13 instead of repeating.
fn random_bytes(count : Int32) -> FixedArray[Byte] raise SqlError {
  guard random_source.seeded else {
    fail("unsupported SQL: random() needs a random seed from the host")
  }
  let result = FixedArray::make(count, b'\x00')
  let mut written = 0
  let mut needed = count
  while true {
    let available = random_source.available
    if needed <= available {
      for i = 0; i < needed; i = i + 1 {
        result[written + i] = random_source.out[available - needed + i]
      }
      random_source.available = available - needed
      break
    }
    for i = 0; i < available; i = i + 1 {
      result[written + i] = random_source.out[i]
    }
    written += available
    needed -= available
    let s = random_source.state
    s[12] = s[12] + 1U
    if s[12] == 0U {
      s[13] = s[13] + 1U
    }
    random_block()
    random_source.available = 64
  }
  result
}

///|
/// `randomFunc`: a negative value has its sign bit masked off and is negated,
/// so random() never returns -9223372036854775808 and abs() cannot overflow.
fn random_integer() -> Int64 raise SqlError {
  let bytes = random_bytes(8)
  let mut r = 0UL
  for i = 7; i >= 0; i = i - 1 {
    r = (r << 8) | bytes[i].to_uint64()
  }
  let value = r.reinterpret_as_int64()
  if value < 0L {
    -(value & 0x7fffffffffffffffL)
  } else {
    value
  }
}

///|
/// `randomBlob`: sqlite3_value_int64 of the argument, at least 1 byte.
/// SQLite's default length limit is 1e9 bytes; SQLike stops at 64 MiB.
fn random_blob(value : Value) -> Value raise SqlError {
  let n = integer_value(value)
  guard n <= 1000000000L else { fail("string or blob too big") }
  guard n <= 67108864L else {
    fail("unsupported SQL: randomblob() larger than 64 MiB")
  }
  let bytes = random_bytes(if n < 1L { 1 } else { n.to_int() })
  Blob(Bytes::from_fixedarray(bytes))
}

///|
/// Hosts key the random() source of this runtime instance with 44 bytes of
/// entropy as hex (88 digits), before the first statement that needs it. A
/// runtime built without the random group has no source and ignores the key.
pub fn database_seed_random(seed : String) -> String {
  guard CAP_FUNCTION_RANDOM else { return "{}" }
  try {
    random_seed(seed)
    "{}"
  } catch {
    e => public_error_json(e).stringify()
  }
}

///|
/// `database_seed_random` for AOT hosts.
pub fn aot_seed_random(seed : String) -> String {
  database_seed_random(seed)
}

///|
/// `database_seed_random` for defined-catalog hosts.
pub fn defined_seed_random(seed : String) -> String {
  database_seed_random(seed)
}
