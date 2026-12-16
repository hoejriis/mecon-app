import Foundation
@testable import MC1Services
@testable import MeshCore
import Testing

@Suite("RemoteNodeService radio CLI")
struct RemoteNodeRadioCLITests {
  private static let publicKey = Data(repeating: 0xCC, count: 32)
  private static let cliTextType: UInt8 = 0x01
  private static let requestTimeout: Duration = .seconds(5)
  private static let commandPayloadOffset = 13

  private struct Harness {
    let service: RemoteNodeService
    let session: MockMeshCoreSession
  }

  private struct SendFailed: Error {}

  private func makeHarness() async throws -> Harness {
    let radioID = UUID()
    let dataStore = try await PersistenceStore.createTestDataStore(radioID: radioID)
    let session = MockMeshCoreSession()
    let service = RemoteNodeService(
      session: session,
      dataStore: dataStore,
      keychainService: KeychainService()
    )
    await service.startEventMonitoring()
    try await waitUntil("event monitor never subscribed") {
      await session.eventSubscriptionCount == 1
    }
    return Harness(service: service, session: session)
  }

  private func yieldReply(_ text: String, to session: MockMeshCoreSession) async {
    await session.yieldEvent(.contactMessageReceived(ContactMessage(
      senderPublicKeyPrefix: Data(Self.publicKey.prefix(6)),
      pathLength: 0,
      textType: Self.cliTextType,
      senderTimestamp: Date(),
      signature: nil,
      text: text,
      snr: nil
    )))
  }

  private func sentWirePrefix(of session: MockMeshCoreSession) async throws -> String {
    let sent = await session.sendCommandInvocations.last?.command ?? ""
    let split = try #require(CLIResponse.splitEchoedPrefix(sent))
    return split.prefix
  }

  @Test
  func `sends txt_type 3 with the wire prefix and needs no remote session`() async throws {
    let harness = try await makeHarness()

    let commandTask = Task {
      try await harness.service.sendRadioCLICommand(
        to: Self.publicKey,
        command: "get name",
        timeout: .milliseconds(300)
      )
    }
    try await waitUntil("command was never sent") {
      await harness.session.sendCommandInvocations.count == 1
    }

    let sent = try #require(await harness.session.sendCommandInvocations.last)
    #expect(sent.textType == .cliCommand)
    let split = try #require(CLIResponse.splitEchoedPrefix(sent.command))
    #expect(split.body == "get name")

    _ = try? await commandTask.value
  }

  @Test(arguments: [
    ("  get name", "get name"),
    ("  set name Peer  ", "set name Peer  "),
  ])
  func `removes only leading ASCII spaces before adding the wire prefix`(
    command: String,
    expectedBody: String
  ) async throws {
    let harness = try await makeHarness()

    let commandTask = Task {
      try await harness.service.sendRadioCLICommand(
        to: Self.publicKey,
        command: command,
        timeout: .seconds(2)
      )
    }
    try await waitUntil("command was never sent") {
      await harness.session.sendCommandInvocations.count == 1
    }

    let sent = try #require(await harness.session.sendCommandInvocations.last)
    let split = try #require(CLIResponse.splitEchoedPrefix(sent.command))
    #expect(split.body == expectedBody)

    await yieldReply(split.prefix + "OK", to: harness.session)
    _ = try await commandTask.value
  }

  @Test
  func `resolves on the echoed prefix and strips it`() async throws {
    let harness = try await makeHarness()

    let commandTask = Task {
      try await harness.service.sendRadioCLICommand(
        to: Self.publicKey,
        command: "get name",
        timeout: .seconds(2)
      )
    }
    try await waitUntil("command was never sent") {
      await harness.session.sendCommandInvocations.count == 1
    }

    let prefix = try await sentWirePrefix(of: harness.session)
    await yieldReply(prefix + "Peer", to: harness.session)
    #expect(try await commandTask.value == "Peer")
  }

  @Test
  func `ignores a reply with another prefix`() async throws {
    let harness = try await makeHarness()

    let commandTask = Task {
      try await harness.service.sendRadioCLICommand(
        to: Self.publicKey,
        command: "get name",
        timeout: .seconds(2)
      )
    }
    try await waitUntil("command was never sent") {
      await harness.session.sendCommandInvocations.count == 1
    }

    let prefix = try await sentWirePrefix(of: harness.session)
    let foreign = prefix == "A7|" ? "B8|" : "A7|"
    await yieldReply(foreign + "stale", to: harness.session)
    await yieldReply(prefix + "Peer", to: harness.session)
    #expect(try await commandTask.value == "Peer")
  }

  @Test
  func `times out without calling resetPath`() async throws {
    let harness = try await makeHarness()

    let commandTask = Task {
      try await harness.service.sendRadioCLICommand(
        to: Self.publicKey,
        command: "get name",
        timeout: .milliseconds(300)
      )
    }
    try await waitUntil("command was never sent") {
      await harness.session.sendCommandInvocations.count == 1
    }

    do {
      let response = try await commandTask.value
      Issue.record("expected timeout, got response '\(response)'")
    } catch RemoteNodeError.timeout {}
    #expect(await harness.session.resetPathPublicKeys.isEmpty)
  }

  @Test
  func `a send error throws and releases the CLI slot`() async throws {
    let harness = try await makeHarness()
    await harness.session.setSendCommandResult(.failure(SendFailed()))

    let failed = Task {
      try await harness.service.sendRadioCLICommand(
        to: Self.publicKey,
        command: "ver",
        timeout: .seconds(2)
      )
    }
    try await waitUntil("failed command was never sent") {
      await harness.session.sendCommandInvocations.count == 1
    }
    do {
      _ = try await failed.value
      Issue.record("expected the send to throw")
    } catch is RemoteNodeError {}

    await harness.session.setSendCommandResult(.success(
      MessageSentInfo(route: 0, expectedAck: Data(), suggestedTimeoutMs: 100)
    ))
    let commandTask = Task {
      try await harness.service.sendRadioCLICommand(
        to: Self.publicKey,
        command: "board",
        timeout: .seconds(2)
      )
    }
    try await waitUntil("later command was never sent") {
      await harness.session.sendCommandInvocations.count == 2
    }
    let prefix = try await sentWirePrefix(of: harness.session)
    await yieldReply(prefix + "Heltec", to: harness.session)
    #expect(try await commandTask.value == "Heltec")
  }

  @Test
  func `cancelling a sent radio command releases the CLI slot`() async throws {
    let harness = try await makeHarness()
    let first = Task {
      try await harness.service.sendRadioCLICommand(
        to: Self.publicKey,
        command: "get name",
        timeout: .seconds(30)
      )
    }
    try await waitUntil("command was never sent") {
      await harness.session.sendCommandInvocations.count == 1
    }

    first.cancel()
    do {
      _ = try await first.value
      Issue.record("expected cancellation")
    } catch is CancellationError {}

    let second = Task {
      try await harness.service.sendRadioCLICommand(
        to: Self.publicKey,
        command: "board",
        timeout: .seconds(2)
      )
    }
    try await waitUntil("later command was never sent") {
      await harness.session.sendCommandInvocations.count == 2
    }
    let prefix = try await sentWirePrefix(of: harness.session)
    await yieldReply(prefix + "Heltec", to: harness.session)
    #expect(try await second.value == "Heltec")
  }

  @Test
  func `cancelling a radio command behind a live exchange prevents its write`() async throws {
    let harness = try await makeSessionHarness()
    do {
      let blocker = Task { try await harness.session.getMessage() }
      try await waitUntil("message fetch should hold the request-response serializer") {
        await harness.transport.sentData.last == PacketBuilder.getMessage()
      }
      let blockedFrameCount = await harness.transport.sentData.count
      let destinationPrefix = Data(Self.publicKey.prefix(6))

      let cancelled = Task {
        try await harness.service.sendRadioCLICommand(
          to: Self.publicKey,
          command: "shutdown",
          timeout: Self.requestTimeout
        )
      }
      try await waitUntil("CLI request should be admitted while the message fetch is outstanding") {
        await harness.service.cliSlots[destinationPrefix]?.pendingRequest?.command == "shutdown"
      }
      #expect(await harness.transport.sentData.count == blockedFrameCount)

      cancelled.cancel()
      await #expect(throws: CancellationError.self) {
        try await cancelled.value
      }

      await harness.transport.simulateReceive(Data([ResponseCode.noMoreMessages.rawValue]))
      _ = try await blocker.value

      let next = Task {
        try await harness.service.sendRadioCLICommand(
          to: Self.publicKey,
          command: "board",
          timeout: Self.requestTimeout
        )
      }
      try await waitUntil("a later CLI command should write after the blocker completes") {
        await harness.transport.sentData.count > blockedFrameCount
      }
      let firstFrame = await harness.transport.sentData[blockedFrameCount]
      let firstCommand = try #require(command(in: firstFrame))
      #expect(
        firstCommand.body != "shutdown",
        "a Remote CLI command cancelled before its exchange starts must never be written"
      )
      if firstCommand.body == "shutdown" {
        await harness.transport.simulateReceive(makeMessageSentPacket())
      }

      try await waitUntil("the later CLI command should acquire the released slot") {
        await harness.transport.sentData.contains { command(in: $0)?.body == "board" }
      }
      let nextFrame = try #require(await harness.transport.sentData.first { command(in: $0)?.body == "board" })
      let nextCommand = try #require(command(in: nextFrame))
      await harness.transport.simulateReceive(makeMessageSentPacket())
      await harness.transport.simulateReceive(makeCLIReply(nextCommand.prefix + "Heltec"))
      #expect(try await next.value == "Heltec")
      #expect(await harness.transport.sentData.allSatisfy { command(in: $0)?.body != "shutdown" })
    } catch {
      await harness.stop()
      throw error
    }
    await harness.stop()
  }

  private struct SessionHarness {
    let service: RemoteNodeService
    let session: MeshCoreSession
    let transport: MockTransport

    func stop() async {
      await service.stopEventMonitoring()
      await session.stop()
    }
  }

  private func makeSessionHarness() async throws -> SessionHarness {
    let transport = MockTransport()
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: 5, clientIdentifier: "MCTst")
    )
    let start = Task { try await session.start() }
    try await waitUntil("session should send app start") {
      await transport.sentData.count == 1
    }
    await transport.simulateReceive(makeSelfInfoPacket())
    try await start.value

    let dataStore = try await PersistenceStore.createTestDataStore(radioID: UUID())
    let service = RemoteNodeService(
      session: session,
      dataStore: dataStore,
      keychainService: KeychainService()
    )
    await service.startEventMonitoring()
    try await waitUntil("CLI response monitor should subscribe") {
      await session.dispatcher.subscriberCountForTest == 1
    }
    return SessionHarness(service: service, session: session, transport: transport)
  }

  private func command(in frame: Data) -> (prefix: String, body: String)? {
    guard frame.first == CommandCode.sendMessage.rawValue,
          frame.count > Self.commandPayloadOffset else { return nil }
    return CLIResponse.splitEchoedPrefix(String(decoding: frame.dropFirst(Self.commandPayloadOffset), as: UTF8.self))
  }

  private func makeMessageSentPacket() -> Data {
    var packet = Data([ResponseCode.messageSent.rawValue, 0])
    packet.append(Data(repeating: 0xAA, count: 4))
    packet.append(withUnsafeBytes(of: UInt32(100).littleEndian) { Data($0) })
    return packet
  }

  private func makeCLIReply(_ text: String) -> Data {
    var packet = Data([ResponseCode.contactMessageReceived.rawValue])
    packet.append(Self.publicKey.prefix(6))
    packet.append(contentsOf: [0, MeshCore.TextType.cliData.rawValue])
    packet.append(withUnsafeBytes(of: UInt32(0).littleEndian) { Data($0) })
    packet.append(contentsOf: text.utf8)
    return packet
  }

  private func makeSelfInfoPacket() -> Data {
    var packet = Data([ResponseCode.selfInfo.rawValue, 1, 22, 22])
    packet.append(Data(repeating: 0x01, count: 32))
    packet.append(withUnsafeBytes(of: Int32(0).littleEndian) { Data($0) })
    packet.append(withUnsafeBytes(of: Int32(0).littleEndian) { Data($0) })
    packet.append(contentsOf: [0, 0, 0, 0])
    packet.append(withUnsafeBytes(of: UInt32(915_000).littleEndian) { Data($0) })
    packet.append(withUnsafeBytes(of: UInt32(125_000).littleEndian) { Data($0) })
    packet.append(contentsOf: [7, 5])
    packet.append(contentsOf: "Test".utf8)
    return packet
  }
}
