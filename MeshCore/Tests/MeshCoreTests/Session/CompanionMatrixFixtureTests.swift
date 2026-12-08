import Foundation
@testable import MeshCore
import MeshCoreTestSupport
import Testing

/// Simulated-fixture rows of the Companion interoperability matrix (see docs/COMPANION_MATRIX.md).
/// All frames are synthetic.
@Suite("Companion matrix fixtures", .timeLimit(.minutes(1)))
struct CompanionMatrixFixtureTests {
  @Test
  func `a direct message send answered with unsupported command surfaces that sub-code`() async throws {
    let transport = MockTransport()
    let session = try await startedSession(transport: transport)
    defer { Task { await session.stop() } }

    let send = Task {
      try await session.sendMessage(to: Data(repeating: 0x11, count: 6), text: "hello", timestamp: Self.timestamp)
    }
    try await waitUntil("the direct message should be written") {
      await transport.sentData.count == 2
    }
    await transport.simulateError(code: ErrorCode.unsupportedCommand.rawValue)

    let error = await #expect(throws: MeshCoreError.self) {
      try await send.value
    }
    guard case let .deviceError(code)? = error else {
      Issue.record("Expected deviceError, got \(String(describing: error))")
      return
    }
    #expect(code == ErrorCode.unsupportedCommand.rawValue)
    #expect(ErrorCode(rawValue: code) == .unsupportedCommand)
  }

  @Test
  func `a simple command answered with unsupported command fails and the next command still runs`() async throws {
    let transport = MockTransport()
    let session = try await startedSession(transport: transport)
    defer { Task { await session.stop() } }

    let first = Task {
      try await session.setAutoAddConfig(AutoAddConfig(bitmask: 0x1E, maxHops: 2))
    }
    try await waitUntil("the first command should be written") {
      await transport.sentData.count == 2
    }
    await transport.simulateError(code: ErrorCode.unsupportedCommand.rawValue)
    let error = await #expect(throws: MeshCoreError.self) {
      try await first.value
    }
    guard case let .deviceError(code)? = error else {
      Issue.record("Expected deviceError, got \(String(describing: error))")
      return
    }
    #expect(code == ErrorCode.unsupportedCommand.rawValue)

    let second = Task {
      try await session.setAutoAddConfig(AutoAddConfig(bitmask: 0x1E, maxHops: 2))
    }
    try await waitUntil("the second command should be written") {
      await transport.sentData.count == 3
    }
    await transport.simulateOK()
    try await second.value
  }

  @Test
  func `a transport disconnect after a submitted send never reports success`() async throws {
    let transport = MockTransport()
    let session = try await startedSession(transport: transport, timeout: 1)
    defer { Task { await session.stop() } }

    let send = Task {
      try await session.sendMessage(to: Data(repeating: 0x11, count: 6), text: "hello", timestamp: Self.timestamp)
    }
    try await waitUntil("the direct message should be written") {
      await transport.sentData.count == 2
    }
    await transport.disconnect()

    await #expect(throws: MeshCoreError.self) {
      try await send.value
    }
  }

  @Test
  func `a frame with the MECON interface code is a parse failure that keeps its bytes`() {
    // 0x7F | xid | index | count | payload: the firmware's interface frame, not a native response.
    let frame = Data([0x7F, 0x01, 0x00, 0x01, 0x7B, 0x7D])

    let event = PacketParser.parse(frame)

    guard case let .parseFailure(data, reason) = event else {
      Issue.record("Expected .parseFailure, got \(event)")
      return
    }
    #expect(data == frame)
    #expect(reason.contains("0x7F"))
  }

  @Test
  func `a MECON interface frame between a command and its reply does not break the command`() async throws {
    let transport = MockTransport()
    let session = try await startedSession(transport: transport)
    defer { Task { await session.stop() } }

    let command = Task {
      try await session.setAutoAddConfig(AutoAddConfig(bitmask: 0x1E, maxHops: 2))
    }
    try await waitUntil("the command should be written") {
      await transport.sentData.count == 2
    }
    await transport.simulateReceive(Data([0x7F, 0x01, 0x00, 0x01, 0x7B, 0x7D]))
    await transport.simulateOK()

    try await command.value
  }

  @Test
  func `a truncated incoming direct message payload is a parse failure`() {
    let event = Parsers.ContactMessage.parse(Data([0x00, 0x01]), version: .v3)

    guard case .parseFailure = event else {
      Issue.record("Expected .parseFailure, got \(event)")
      return
    }
  }

  @Test
  func `a truncated incoming channel message payload is a parse failure`() {
    let event = Parsers.ChannelMessage.parse(Data([0x00, 0x01]), version: .v3)

    guard case .parseFailure = event else {
      Issue.record("Expected .parseFailure, got \(event)")
      return
    }
  }

  private static let timestamp = Date(timeIntervalSince1970: 1_700_000_000)

  private func startedSession(
    transport: MockTransport,
    timeout: TimeInterval = 10
  ) async throws -> MeshCoreSession {
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: timeout, clientIdentifier: "MCTst")
    )
    let start = Task { try await session.start() }
    try await waitUntil("transport should send appStart") {
      await transport.sentData.count == 1
    }
    await transport.simulateReceive(makeSelfInfoPacket())
    try await start.value
    return session
  }
}

private func makeSelfInfoPacket() -> Data {
  var payload = Data([ResponseCode.selfInfo.rawValue])
  payload.append(1)
  payload.append(UInt8(bitPattern: 22))
  payload.append(UInt8(bitPattern: 22))
  payload.append(Data(repeating: 0x01, count: 32))
  payload.append(contentsOf: withUnsafeBytes(of: Int32(0).littleEndian) { Array($0) })
  payload.append(contentsOf: withUnsafeBytes(of: Int32(0).littleEndian) { Array($0) })
  payload.append(contentsOf: [0, 0, 0, 0])
  payload.append(contentsOf: withUnsafeBytes(of: UInt32(869_525).littleEndian) { Array($0) })
  payload.append(contentsOf: withUnsafeBytes(of: UInt32(250_000).littleEndian) { Array($0) })
  payload.append(11)
  payload.append(5)
  return payload
}
