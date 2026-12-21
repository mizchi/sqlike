///|
/// Unpaired surrogates take the same `@utf8.encode` as before, which aborts on
/// wasm-gc, so only valid strings are compared here.
test "text_compare orders strings as their UTF-8 bytes" {
  let texts = [
    "", "a", "b", "ab", "a\u{0}", "\u{0}", "\u{0}b", "A", "é", "e\u{301}", "日本",
    "日", "\u{7FF}", "\u{800}", "\u{D7FF}", "\u{E000}", "\u{FFFF}", "\u{10000}",
    "\u{10FFFF}", "\u{1F600}", "\u{1F601}", "a\u{1F600}", "a\u{1F600}b", "a\u{FFFF}",
    "a\u{E000}b", "\u{FFFF}\u{10000}", "\u{10000}\u{FFFF}", "x ", "x",
  ]
  let sign = (n : Int32) => if n < 0 { -1 } else if n > 0 { 1 } else { 0 }
  for a in texts {
    for b in texts {
      assert_eq(
        sign(text_compare(a, b)),
        sign(bytes_compare(@utf8.encode(a), @utf8.encode(b))),
      )
    }
  }
}
