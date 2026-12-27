import Foundation
@testable import MC1Services
import MeshCore
import Testing

@Suite("Reader packet hash storage")
struct ReaderPacketHashStorageTests {
  @Test
  func `RX log entry derives the contract hash from its stored fields`() throws {
    // FLOOD group text (header 0x15), path length 0, payload of golden vector ph-01.
    let payload = Data([0x15, 0x00]) + Data([
      0x11, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99
    ])
    let parsed = try #require(RxLogParser.parse(snr: nil, rssi: nil, payload: payload))
    let dto = RxLogEntryDTO(radioID: UUID(), from: parsed)
    #expect(dto.readerPacketHash == "7513DB074D65C222")
    #expect(dto.readerPacketHash == parsed.readerPacketHash)
    // The existing correlation hash is untouched.
    #expect(dto.packetHash == parsed.packetHash)
  }

  @Test
  func `MessageDTO keeps the contract hash through Codable and the model`() throws {
    var dto = MessageDTO.testDirectMessage(radioID: UUID(), contactID: UUID(), text: "Hash")
    dto.readerPacketHash = "7513DB074D65C222"
    let decoded = try JSONDecoder().decode(MessageDTO.self, from: JSONEncoder().encode(dto))
    #expect(decoded.readerPacketHash == "7513DB074D65C222")
    #expect(Message(dto: dto).readerPacketHash == "7513DB074D65C222")
  }

  @Test
  func `A backup without the contract hash decodes as nil`() throws {
    let dto = MessageDTO.testDirectMessage(radioID: UUID(), contactID: UUID(), text: "Legacy")
    var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(dto)) as? [String: Any])
    json.removeValue(forKey: "readerPacketHash")
    let decoded = try JSONDecoder().decode(MessageDTO.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(decoded.readerPacketHash == nil)
  }
}
