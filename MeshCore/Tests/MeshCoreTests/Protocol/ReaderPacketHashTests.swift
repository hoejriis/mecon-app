import Foundation
@testable import MeshCore
import Testing

@Suite("ReaderPacketHash")
struct ReaderPacketHashTests {
  private struct Vector: Decodable {
    let id: String
    let payloadType: UInt8
    let pathLen: UInt8?
    let payloadHex: String
    let packetHash: String

    enum CodingKeys: String, CodingKey {
      case id
      case payloadType = "payload_type"
      case pathLen = "path_len"
      case payloadHex = "payload_hex"
      case packetHash = "packet_hash"
    }
  }

  private struct VectorFile: Decodable {
    let vectors: [Vector]
  }

  /// Copy of `vectors` in MECONReaderAPI/Contract/reader-api-v1/packet-hash-vectors.json
  /// (mecon-backend contracts/reader-api/v1, pinned in MECONReaderAPI/Contract/PIN.md at
  /// dc1ac38df08b00caeee5eec29f47047fd44ea570). MeshCore cannot reach that directory as a
  /// resource, so the vectors are embedded; `embedded copy matches the vendored file` checks it.
  private static let embeddedVectors = """
  [
    { "id": "ph-01", "payload_type": 5, "payload_hex": "11aabbccddeeff00112233445566778899", "packet_hash": "7513DB074D65C222" },
    { "id": "ph-02", "payload_type": 2, "payload_hex": "0102030405060708090a0b0c0d0e0f10", "packet_hash": "5353B646009147A1" },
    { "id": "ph-03", "payload_type": 9, "path_len": 3, "payload_hex": "a1b2c3d4000000000a0b0c0d", "packet_hash": "8B56C13DD92B74BC" },
    { "id": "ph-04", "payload_type": 9, "path_len": 5, "payload_hex": "a1b2c3d4000000000a0b0c0d", "packet_hash": "05D3508B950B8325" },
    { "id": "ph-05", "payload_type": 5, "payload_hex": "0102030405060708090a0b0c0d0e0f10", "packet_hash": "E4F81705ED15618E" }
  ]
  """

  private static func data(hex: String) -> Data {
    var bytes = [UInt8]()
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      bytes.append(UInt8(hex[index..<next], radix: 16)!)
      index = next
    }
    return Data(bytes)
  }

  private func check(_ vectors: [Vector]) {
    for vector in vectors {
      let hash = ParsedRxLogData.readerPacketHash(
        payloadType: vector.payloadType,
        pathLength: vector.pathLen ?? 0,
        payload: Self.data(hex: vector.payloadHex)
      )
      #expect(hash == vector.packetHash, "vector \(vector.id)")
    }
  }

  @Test
  func `embedded vectors reproduce every golden packet hash`() throws {
    let vectors = try JSONDecoder().decode([Vector].self, from: Data(Self.embeddedVectors.utf8))
    #expect(vectors.count == 5)
    check(vectors)
  }

  @Test
  func `embedded copy matches the vendored file`() throws {
    // Source location is only reachable from a repository checkout; skip elsewhere.
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("MECONReaderAPI/Contract/reader-api-v1/packet-hash-vectors.json")
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    let vendored = try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: url)).vectors
    let embedded = try JSONDecoder().decode([Vector].self, from: Data(Self.embeddedVectors.utf8))
    #expect(vendored.map(\.id) == embedded.map(\.id))
    #expect(vendored.map(\.packetHash) == embedded.map(\.packetHash))
    #expect(vendored.map(\.payloadHex) == embedded.map(\.payloadHex))
    #expect(vendored.map(\.payloadType) == embedded.map(\.payloadType))
    #expect(vendored.map(\.pathLen) == embedded.map(\.pathLen))
    check(vendored)
  }

  @Test
  func `parsed packet carries the contract hash from header bits and raw path length`() throws {
    // FLOOD (route 1), payload type 5 (header 0x15), path length 0, payload 11 aa bb ...
    let payload = Data([0x15, 0x00]) + Self.data(hex: "11aabbccddeeff00112233445566778899")
    let parsed = try #require(RxLogParser.parse(snr: nil, rssi: nil, payload: payload))
    #expect(parsed.readerPacketHash == "7513DB074D65C222")
    // The existing hash is unchanged: payload only, lowercase.
    #expect(parsed.packetHash == ParsedRxLogData.computePacketHash(from: parsed.packetPayload))
    #expect(parsed.packetHash != parsed.readerPacketHash.lowercased())
  }

  @Test
  func `parsed TRACE packet hashes the raw path length byte`() throws {
    // DIRECT (route 2), payload type 9: header 0x26, path length 3 with three path bytes.
    let payload = Data([0x26, 0x03, 0x01, 0x02, 0x03]) + Self.data(hex: "a1b2c3d4000000000a0b0c0d")
    let parsed = try #require(RxLogParser.parse(snr: nil, rssi: nil, payload: payload))
    #expect(parsed.readerPacketHash == "8B56C13DD92B74BC")
  }
}
