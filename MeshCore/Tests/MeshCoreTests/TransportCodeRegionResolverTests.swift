import CryptoKit
import Foundation
@testable import MeshCore
import Testing

@Suite("TransportCodeRegionResolver")
struct TransportCodeRegionResolverTests {
  private let groupTextPayloadBits: UInt8 = 5
  private let samplePayload = Data([0x42, 0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03])

  // MARK: - Scope key derivation

  @Test
  func `Scope key is SHA-256 of #-prefixed name truncated to 16 bytes`() throws {
    let key = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "Germany"))
    let expected = Data(SHA256.hash(data: Data("#Germany".utf8)).prefix(16))
    #expect(key == expected)
    #expect(key.count == 16)
  }

  @Test
  func `Names with and without # produce identical scope keys`() throws {
    let a = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "Germany"))
    let b = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "#Germany"))
    #expect(a == b)
  }

  @Test
  func `Whitespace around region name is trimmed before normalization`() throws {
    let trimmed = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "  Germany  "))
    let direct = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "Germany"))
    #expect(trimmed == direct)
  }

  @Test
  func `Dollar-prefixed (private) region returns nil scope key`() {
    #expect(TransportCodeRegionResolver.deriveScopeKey(regionName: "$secret") == nil)
    #expect(TransportCodeRegionResolver.deriveScopeKey(regionName: "$") == nil)
  }

  @Test
  func `Empty or whitespace-only region name returns nil`() {
    #expect(TransportCodeRegionResolver.deriveScopeKey(regionName: "") == nil)
    #expect(TransportCodeRegionResolver.deriveScopeKey(regionName: "   ") == nil)
    #expect(TransportCodeRegionResolver.deriveScopeKey(regionName: "\t\n") == nil)
  }

  // MARK: - Reserved-boundary rewrites

  @Test
  func `isUnscoped is true only for a leading zero UInt16`() {
    #expect(TransportCodeRegionResolver.isUnscoped(Data([0x00, 0x00, 0x12, 0x34])))
    #expect(!TransportCodeRegionResolver.isUnscoped(Data([0x01, 0x00, 0x12, 0x34])))
    #expect(!TransportCodeRegionResolver.isUnscoped(Data([0x00])))
    #expect(!TransportCodeRegionResolver.isUnscoped(Data()))
  }

  @Test(arguments: [
    (UInt16(0), UInt16(1)),
    (UInt16(0xFFFF), UInt16(0xFFFE)),
    (UInt16(1), UInt16(1)),
    (UInt16(0xFFFE), UInt16(0xFFFE)),
    (UInt16(0x1234), UInt16(0x1234)),
    (UInt16(0x8000), UInt16(0x8000)),
  ])
  func `rewriteReservedCode remaps reserved boundaries and passes through others`(
    input: UInt16,
    expected: UInt16
  ) {
    #expect(TransportCodeRegionResolver.rewriteReservedCode(input) == expected)
  }

  // MARK: - Transport code computation

  @Test
  func `calcTransportCode reads first two HMAC bytes as little-endian UInt16`() throws {
    let scopeKey = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "Germany"))
    let payloadTypeBits: UInt8 = groupTextPayloadBits

    var combined = Data()
    combined.append(payloadTypeBits & 0x0F)
    combined.append(samplePayload)
    let mac = HMAC<SHA256>.authenticationCode(
      for: combined,
      using: SymmetricKey(data: scopeKey)
    )
    let macBytes = Array(mac.prefix(2))
    let expectedRaw = UInt16(macBytes[0]) | (UInt16(macBytes[1]) << 8)
    let expected = TransportCodeRegionResolver.rewriteReservedCode(expectedRaw)

    let actual = TransportCodeRegionResolver.calcTransportCode(
      scopeKey: scopeKey,
      payloadTypeBits: payloadTypeBits,
      payload: samplePayload
    )
    #expect(actual == expected)
  }

  @Test
  func `calcTransportCode masks payload type bits to low nibble`() throws {
    let scopeKey = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "Germany"))
    let masked = TransportCodeRegionResolver.calcTransportCode(
      scopeKey: scopeKey,
      payloadTypeBits: 0x05,
      payload: samplePayload
    )
    let withHighBits = TransportCodeRegionResolver.calcTransportCode(
      scopeKey: scopeKey,
      payloadTypeBits: 0xF5,
      payload: samplePayload
    )
    #expect(masked == withHighBits)
  }

  // MARK: - Region matching

  @Test
  func `Round-trip: compute code then resolve back to unique region name`() throws {
    let regionName = "Germany"
    let scopeKey = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: regionName))
    let expectedCode = TransportCodeRegionResolver.calcTransportCode(
      scopeKey: scopeKey,
      payloadTypeBits: groupTextPayloadBits,
      payload: samplePayload
    )

    let scopeKeys: [(name: String, key: Data)] = [(regionName, scopeKey)]
    let match = TransportCodeRegionResolver.matchRegions(
      scopeKeys: scopeKeys,
      expectedTransportCode0: expectedCode,
      payloadTypeBits: groupTextPayloadBits,
      payload: samplePayload
    )
    #expect(match == .unique(regionName))
  }

  @Test
  func `Empty scopeKeys returns none`() {
    let match = TransportCodeRegionResolver.matchRegions(
      scopeKeys: [],
      expectedTransportCode0: 0x1234,
      payloadTypeBits: groupTextPayloadBits,
      payload: samplePayload
    )
    #expect(match == .none)
  }

  @Test
  func `No matching region returns none`() throws {
    let germany = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "Germany"))
    let usa = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "USA"))
    let actualCode = TransportCodeRegionResolver.calcTransportCode(
      scopeKey: germany,
      payloadTypeBits: groupTextPayloadBits,
      payload: samplePayload
    )
    let wrongCode: UInt16 = actualCode &+ 1

    let scopeKeys: [(name: String, key: Data)] = [
      ("Germany", germany),
      ("USA", usa)
    ]
    let match = TransportCodeRegionResolver.matchRegions(
      scopeKeys: scopeKeys,
      expectedTransportCode0: wrongCode,
      payloadTypeBits: groupTextPayloadBits,
      payload: samplePayload
    )
    #expect(match == .none)
  }

  @Test
  func `Ambiguous match returns all names sorted independent of input order`() throws {
    let scopeKey = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "Germany"))
    let expectedCode = TransportCodeRegionResolver.calcTransportCode(
      scopeKey: scopeKey,
      payloadTypeBits: groupTextPayloadBits,
      payload: samplePayload
    )

    // Same key under two names — both verify the transport code; never first-match only.
    let forward: [(name: String, key: Data)] = [
      ("de-by", scopeKey),
      ("de-hh", scopeKey)
    ]
    let reverse: [(name: String, key: Data)] = [
      ("de-hh", scopeKey),
      ("de-by", scopeKey)
    ]

    let forwardMatch = TransportCodeRegionResolver.matchRegions(
      scopeKeys: forward,
      expectedTransportCode0: expectedCode,
      payloadTypeBits: groupTextPayloadBits,
      payload: samplePayload
    )
    let reverseMatch = TransportCodeRegionResolver.matchRegions(
      scopeKeys: reverse,
      expectedTransportCode0: expectedCode,
      payloadTypeBits: groupTextPayloadBits,
      payload: samplePayload
    )

    #expect(forwardMatch == .ambiguous(["de-by", "de-hh"]))
    #expect(reverseMatch == .ambiguous(["de-by", "de-hh"]))
    #expect(forwardMatch == reverseMatch)
  }

  @Test
  func `Ambiguous names sort with localized standard compare`() throws {
    let scopeKey = try #require(TransportCodeRegionResolver.deriveScopeKey(regionName: "Germany"))
    let expectedCode = TransportCodeRegionResolver.calcTransportCode(
      scopeKey: scopeKey,
      payloadTypeBits: groupTextPayloadBits,
      payload: samplePayload
    )
    let names = ["Beta", "alpha"]
    let match = TransportCodeRegionResolver.matchRegions(
      scopeKeys: names.map { ($0, scopeKey) },
      expectedTransportCode0: expectedCode,
      payloadTypeBits: groupTextPayloadBits,
      payload: samplePayload
    )
    let localized = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }

    #expect(localized != names.sorted())
    #expect(match == .ambiguous(localized))
  }
}
