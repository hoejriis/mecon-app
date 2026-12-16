import Foundation
@testable import MeshCore
import Testing

@Suite("DataExtensions")
struct DataExtensionsTests {
  @Test(arguments: ["x", "1", "001122334455x", "001122334455a"])
  func `hex rejects odd length input`(hex: String) {
    #expect(Data(hexString: hex) == nil)
    let error = #expect(throws: DestinationError.self) {
      try Destination.hexString(hex).publicKey()
    }
    guard case let .invalidHexString(value)? = error else {
      Issue.record("Expected invalidHexString")
      return
    }
    #expect(value == hex)
  }

  @Test(arguments: [("", Data()), ("00aAFF", Data([0, 0xAA, 0xFF]))])
  func `hex preserves even length input`(hex: String, expected: Data) {
    #expect(Data(hexString: hex) == expected)
  }

  @Test(arguments: [
    (Data([0x01, 0x02, 0x03]), 6, Data([0x01, 0x02, 0x03, 0x00, 0x00, 0x00])),
    (Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06]), 3, Data([0x01, 0x02, 0x03])),
    (Data([0x01, 0x02, 0x03]), 3, Data([0x01, 0x02, 0x03])),
    (Data([0x01, 0x02, 0x03]), -1, Data()),
  ])
  func `paddedOrTruncated handles pad, truncate, exact, and negative lengths`(
    input: Data,
    length: Int,
    expected: Data
  ) {
    #expect(input.paddedOrTruncated(to: length) == expected)
  }

  @Test(arguments: [
    ("Hi", 6, Data([0x48, 0x69, 0x00, 0x00, 0x00, 0x00])),
    ("Hello World", 5, Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])),
    ("你好世界", 8, Data("你好".utf8) + Data([0x00, 0x00])),
    ("😀🎉", 6, Data("😀".utf8) + Data([0x00, 0x00])),
  ])
  func `utf8PaddedOrTruncated pads, truncates, and preserves multibyte boundaries`(
    input: String,
    length: Int,
    expected: Data
  ) {
    #expect(input.utf8PaddedOrTruncated(to: length) == expected)
  }

  @Test
  func `appendLittleEndian UInt32 and Int32`() {
    var unsigned = Data()
    unsigned.appendLittleEndian(UInt32(0x1234_5678))
    #expect(unsigned == Data([0x78, 0x56, 0x34, 0x12]))

    var signed = Data()
    signed.appendLittleEndian(Int32(-1))
    #expect(signed == Data([0xFF, 0xFF, 0xFF, 0xFF]))
  }

  @Test(arguments: [
    ("Hello", 10, "Hello"),
    ("Hello", 3, "Hel"),
    ("你好世界", 7, "你好"),
    ("😀🎉🔥", 5, "😀"),
    ("你好", 6, "你好"),
    ("", 10, ""),
    ("Hello", 0, ""),
    ("Hello", -1, ""),
    ("Hi你", 4, "Hi"),
  ])
  func `utf8Prefix respects byte budgets and UTF-8 boundaries`(
    input: String,
    maxBytes: Int,
    expected: String
  ) {
    let result = input.utf8Prefix(maxBytes: maxBytes)
    #expect(result == expected)
    #expect(result.utf8.count <= max(0, maxBytes))
  }
}
