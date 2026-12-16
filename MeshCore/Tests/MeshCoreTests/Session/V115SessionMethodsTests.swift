import Foundation
@testable import MeshCore
import Testing

@Suite("v1.15.0 session methods")
struct V115SessionMethodsTests {
  @Test
  func `getMessage yields channelDatagram`() async throws {
    let transport = MockTransport()
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: 10, clientIdentifier: "MCTst")
    )

    try await startSession(session, transport: transport)

    let task = Task {
      try await session.getMessage()
    }

    try await waitUntil("getMessage should be sent") {
      await transport.sentData.count == 2
    }

    let payload: [UInt8] = [
      0x1B,
      0x00, 0x00, 0x00,
      0x02,
      0xFF,
      0xFF, 0xFF,
      0x03,
      0xDE, 0xAD, 0xBE,
    ]
    await transport.simulateReceive(Data(payload))

    let result = try await task.value
    guard case let .channelDatagram(dg) = result else {
      Issue.record("Expected .channelDatagram, got \(result)")
      await session.stop()
      return
    }

    #expect(dg.channelIndex == 2)
    #expect(dg.dataType == 0xFFFF)
    #expect(dg.data == Data([0xDE, 0xAD, 0xBE]))

    await session.stop()
  }

  @Test
  func `getDefaultFloodScope returns populated scope`() async throws {
    let transport = MockTransport()
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: 10, clientIdentifier: "MCTst")
    )
    try await startSession(session, transport: transport)

    let task = Task {
      try await session.getDefaultFloodScope()
    }
    try await waitUntil("command should be sent") {
      await transport.sentData.count == 2
    }

    var wire = Data([0x1C])
    var nameBytes = Array("NA".utf8)
    while nameBytes.count < 31 {
      nameBytes.append(0)
    }
    wire.append(contentsOf: nameBytes)
    wire.append(Data(repeating: 0xC3, count: 16))
    await transport.simulateReceive(wire)

    let result = try await task.value
    #expect(result?.name == "NA")
    #expect(result?.scopeKey == Data(repeating: 0xC3, count: 16))

    await session.stop()
  }

  @Test
  func `getDefaultFloodScope returns nil when empty`() async throws {
    let transport = MockTransport()
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: 10, clientIdentifier: "MCTst")
    )
    try await startSession(session, transport: transport)

    let task = Task {
      try await session.getDefaultFloodScope()
    }
    try await waitUntil("command should be sent") {
      await transport.sentData.count == 2
    }

    await transport.simulateReceive(Data([0x1C]))

    let result = try await task.value
    #expect(result == nil)

    await session.stop()
  }

  @Test
  func `getDefaultFloodScope propagates device errors`() async throws {
    // Firmware <11 doesn't recognise opcode 0x40 and falls through to the catch-all
    // branch in MyMesh.cpp, which returns ERR_CODE_UNSUPPORTED_CMD = 1 (MyMesh.cpp:129).
    // The session method must surface this as a deviceError, not silently return nil —
    // otherwise callers can't distinguish "no scope configured" from "firmware too old".
    let transport = MockTransport()
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: 10, clientIdentifier: "MCTst")
    )
    try await startSession(session, transport: transport)

    let task = Task { try await session.getDefaultFloodScope() }
    try await waitUntil("command should be sent") {
      await transport.sentData.count == 2
    }

    await transport.simulateError(code: 1) // ERR_CODE_UNSUPPORTED_CMD

    let err = await #expect(throws: MeshCoreError.self) { try await task.value }
    guard case let .deviceError(code)? = err else {
      Issue.record("Expected deviceError, got \(String(describing: err))")
      await session.stop()
      return
    }
    #expect(code == 1)
    await session.stop()
  }

  @Test(arguments: [nil as Data?, Data()])
  func `sendTrace throws invalidInput when path is nil or empty`(path: Data?) async {
    let transport = MockTransport()
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: 10, clientIdentifier: "MCTst")
    )

    let err = await #expect(throws: MeshCoreError.self) {
      try await session.sendTrace(path: path)
    }
    guard case .invalidInput? = err else {
      Issue.record("Expected invalidInput, got \(String(describing: err))")
      return
    }
    let sentCount = await transport.sentData.count
    #expect(sentCount == 0, "Guard must fail before any frame is sent")
  }
}

private func startSession(
  _ session: MeshCoreSession,
  transport: MockTransport
) async throws {
  let startTask = Task { try await session.start() }
  try await waitUntil("transport should send appStart before session starts") {
    await transport.sentData.count == 1
  }
  await transport.simulateReceive(makeSelfInfoPacket())
  try await startTask.value
}

private func makeSelfInfoPacket() -> Data {
  var payload = Data([ResponseCode.selfInfo.rawValue])
  payload.append(1) // adv type
  payload.append(UInt8(bitPattern: 22)) // tx power
  payload.append(UInt8(bitPattern: 22)) // max tx power
  payload.append(Data(repeating: 0x01, count: 32)) // pubkey
  payload.append(contentsOf: withUnsafeBytes(of: Int32(0).littleEndian) { Array($0) }) // lat
  payload.append(contentsOf: withUnsafeBytes(of: Int32(0).littleEndian) { Array($0) }) // lon
  payload.append(0) // multi acks
  payload.append(0) // adv loc policy
  payload.append(0) // telemetry mode
  payload.append(0) // manual add
  payload.append(contentsOf: withUnsafeBytes(of: UInt32(869_525).littleEndian) { Array($0) }) // freq
  payload.append(contentsOf: withUnsafeBytes(of: UInt32(250_000).littleEndian) { Array($0) }) // bw
  payload.append(11) // sf
  payload.append(5) // cr
  return payload
}
