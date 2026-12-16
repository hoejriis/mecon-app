import Foundation
@testable import MeshCore
import Testing

@Suite("TraceData Parsing")
struct TraceDataParsingTests {
  @Test(arguments: [
    (UInt8(0x00), UInt8(0x02), UInt32(12345), UInt32(67890), Data([0xAA]), Data([0xBB])),
    (UInt8(0x01), UInt8(0x04), UInt32(100), UInt32(200), Data([0xAA, 0xBB]), Data([0xCC, 0xDD])),
    (UInt8(0x02), UInt8(0x08), UInt32(111), UInt32(222), Data([0x11, 0x22, 0x33, 0x44]), Data([0x55, 0x66, 0x77, 0x88])),
  ])
  func `traceData parses 1-, 2-, and 4-byte hashes across pathSz modes`(
    flags: UInt8,
    pathLength: UInt8,
    tag: UInt32,
    authCode: UInt32,
    hop0: Data,
    hop1: Data
  ) {
    var payload = Data([0x00, pathLength, flags])
    payload.appendLittleEndian(tag)
    payload.appendLittleEndian(authCode)
    payload.append(hop0)
    payload.append(hop1)
    payload.append(contentsOf: [0x28, 0x14, 0x0C])

    let event = Parsers.TraceData.parse(payload)

    guard case let .traceData(trace) = event else {
      Issue.record("Expected traceData, got \(event)")
      return
    }

    #expect(trace.tag == tag)
    #expect(trace.authCode == authCode)
    #expect(trace.path.count == 3)
    #expect(trace.path[0].hashBytes == hop0)
    #expect(trace.path[1].hashBytes == hop1)
    #expect(trace.path[2].hashBytes == nil)
    #expect(trace.path[0].hash == hop0.first)
    #expect(trace.path[2].hash == nil)
    #expect(abs(trace.path[0].snr - 10.0) <= 0.001)
    #expect(abs(trace.path[1].snr - 5.0) <= 0.001)
    #expect(abs(trace.path[2].snr - 3.0) <= 0.001)
  }

  @Test
  func `traceData destination marker`() {
    // 0xFF hash means destination (no hash)
    var payload = Data()
    payload.append(0x00) // Reserved
    payload.append(0x01) // pathLength = 1
    payload.append(0x00) // flags: path_sz = 0
    payload.appendLittleEndian(UInt32(1)) // tag
    payload.appendLittleEndian(UInt32(2)) // authCode
    payload.append(0xFF) // hash = 0xFF (destination marker)
    payload.append(0x28) // SNR
    payload.append(0x14) // final SNR

    let event = Parsers.TraceData.parse(payload)

    guard case let .traceData(trace) = event else {
      Issue.record("Expected traceData")
      return
    }

    // 0xFF hash should be interpreted as destination (nil)
    #expect(trace.path[0].hashBytes == nil)
  }

  @Test
  func `traceData empty path`() {
    // pathLength = 0 means direct connection (no intermediate hops)
    var payload = Data()
    payload.append(0x00) // Reserved
    payload.append(0x00) // pathLength = 0
    payload.append(0x00) // flags: path_sz = 0
    payload.appendLittleEndian(UInt32(999)) // tag
    payload.appendLittleEndian(UInt32(888)) // authCode
    payload.append(0x28) // final SNR only

    let event = Parsers.TraceData.parse(payload)

    guard case let .traceData(trace) = event else {
      Issue.record("Expected traceData, got \(event)")
      return
    }

    #expect(trace.path.count == 1, "Should have destination only")
    #expect(trace.path[0].hashBytes == nil, "Destination has no hash")
    #expect(abs(trace.path[0].snr - 10.0) <= 0.001)
  }

  @Test
  func `traceData too short payload`() {
    let shortPayload = Data([0x00, 0x01, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])

    let event = Parsers.TraceData.parse(shortPayload)

    guard case .parseFailure = event else {
      Issue.record("Expected parseFailure for short payload")
      return
    }
  }
}
