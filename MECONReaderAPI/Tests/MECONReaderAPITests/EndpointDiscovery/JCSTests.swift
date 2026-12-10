import Foundation
@testable import MECONReaderAPI
import Testing

/// RFC 8785 vectors: section 3.2.2.2 (sorting), section 3.2.4 (the worked example) and Appendix B (numbers).
@Suite(.timeLimit(.minutes(1))) struct JCSTests {
  private func parse(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
  }

  @Test func `the RFC worked example canonicalises to the RFC text`() {
    // The input of RFC 8785 section 3.2.4, with its numbers built as doubles (decoding refuses fractions) and its string as the RFC escapes it.
    let string = "\u{20AC}$\u{0F}\nA'B\"\\\\\"/"
    let input = JSONValue.object([
      "numbers": .array([.double(333_333_333.33333329), .double(1e30), .double(4.50), .double(2e-3), .double(0.000000000000000000000000001)]),
      "string": .string(string),
      "literals": .array([.null, .bool(true), .bool(false)]),
    ])
    let expected = "{\"literals\":[null,true,false],\"numbers\":[333333333.3333333,1e+30,4.5,0.002,1e-27],\"string\":\"\u{20AC}$\\u000f\\nA'B\\\"\\\\\\\\\\\"/\"}"
    expectEqual(JCS.canonicalize(input), expected)
    expectEqual(JSONValue.object(input.objectValue ?? [:]).canonicalString, expected)
  }

  @Test func `member names sort by UTF-16 code units, not by code point`() throws {
    // RFC 8785 section 3.2.3: U+20AC, CR, U+FB33, "1", U+1F600 (a surrogate pair), U+0080, U+00F6.
    let input = [
      "{\"\\u20ac\":\"Euro Sign\",\"\\r\":\"Carriage Return\",\"\\ufb33\":\"Hebrew Letter Dalet With Dagesh\",",
      "\"1\":\"One\",\"\\ud83d\\ude00\":\"Emoji: Grinning Face\",\"\\u0080\":\"Control\",\"\\u00f6\":\"Latin Small Letter O With Diaeresis\"}",
    ].joined()
    let value = try parse(input)
    guard case let .object(members) = value else { Issue.record("not an object"); return }
    let order = JCS.canonicalize(value)
    var positions: [(String, String.Index)] = []
    for key in members.keys {
      var quoted = ""
      JCS.appendQuoted(key, to: &quoted)
      try positions.append((key, #require(order.range(of: quoted + ":")?.lowerBound)))
    }
    let sorted = positions.sorted { $0.1 < $1.1 }.map(\.0)
    expectEqual(sorted, ["\r", "1", "\u{80}", "\u{F6}", "\u{20AC}", "\u{1F600}", "\u{FB33}"])
    // A code-point sort would put the emoji (U+1F600) after U+FB33; UTF-16 puts its surrogate D83D before it.
    try expectTrue(#require(sorted.firstIndex(of: "\u{1F600}")) < #require(sorted.firstIndex(of: "\u{FB33}")))
  }

  @Test func `strings escape only what the RFC requires`() {
    let s = "a\u{08}\u{09}\u{0A}\u{0C}\u{0D}\u{1F}\u{7F}\u{2028}\"\\/é"
    expectEqual(JCS.canonicalize(.string(s)), "\"a\\b\\t\\n\\f\\r\\u001f\u{7F}\u{2028}\\\"\\\\/é\"")
  }

  @Test func `no whitespace anywhere and nested members sort too`() throws {
    let v = try parse("{ \"b\" : [ 1 , { \"z\" : 1 , \"a\" : 2 } ] , \"a\" : { } }")
    expectEqual(JCS.canonicalize(v), "{\"a\":{},\"b\":[1,{\"a\":2,\"z\":1}]}")
  }

  /// Appendix B, as bit patterns. The NaN row is not a JSON number and has no text.
  @Test(arguments: [
    (UInt64(0x0000_0000_0000_0000), "0"),
    (0x8000_0000_0000_0000, "0"),
    (0x0000_0000_0000_0001, "5e-324"),
    (0x8000_0000_0000_0001, "-5e-324"),
    (0x7FEF_FFFF_FFFF_FFFF, "1.7976931348623157e+308"),
    (0x4340_0000_0000_0000, "9007199254740992"),
    (0xC340_0000_0000_0000, "-9007199254740992"),
    (0x4430_0000_0000_0000, "295147905179352830000"),
    (0x44B5_2D02_C7E1_4AF5, "9.999999999999997e+22"),
    (0x44B5_2D02_C7E1_4AF6, "1e+23"),
    (0x44B5_2D02_C7E1_4AF7, "1.0000000000000001e+23"),
    (0x444B_1AE4_D6E2_EF4E, "999999999999999700000"),
    (0x444B_1AE4_D6E2_EF4F, "999999999999999900000"),
    (0x444B_1AE4_D6E2_EF50, "1e+21"),
    (0x3EB0_C6F7_A0B5_ED8C, "9.999999999999997e-7"),
    (0x3EB0_C6F7_A0B5_ED8D, "0.000001"),
    (0x41B3_DE43_5555_5553, "333333333.3333332"),
    (0x41B3_DE43_5555_5554, "333333333.33333325"),
    (0x41B3_DE43_5555_5555, "333333333.3333333"),
    (0x41B3_DE43_5555_5556, "333333333.3333334"),
    (0x41B3_DE43_5555_5557, "333333333.33333343"),
    (0xBECB_F647_612F_3696, "-0.0000033333333333333333"),
    (0x4314_3FF3_C1CB_0959, "1424953923781206.2"),
  ]) func `Appendix B numbers`(bits: UInt64, text: String) {
    expectEqual(JCS.number(Double(bitPattern: bits)), text)
    expectEqual(JCS.canonicalize(.double(Double(bitPattern: bits))), text)
  }

  @Test func `non-finite numbers have no text`() {
    expectNil(JCS.number(.nan))
    expectNil(JCS.number(.infinity))
  }

  @Test func `integers print without a fraction or exponent`() {
    expectEqual(JCS.canonicalize(.int(1_700_000_000)), "1700000000")
    expectEqual(JCS.canonicalize(.int(-7)), "-7")
    expectEqual(JCS.canonicalize(.int(0)), "0")
  }
}
