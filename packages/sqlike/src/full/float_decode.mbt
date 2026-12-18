///|
/// SQLite 3.53.4 / 3.54.1 floating-point decoder used by printf conversions.
/// This is a direct integer-arithmetic port of sqlite3FpDecode,
/// sqlite3Fp2Convert10, sqlite3Fp10Convert2 and powerOfTen in util.c; the two
/// pinned versions share the algorithm and constant tables.
let fp_base : FixedArray[UInt64] = [
  0x8000000000000000UL, 0xa000000000000000UL, 0xc800000000000000UL, 0xfa00000000000000UL,
  0x9c40000000000000UL, 0xc350000000000000UL, 0xf424000000000000UL, 0x9896800000000000UL,
  0xbebc200000000000UL, 0xee6b280000000000UL, 0x9502f90000000000UL, 0xba43b74000000000UL,
  0xe8d4a51000000000UL, 0x9184e72a00000000UL, 0xb5e620f480000000UL, 0xe35fa931a0000000UL,
  0x8e1bc9bf04000000UL, 0xb1a2bc2ec5000000UL, 0xde0b6b3a76400000UL, 0x8ac7230489e80000UL,
  0xad78ebc5ac620000UL, 0xd8d726b7177a8000UL, 0x878678326eac9000UL, 0xa968163f0a57b400UL,
  0xd3c21bcecceda100UL, 0x84595161401484a0UL, 0xa56fa5b99019a5c8UL,
]

///|
let fp_scale : FixedArray[UInt64] = [
  0x8049a4ac0c5811aeUL, 0xcf42894a5dce35eaUL, 0xa76c582338ed2621UL, 0x873e4f75e2224e68UL,
  0xda7f5bf590966848UL, 0xb080392cc4349decUL, 0x8e938662882af53eUL, 0xe65829b3046b0afaUL,
  0xba121a4650e4ddebUL, 0x964e858c91ba2655UL, 0xf2d56790ab41c2a2UL, 0xc428d05aa4751e4cUL,
  0x9e74d1b791e07e48UL, 0xccccccccccccccccUL, 0xcecb8f27f4200f3aUL, 0xa70c3c40a64e6c51UL,
  0x86f0ac99b4e8dafdUL, 0xda01ee641a708de9UL, 0xb01ae745b101e9e4UL, 0x8e41ade9fbebc27dUL,
  0xe5d3ef282a242e81UL, 0xb9a74a0637ce2ee1UL, 0x95f83d0a1fb69cd9UL, 0xf24a01a73cf2dccfUL,
  0xc3b8358109e84f07UL, 0x9e19db92b4e31ba9UL,
]

///|
let fp_scale_lo : FixedArray[UInt32] = [
  0x205b896dU, 0x52064cadU, 0xaf2af2b8U, 0x5a7744a7U, 0xaf39a475U, 0xbd8d794eU, 0x547eb47bU,
  0x0cb4a5a3U, 0x92f34d62U, 0x3a6a07f9U, 0xfae27299U, 0xaa97e14cU, 0x775ea265U, 0xccccccccU,
  0x00000000U, 0x999090b6U, 0x69a028bbU, 0xe80e6f48U, 0x5ec05dd0U, 0x14588f14U, 0x8f1668c9U,
  0x6d953e2cU, 0x4abdaf10U, 0xbc633b39U, 0x0a862f81U, 0x6c07a2c2U,
]

///|
/// High and low 64 bits of a 64x64-bit product.
fn fp_multiply128(a : UInt64, b : UInt64) -> (UInt64, UInt64) {
  let mask = 0xffffffffUL
  let a0 = a & mask
  let a1 = a >> 32
  let b0 = b & mask
  let b1 = b >> 32
  let a0b0 = a0 * b0
  let a1b1 = a1 * b1
  let a0b1 = a0 * b1
  let a1b0 = a1 * b0
  let t = (a0b0 >> 32) + (a0b1 & mask) + (a1b0 & mask)
  (a1b1 + (a0b1 >> 32) + (a1b0 >> 32) + (t >> 32), (a0b0 & mask) | (t << 32))
}

///|
/// Upper 64 bits and the next 32 bits of the 160-bit product (a<<32|lo)*b.
fn fp_multiply160(a : UInt64, lo : UInt32, b : UInt64) -> (UInt64, UInt32) {
  let mask = 0xffffffffUL
  let x2 = a >> 32
  let x1 = a & mask
  let x0 = lo.to_uint64()
  let y1 = b >> 32
  let y0 = b & mask
  let x2y1 = x2 * y1
  let r4 = x2y1 >> 32
  let x2y0 = x2 * y0
  let x1y1 = x1 * y1
  let r3 = (x2y1 & mask) + (x2y0 >> 32) + (x1y1 >> 32)
  let x1y0 = x1 * y0
  let x0y1 = x0 * y1
  let r2 = (x2y0 & mask) + (x1y1 & mask) + (x1y0 >> 32) + (x0y1 >> 32)
  let x0y0 = x0 * y0
  let r1 = (x1y0 & mask) + (x0y1 & mask) + (x0y0 >> 32)
  let r2 = r2 + (r1 >> 32)
  let r3 = r3 + (r2 >> 32)
  ((r4 << 32) + r3, (r2 & mask).to_uint())
}

///|
/// Most significant 64 bits of 10^p and the following 32 bits, -348 <= p <= 347.
fn fp_power_of_ten(p : Int32) -> (UInt64, UInt32) {
  let mut g = 0
  let mut n = 0
  if p < 0 {
    if p == -1 {
      return (fp_scale[13], fp_scale_lo[13])
    }
    g = p / 27
    n = p % 27
    if n != 0 {
      g -= 1
      n += 27
    }
  } else if p < 27 {
    return (fp_base[p], 0U)
  } else {
    g = p / 27
    n = p % 27
  }
  let s = fp_scale[g + 13]
  if n == 0 {
    return (s, fp_scale_lo[g + 13])
  }
  let (x, lo) = fp_multiply160(s, fp_scale_lo[g + 13], fp_base[n])
  if (x & 0x8000000000000000UL) == 0UL {
    ((x << 1) | ((lo >> 31) & 1U).to_uint64(), (lo << 1) | 1U)
  } else {
    (x, lo)
  }
}

///|
fn fp_pwr10to2(p : Int32) -> Int32 {
  (p * 108853) >> 15
}

///|
fn fp_pwr2to10(p : Int32) -> Int32 {
  (p * 78913) >> 18
}

///|
/// m*2^e ~= d*10^p with at least n significant decimal digits in d.
fn fp_to_decimal(m : UInt64, e : Int32, n : Int32) -> (UInt64, Int32) {
  let p = n - 1 - fp_pwr2to10(e + 63)
  let (h, _) = fp_multiply128(m, fp_power_of_ten(p).0)
  if n == 18 {
    let h = h >> -(e + fp_pwr10to2(p) + 2)
    ((h + ((h << 1) & 2UL)) >> 1, -p)
  } else {
    (h >> -(e + fp_pwr10to2(p) + 1), -p)
  }
}

///|
/// Closest IEEE754 double to d*10^p, as sqlite3Fp10Convert2.
fn fp_to_binary(d : UInt64, p : Int32) -> Double {
  if p < -348 {
    return 0.0
  }
  if p > 347 {
    return 0x7ff0000000000000UL.reinterpret_as_double()
  }
  let b = 64 - d.clz()
  let lp = fp_pwr10to2(p)
  let mut e = 53 - b - lp
  if e > 1074 {
    if e >= 1130 {
      return 0.0
    }
    e = 1074
  }
  let s = -(e - (64 - b) + lp + 3)
  let (power_hi, power_lo) = fp_power_of_ten(p)
  let (power_hi, power_lo) = if power_lo != 0U {
    (power_hi + 1UL, power_lo.lnot())
  } else {
    (power_hi, power_lo)
  }
  let x = d << (64 - b)
  let (hi, lo) = fp_multiply128(x, power_hi)
  let mid1 = (lo >> 32).to_uint()
  let mut sticky = 1UL
  let mut hi = hi
  if (hi & ((1UL << s) - 1UL)) == 0UL {
    let mid2 = (fp_multiply128(x, power_lo.to_uint64() << 32).0 >> 32).to_uint()
    sticky = if mid1 - mid2 > 1U { 1UL } else { 0UL }
    if mid1 < mid2 {
      hi -= 1UL
    }
  }
  let mut u = (hi >> s) | sticky
  if u >= (1UL << 55) - 2UL {
    u = (u >> 1) | (u & 1UL)
    e -= 1
  }
  let mut m = (u + 1UL + ((u >> 2) & 1UL)) >> 2
  if e <= -972 {
    return 0x7ff0000000000000UL.reinterpret_as_double()
  }
  if (m & (1UL << 52)) != 0UL {
    m = (m & (1UL << 52).lnot()) | ((1075 - e).to_uint64() << 52)
  }
  m.reinterpret_as_double()
}

///|
/// Result of sqlite3FpDecode. special is 1 for infinity and 2 for NaN.
priv struct FpDecoded {
  negative : Bool
  special : Int32
  digits : Array[Int32]
  point : Int32
}

///|
/// Decimal digits of |value|, rounded as sqlite3FpDecode(value, round, limit).
/// round <= 0 keeps -round digits after the decimal point; round > 0 keeps that
/// many significant digits. At most limit significant digits are kept.
fn fp_decode(value : Double, round : Int32, limit : Int32) -> FpDecoded {
  let negative = value < 0.0
  let r = value.abs()
  if value == 0.0 {
    return { negative: false, special: 0, digits: [0], point: 1, }
  }
  let bits = r.reinterpret_as_uint64()
  let exponent = ((bits >> 52) & 0x7ffUL).to_int()
  if exponent == 0x7ff {
    let special = if bits == 0x7ff0000000000000UL { 1 } else { 2 }
    return { negative, special, digits: [], point: 0, }
  }
  let mut mantissa = bits & 0x000fffffffffffffUL
  let mut binary = 0
  if exponent == 0 {
    let shift = mantissa.clz()
    mantissa = mantissa << shift
    binary = -1074 - shift
  } else {
    mantissa = (mantissa << 11) | 0x8000000000000000UL
    binary = exponent - 1086
  }
  let (decimal, scale) = fp_to_decimal(
    mantissa,
    binary,
    if round <= 0 || round >= 18 {
      18
    } else {
      round + 1
    },
  )
  let digits = decimal.to_string().iter().map(c => c.to_int() - 48).to_array()
  let mut n = digits.length()
  let mut point = n + scale
  let mut round = round
  if round <= 0 {
    round = point - round
    if round == 0 && digits[0] >= 5 {
      round = 1
      digits.insert(0, 0)
      n += 1
      point += 1
    }
  }
  if round > 0 && (round < n || n > limit) {
    if round > limit {
      round = limit
    }
    if round == 17 {
      // "%!.17g" style precision: shorten when fewer digits round-trip.
      if digits[15] == 9 && digits[14] == 9 {
        let mut count = 14
        while count > 0 && digits[count - 1] == 9 {
          count -= 1
        }
        let mut shortened = 1UL
        if count > 0 {
          shortened = 0UL
          for k in 0..<count {
            shortened = shortened * 10UL + digits[k].to_uint64()
          }
          shortened += 1UL
        }
        if r == fp_to_binary(shortened, scale + n - count) {
          round = count + 1
        }
      } else if point >= n ||
        (digits[15] == 0 && digits[14] == 0 && digits[13] == 0) {
        let mut count = 13
        while digits[count - 1] == 0 {
          count -= 1
        }
        let mut shortened = 0UL
        for k in 0..<count {
          shortened = shortened * 10UL + digits[k].to_uint64()
        }
        if r == fp_to_binary(shortened, scale + n - count) {
          round = count + 1
        }
      }
    }
    let carry = digits[round] >= 5
    digits.truncate(round)
    n = round
    if carry {
      let mut j = round - 1
      while true {
        digits[j] += 1
        if digits[j] <= 9 {
          break
        }
        digits[j] = 0
        if j == 0 {
          digits.insert(0, 1)
          n += 1
          point += 1
          break
        }
        j -= 1
      }
    }
  }
  while digits[n - 1] == 0 {
    n -= 1
  }
  digits.truncate(n)
  { negative, special: 0, digits, point, }
}
