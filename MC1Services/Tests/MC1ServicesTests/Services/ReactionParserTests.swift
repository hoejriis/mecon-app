import Foundation
@testable import MC1Services
import Testing

@Suite("ReactionParser Tests")
struct ReactionParserTests {
  // MARK: - Valid Format Tests

  @Test
  func `Parses simple reaction with thumbs up`() {
    let text = "@[AlphaNode]👍\n7f3a9c12"
    let result = ReactionParser.parse(text)

    #expect(result != nil)
    #expect(result?.emoji == "👍")
    #expect(result?.targetSender == "AlphaNode")
    #expect(result?.messageHash == "7f3a9c12")
  }

  @Test(arguments: [
    ("ABCDEF12", "abcdef12"),
    ("AbCdEf12", "abcdef12"),
    ("OOOOOOOO", "00000000"),
    ("iiiiiiii", "11111111"),
    ("LLLLLLLL", "11111111")
  ])
  func `Normalizes Crockford Base32 case and ambiguous characters`(rawHash: String, expected: String) {
    let result = ReactionParser.parse("@[Node]👍\n\(rawHash)")

    #expect(result?.messageHash == expected)
  }

  @Test
  func `Parses emoji-first reaction with thumbs up`() {
    let text = "👍@[AlphaNode]\n7f3a9c12"
    let result = ReactionParser.parse(text)

    #expect(result != nil)
    #expect(result?.emoji == "👍")
    #expect(result?.targetSender == "AlphaNode")
    #expect(result?.messageHash == "7f3a9c12")
  }

  // MARK: - Crockford Base32 Identifier Tests

  @Test
  func `Generates deterministic 8-character Crockford Base32 identifier sensitive to text and timestamp`() {
    let hash1 = ReactionParser.generateMessageHash(text: "Hello", timestamp: 1_704_067_200)
    let hash2 = ReactionParser.generateMessageHash(text: "Hello", timestamp: 1_704_067_200)
    let validChars = CharacterSet(charactersIn: "0123456789abcdefghjkmnpqrstvwxyz")

    #expect(hash1.count == 8)
    #expect(hash1.unicodeScalars.allSatisfy { validChars.contains($0) })
    #expect(hash1 == hash2)
    #expect(ReactionParser.generateMessageHash(text: "World", timestamp: 1_704_067_200) != hash1)
    #expect(ReactionParser.generateMessageHash(text: "Hello", timestamp: 1_704_067_201) != hash1)
  }

  // MARK: - Edge Cases

  @Test
  func `Parses sender name containing colon`() {
    let text = "@[Node:Alpha]👍\na1b2c3d4"
    let result = ReactionParser.parse(text)

    #expect(result != nil)
    #expect(result?.targetSender == "Node:Alpha")
  }

  // MARK: - Invalid Format Tests

  @Test(arguments: [
    "Just a normal message",
    "@[Node]👍",
    "👍 [Node]\na1b2c3d4",
    "👍@Node\na1b2c3d4",
    "@[Node]👍\nabc",
    "@[Node]👍\nuuuuuuuu",
    "@[]👍\na1b2c3d4",
    "@[Node]\na1b2c3d4",
    "@[Alice]🎉 on my way\npassword",
    "🎉 on my way@[Alice]\npassword",
    "A@[Node]\na1b2c3d4"
  ])
  func `Returns nil for invalid channel reaction formats`(text: String) {
    #expect(ReactionParser.parse(text) == nil)
  }

  @Test
  func `Parses mention-plus-single-emoji with Crockford last line as a reaction`() {
    let text = "@[Alice]👍\nreceived"
    let result = ReactionParser.parse(text)
    #expect(result?.emoji == "👍")
    #expect(result?.targetSender == "Alice")
    #expect(result?.messageHash == "rece1ved")
  }

  // MARK: - ZWJ Emoji Tests

  @Test(arguments: ["👍🏽", "👨‍👩‍👧", "🇺🇸"])
  func `Parses reaction with multi-scalar emoji`(emoji: String) {
    let result = ReactionParser.parse("@[Node]\(emoji)\na1b2c3d4")

    #expect(result?.emoji == emoji)
  }

  // MARK: - Summary Cache Tests

  @Test
  func `Builds summary from reactions`() {
    let reactions = [
      ("👍", 3),
      ("❤️", 2),
      ("😂", 1)
    ]
    let summary = ReactionParser.buildSummary(from: reactions)
    #expect(summary == "👍:3,❤️:2,😂:1")
  }

  @Test
  func `Parses summary string`() {
    let summary = "👍:3,❤️:2,😂:1"
    let parsed = ReactionParser.parseSummary(summary)

    #expect(parsed.count == 3)
    #expect(parsed[0] == ("👍", 3))
    #expect(parsed[1] == ("❤️", 2))
    #expect(parsed[2] == ("😂", 1))
  }

  @Test
  func `Parses empty summary`() {
    let parsed = ReactionParser.parseSummary(nil)
    #expect(parsed.isEmpty)
  }

  @Test
  func `Sorts summary by count descending`() {
    let reactions = [
      ("😂", 1),
      ("👍", 5),
      ("❤️", 3)
    ]
    let summary = ReactionParser.buildSummary(from: reactions)
    #expect(summary == "👍:5,❤️:3,😂:1")
  }

  // MARK: - DM Reaction Format Tests

  @Test
  func `Parses DM reaction format without sender`() {
    let text = "👍\n7f3a9c12"
    let result = ReactionParser.parseDM(text)

    #expect(result != nil)
    #expect(result?.emoji == "👍")
    #expect(result?.messageHash == "7f3a9c12")
  }

  @Test(arguments: [
    "👍",
    "@[Node]👍\nabcd1234",
    "👍\nuuuuuuuu",
    "A\na1b2c3d4",
    "🎉 on my way\npassword"
  ])
  func `DM parser rejects invalid formats`(text: String) {
    #expect(ReactionParser.parseDM(text) == nil)
  }

  @Test
  func `Builds DM reaction text correctly`() {
    let text = ReactionParser.buildDMReactionText(
      emoji: "👍",
      targetText: "Hello world",
      targetTimestamp: 1_704_067_200
    )
    #expect(text.hasPrefix("👍\n"))
    #expect(text.count == 10)
    #expect(!text.contains("@["))
  }

  @Test
  func `Parses DM reaction with uppercase hash and normalizes to lowercase`() {
    let text = "👍\nABCDEF12"
    let result = ReactionParser.parseDM(text)

    #expect(result != nil)
    #expect(result?.messageHash == "abcdef12")
  }

  @Test
  func `DM parser handles skin tone modifier emoji`() {
    let text = "👍🏽\na1b2c3d4"
    let result = ReactionParser.parseDM(text)

    #expect(result != nil)
    #expect(result?.emoji == "👍🏽")
  }

  @Test
  func `DM round-trip: build then parse produces same emoji and hash`() {
    let originalEmoji = "👍"
    let targetText = "Hello world"
    let timestamp: UInt32 = 1_704_067_200

    let text = ReactionParser.buildDMReactionText(
      emoji: originalEmoji,
      targetText: targetText,
      targetTimestamp: timestamp
    )

    let parsed = ReactionParser.parseDM(text)
    #expect(parsed != nil)
    #expect(parsed?.emoji == originalEmoji)

    let expectedHash = ReactionParser.generateMessageHash(text: targetText, timestamp: timestamp)
    #expect(parsed?.messageHash == expectedHash)
  }

  @Test
  func `Untimed hash ignores the timestamp and differs from the timed im4 hash`() throws {
    let payload = Data([0x14, 0, 0, 0, 0])
    let sender = "Ada"
    let text = try MCOImageCodec.text(fromAppPayload: payload)
    let data = try MCOImageTransport.dataField(text: text, senderName: sender)
    let first = ReactionParser.generateUntimedHash(data)
    let second = ReactionParser.generateUntimedHash(data)
    #expect(first == second)
    let im4 = try MCOImageCodec.text(fromAppPayload: payload)
    let timed = ReactionParser.generateMessageHash(text: im4, timestamp: 1_700_000_000)
    let later = ReactionParser.generateMessageHash(text: im4, timestamp: 1_700_000_100)
    #expect(first != timed)
    #expect(timed != later)

    var changed = payload
    changed[1] = changed[1] &+ 1
    let changedText = try MCOImageCodec.text(fromAppPayload: changed)
    let changedData = try MCOImageTransport.dataField(text: changedText, senderName: sender)
    #expect(ReactionParser.generateUntimedHash(changedData) != first)
  }

  @Test
  func `V3 receive fixture hashes the original data field and not the transmit upgrade`() throws {
    let payload = try #require(Data(base64Encoded: "E3oBjQBCvgE="))
    let sender = "Peer:名"
    let stored = try MCOImageCodec.text(fromAppPayload: payload)
    let packet = try MCOImageTransport.dataField(text: stored, senderName: sender)
    let manual = Data([UInt8(sender.utf8.count)]) + Data(sender.utf8) + payload
    #expect(packet == manual)
    let hash = ReactionParser.generateUntimedHash(packet)
    let encoded = try MCOImageTransport.encode(text: stored, senderName: sender)
    #expect(ReactionParser.generateUntimedHash(encoded) != hash)
  }
}
