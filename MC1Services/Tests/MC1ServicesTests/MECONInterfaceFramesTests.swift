import Foundation
@testable import MC1Services
import Testing

/// Synthetic messages only. The first case is the firmware contract's framing fixture (`docs/contract/fixtures/framing.json`).
@Suite("MECONInterfaceFrames")
struct MECONInterfaceFramesTests {
  static let fixtureMessage = #"{"v":1,"id":"fx-frames","op":"hello","args":{"pad":""#
    + String(repeating: "x", count: 300) + #""}}"#

  static func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }

  @Test
  func `a message splits into the contract fixture's frames`() throws {
    let frames = try #require(MECONInterfaceFrames.frames(for: Data(Self.fixtureMessage.utf8), xid: 5))
    #expect(frames.count == 3)
    #expect(frames.map { Array($0.prefix(4)) } == [[0x7F, 5, 0, 3], [0x7F, 5, 1, 3], [0x7F, 5, 2, 3]])
    #expect(frames[0].count == 172)
    #expect(frames[1].count == 172)
    #expect(Self.hex(frames[2]) == "7f05020378787878787878787878787878787878227d7d")
  }

  @Test
  func `frames reassemble in any order and a repeat is ignored`() throws {
    let message = Data(Self.fixtureMessage.utf8)
    let frames = try #require(MECONInterfaceFrames.frames(for: message, xid: 9))
    var reassembler = MECONFrameReassembler()
    #expect(reassembler.accept(frames[2]) == nil)
    #expect(reassembler.accept(frames[0]) == nil)
    #expect(reassembler.accept(frames[0]) == nil)
    #expect(reassembler.accept(frames[1]) == message)
    // The reassembler is empty again: one frame of the next message does not complete anything.
    #expect(reassembler.accept(frames[1]) == nil)
  }

  @Test
  func `a new xid discards an incomplete message`() throws {
    let message = Data(Self.fixtureMessage.utf8)
    let first = try #require(MECONInterfaceFrames.frames(for: message, xid: 1))
    let second = try #require(MECONInterfaceFrames.frames(for: message, xid: 2))
    var reassembler = MECONFrameReassembler()
    _ = reassembler.accept(first[0])
    _ = reassembler.accept(first[1])
    // The first message's last frame now completes nothing: the new xid discarded its first two.
    _ = reassembler.accept(second[0])
    #expect(reassembler.accept(first[2]) == nil)
    _ = reassembler.accept(second[0])
    _ = reassembler.accept(second[1])
    #expect(reassembler.accept(second[2]) == message)
  }

  @Test
  func `malformed frames are refused`() {
    var reassembler = MECONFrameReassembler()
    // Not the interface code.
    #expect(reassembler.accept(Data([0x88, 0, 0, 1, 0x7B])) == nil)
    // Header only.
    #expect(reassembler.accept(Data([0x7F, 0, 0, 1])) == nil)
    // Index beyond count, and a count of zero.
    #expect(reassembler.accept(Data([0x7F, 0, 1, 1, 0x7B])) == nil)
    #expect(reassembler.accept(Data([0x7F, 0, 0, 0, 0x7B])) == nil)
    // A frame that is not the last must carry exactly 168 bytes.
    #expect(reassembler.accept(Data([0x7F, 0, 0, 2, 0x7B])) == nil)
    #expect(reassembler.accept(Data([0x7F, 0, 1, 2, 0x7D])) == nil)
    // A single-frame message passes.
    #expect(reassembler.accept(Data([0x7F, 3, 0, 1, 0x7B, 0x7D])) == Data("{}".utf8))
  }

  @Test
  func `an empty message or one over 25 frames is not framed`() {
    #expect(MECONInterfaceFrames.frames(for: Data(), xid: 0) == nil)
    #expect(MECONInterfaceFrames.frames(for: Data(repeating: 0x20, count: 25 * 168), xid: 0)?.count == 25)
    #expect(MECONInterfaceFrames.frames(for: Data(repeating: 0x20, count: 25 * 168 + 1), xid: 0) == nil)
  }

  @Test
  func `results and observation events decode`() throws {
    let result = #"{"v":1,"id":"r-1","status":"ok","result":{"capabilities":["hello","stream.observations"],"next":2}}"#
    guard case let .result(decoded) = MECONEnvelope.decode(Data(result.utf8)) else {
      Issue.record("not a result")
      return
    }
    #expect(decoded.id == "r-1")
    #expect(decoded.status == "ok")
    #expect(decoded.body?.capabilities == ["hello", "stream.observations"])
    #expect(decoded.body?.next == 2)

    let event = #"{"v":1,"ev":"observations","seq":7,"epoch":3,"ts":null,"data":{"raw":"0900aabb","len":4,"type":2,"#
      + #""route":"flood","path_len":0,"fp":"0011223344556677","freq_mhz":869.5,"bw_khz":62.5,"sf":8,"cr":8,"#
      + #""outcome":null,"rssi_dbm":-97,"snr_db":6.25,"dropped":1},"usig_boot":3,"usig_seq":9}"#
    guard case let .event(observation) = MECONEnvelope.decode(Data(event.utf8)) else {
      Issue.record("not an event")
      return
    }
    #expect(observation.stream == "observations")
    #expect(observation.seq == 7)
    #expect(observation.epoch == 3)
    #expect(observation.ts == nil)
    let data = try #require(observation.data)
    #expect(data.raw == Data([0x09, 0x00, 0xAA, 0xBB]))
    #expect(data.type == 2)
    #expect(data.routeTypeRawValue == 1)
    #expect(data.pathLen == 0)
    #expect(data.fp == "0011223344556677")
    #expect(data.freqMHz == 869.5)
    #expect(data.bwKHz == 62.5)
    #expect(data.sf == 8)
    #expect(data.cr == 8)
    #expect(data.outcome == nil)
    #expect(data.rssiDbm == -97)
    #expect(data.snrDb == 6.25)
    #expect(data.dropped == 1)
  }

  @Test
  func `an envelope of another version or without its members is not decoded`() {
    #expect(MECONEnvelope.decode(Data(#"{"v":2,"id":"r","status":"ok"}"#.utf8)) == nil)
    #expect(MECONEnvelope.decode(Data(#"{"v":1,"id":"r"}"#.utf8)) == nil)
    #expect(MECONEnvelope.decode(Data(#"{"v":1,"ev":"observations","data":{}}"#.utf8)) == nil)
    #expect(MECONEnvelope.decode(Data("not json".utf8)) == nil)
  }

  @Test
  func `route names map to the stored route values`() throws {
    let routes = ["tflood": UInt8(0), "flood": 1, "direct": 2, "tdirect": 3]
    for (name, value) in routes {
      let json = #"{"raw":"09","route":""# + name + #""}"#
      let data = try JSONDecoder().decode(ObservationData.self, from: Data(json.utf8))
      #expect(data.routeTypeRawValue == value)
    }
    let unknown = try JSONDecoder().decode(ObservationData.self, from: Data(#"{"raw":"09","route":"other"}"#.utf8))
    #expect(unknown.routeTypeRawValue == nil)
  }

  @Test
  func `hex decodes both cases and refuses anything else`() {
    #expect(Data(meconHex: "00ff7Fa0") == Data([0x00, 0xFF, 0x7F, 0xA0]))
    #expect(Data(meconHex: "") == Data())
    #expect(Data(meconHex: "0") == nil)
    #expect(Data(meconHex: "0g") == nil)
  }
}
