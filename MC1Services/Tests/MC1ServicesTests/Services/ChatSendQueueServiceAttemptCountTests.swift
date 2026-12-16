import Foundation
@testable import MC1Services
@testable import MeshCore
import MeshCoreTestSupport
import Testing

@Suite("ChatSendQueueService.attemptCount")
@MainActor
struct ChatSendQueueServiceAttemptCountTests {
  private static let senderPublicKey = Data(repeating: 0x22, count: 32)
  private static let interruptedAckTimeoutMilliseconds: UInt32 = 30000

  private struct QueueHarness {
    let service: ChatSendQueueService
    let store: PersistenceStore
    let messageID: UUID
    let radioID: UUID
    let originalTimestamp: UInt32
  }

  private static func setupQueueWithRow(
    attemptCount: Int?
  ) async throws -> QueueHarness {
    let device = Device(
      publicKey: Data(repeating: 1, count: 32),
      nodeName: "Test Device"
    )
    let container = try PersistenceStore.createContainer(inMemory: true)
    container.mainContext.insert(device)
    try container.mainContext.save()
    let store = PersistenceStore(modelContainer: container)
    let radioID = device.radioID

    let contact = Contact(
      radioID: radioID,
      publicKey: Data(repeating: 2, count: 32),
      name: "Test Contact",
      lastHeardTimestamp: 0
    )
    container.mainContext.insert(contact)
    try container.mainContext.save()
    let contactDTO = try #require(try await store.fetchContact(id: contact.id))

    let session = MockMeshCoreSession()
    await session.setCurrentSelfInfo(.testSelfInfo())
    await session.setSendMessageResult(.success(
      MessageSentInfo(route: 0, expectedAck: Data([0x01, 0x02, 0x03, 0x04]), suggestedTimeoutMs: 10)
    ))
    let messageService = MessageService(session: session, dataStore: store, contactService: nil)
    let pending = try await messageService.createPendingMessage(text: "Hello", to: contactDTO)

    // An older timestamp makes the first-attempt refresh observable despite whole-second precision.
    let pinnedTimestamp = UInt32(Date().addingTimeInterval(-3600).timeIntervalSince1970)
    try await store.updateMessageTimestamp(id: pending.id, timestamp: pinnedTimestamp)
    let message = try #require(try await store.fetchMessage(id: pending.id))

    let envelope = DirectMessageEnvelope(messageID: message.id, contactID: contactDTO.id)
    let dto = PendingSendDTO(
      id: UUID(),
      radioID: radioID,
      messageID: envelope.messageID,
      kind: .dm,
      contactID: envelope.contactID,
      channelIndex: nil,
      isResend: false,
      messageText: "",
      messageTimestamp: 0,
      localNodeName: nil,
      sequence: 1,
      enqueuedAt: Date(),
      attemptCount: attemptCount
    )
    try await store.upsertPendingSend(dto)

    let channelService = ChannelService(session: session, dataStore: store, rxLogService: nil)
    let service = ChatSendQueueService(
      radioID: radioID,
      dataStore: store,
      messageService: messageService,
      channelService: channelService,
      reactionService: ReactionService()
    )

    return QueueHarness(
      service: service,
      store: store,
      messageID: message.id,
      radioID: radioID,
      originalTimestamp: message.timestamp
    )
  }

  @Test
  func `fresh send: row with attemptCount=0 first drain uses fresh timestamp`() async throws {
    let harness = try await Self.setupQueueWithRow(attemptCount: 0)

    await harness.service.hydrate()
    // Poll for both drain effects so the assertions can't observe a
    // half-applied drain on a slow runner.
    try await waitUntil(timeout: .seconds(10), "first drain must bump 0 → 1 and stamp a fresh timestamp") {
      guard
        let row = await (try? harness.store.fetchPendingSends(radioID: harness.radioID))?
          .first(where: { $0.messageID == harness.messageID }),
        let timestamp = await (try? harness.store.fetchMessage(id: harness.messageID))?.timestamp
      else { return false }
      return row.attemptCount == 1 && timestamp != harness.originalTimestamp
    }

    let rows = try await harness.store.fetchPendingSends(radioID: harness.radioID)
    let bumped = rows.first(where: { $0.messageID == harness.messageID })?.attemptCount
    #expect(bumped == 1, "first drain attempt must bump 0 → 1")

    let postDrainMessage = try await harness.store.fetchMessage(id: harness.messageID)
    #expect(postDrainMessage?.timestamp != harness.originalTimestamp,
            "preserveTimestamp=false: the command save must stamp a fresh wire timestamp")

    await harness.service.shutdown()
  }

  @Test
  func `process restart: row with attemptCount=1 rehydrates with preserveTimestamp=true`() async throws {
    let harness = try await Self.setupQueueWithRow(attemptCount: 1)

    await harness.service.hydrate()
    try await waitUntil(timeout: .seconds(10), "rehydrate drain must bump 1 → 2") {
      let row = await (try? harness.store.fetchPendingSends(radioID: harness.radioID))?
        .first(where: { $0.messageID == harness.messageID })
      return row?.attemptCount == 2
    }

    let postDrain = try await harness.store.fetchPendingSends(radioID: harness.radioID)
    #expect(postDrain.first(where: { $0.messageID == harness.messageID })?.attemptCount == 2,
            "rehydrate drain bumps 1 → 2")

    let postDrainMessage = try await harness.store.fetchMessage(id: harness.messageID)
    #expect(postDrainMessage?.timestamp == harness.originalTimestamp,
            "rehydrate must preserve original wire timestamp so mesh dedup catches duplicate landing")

    await harness.service.shutdown()
  }

  @Test
  func `automatic replay after session stop persists delivery`() async throws {
    let store = try PersistenceStore(modelContainer: PersistenceStore.createContainer(inMemory: true))
    let radioID = UUID()
    try await store.saveDevice(.testDevice(radioID: radioID, publicKey: Self.senderPublicKey))
    let contact = ContactDTO.testContact(
      radioID: radioID,
      publicKey: Data(repeating: 0x33, count: 32),
      outPathLength: 0
    )
    try await store.saveContact(contact)
    let original = try await makeConnection(store: store, radioID: radioID)
    defer { Task { await original.shutdown() } }

    let message = try await original.messageService.createPendingMessage(text: "Reconnect delivery", to: contact)
    _ = try await store.insertPendingSendAssigningSequence(PendingSendDTO(
      envelope: DirectMessageEnvelope(messageID: message.id, contactID: contact.id),
      radioID: radioID
    ))
    await original.queue.hydrate()

    try await waitUntil("queued DM should reach the radio") {
      await original.sendMessagePackets.count == 1
    }
    let stored = try #require(await store.fetchMessage(id: message.id))
    await original.transport.simulateReceive(messageSentPacket(
      message: stored,
      attempt: 0,
      timeoutMilliseconds: Self.interruptedAckTimeoutMilliseconds
    ))
    try await waitForAckWait(original, messageID: message.id)
    let accepted = try #require(
      try await store.fetchPendingSends(radioID: radioID).first { $0.messageID == message.id }
    )
    #expect(accepted.nextWireAttempt == 1)
    let beforeDisconnect = try #require(await store.fetchMessage(id: message.id))

    await original.session.stop()
    await original.queue.shutdown()
    await original.queue.awaitDrainCompletion()

    let interrupted = try #require(await store.fetchMessage(id: message.id))
    #expect(interrupted.status != .failed)
    #expect(interrupted.timestamp == beforeDisconnect.timestamp)
    #expect(await original.messageService.pendingAckCount == 0)
    #expect(try await store.hasPendingSend(messageID: message.id))

    try await waitUntil("replay should occur in a later wire second") {
      UInt32(Date().timeIntervalSince1970) > beforeDisconnect.timestamp
    }
    let replay = try await makeConnection(store: store, radioID: radioID)
    defer { Task { await replay.shutdown() } }
    await replay.queue.hydrate()
    try await waitUntil("rebuilt queue should send the persisted DM") {
      await replay.sendMessagePackets.count == 1
    }

    let replayedMessage = try #require(await store.fetchMessage(id: message.id))
    #expect(replayedMessage.timestamp == beforeDisconnect.timestamp)
    let replayPacket = try #require(await replay.sendMessagePackets.first)
    #expect(replayPacket == PacketBuilder.sendMessage(
      to: contact.publicKey.prefix(6),
      text: message.text,
      timestamp: Date(timeIntervalSince1970: TimeInterval(beforeDisconnect.timestamp)),
      attempt: 1
    ))
    await replay.transport.simulateReceive(messageSentPacket(
      message: replayedMessage,
      attempt: 1,
      timeoutMilliseconds: Self.interruptedAckTimeoutMilliseconds
    ))
    try await waitForAckWait(replay, messageID: message.id)
    var ackPacket = Data([ResponseCode.ack.rawValue])
    ackPacket.append(expectedAck(message: replayedMessage, attempt: 1))
    await replay.transport.simulateReceive(ackPacket)

    try await waitUntil("delivery should query the current contact path") {
      await replay.transport.sentData.contains { $0.first == CommandCode.getContactByKey.rawValue }
    }
    await replay.session.dispatchForTesting(.error(code: nil))
    await replay.queue.awaitDrainCompletion()

    let delivered = try #require(await store.fetchMessage(id: message.id))
    #expect(delivered.status == .delivered)
    #expect(delivered.timestamp == beforeDisconnect.timestamp)
    #expect(try await store.hasPendingSend(messageID: message.id) == false)
  }

  private func makeConnection(store: PersistenceStore, radioID: UUID) async throws -> ConnectionHarness {
    let transport = MockTransport()
    let session = MeshCoreSession(transport: transport, configuration: SessionConfiguration(defaultTimeout: 5))
    let start = Task { try await session.start() }
    try await waitUntil("session should send app start") {
      await transport.sentData.contains { $0.first == CommandCode.appStart.rawValue }
    }
    await session.dispatchForTesting(.selfInfo(.testSelfInfo(publicKey: Self.senderPublicKey)))
    try await start.value

    let messageService = MessageService(
      session: session,
      dataStore: store,
      contactService: nil,
      config: MessageServiceConfig(triggerPathDiscoveryAfterFlood: false),
      dmSendBudget: { DMSendBudget(directAttempts: 3, floodAttempts: 0) }
    )
    let queue = ChatSendQueueService(
      radioID: radioID,
      dataStore: store,
      messageService: messageService,
      channelService: ChannelService(session: session, dataStore: store, rxLogService: nil),
      reactionService: ReactionService()
    )
    return ConnectionHarness(transport: transport, session: session, messageService: messageService, queue: queue)
  }

  private func waitForAckWait(_ connection: ConnectionHarness, messageID: UUID) async throws {
    let expectedTimeout = Double(Self.interruptedAckTimeoutMilliseconds) / 1000 * 1.2
    try await waitUntil("radio acceptance should advance the retry loop into its ACK wait") {
      let tracking = await connection.messageService.pendingAckForTest(messageID)
      let subscriptions = await connection.session.subscriberCountForTest
      return tracking?.timeout == expectedTimeout && subscriptions == 1
    }
  }

  private func expectedAck(message: MessageDTO, attempt: UInt8) -> Data {
    AckCodeBuilder.expectedAck(
      timestamp: message.timestamp,
      attempt: attempt,
      text: message.text,
      senderPublicKey: Self.senderPublicKey
    )
  }

  private func messageSentPacket(message: MessageDTO, attempt: UInt8, timeoutMilliseconds: UInt32) -> Data {
    var packet = Data([ResponseCode.messageSent.rawValue, 0])
    packet.append(expectedAck(message: message, attempt: attempt))
    withUnsafeBytes(of: timeoutMilliseconds.littleEndian) { packet.append(contentsOf: $0) }
    return packet
  }

  private struct ConnectionHarness {
    let transport: MockTransport
    let session: MeshCoreSession
    let messageService: MessageService
    let queue: ChatSendQueueService

    var sendMessagePackets: [Data] {
      get async {
        await transport.sentData.filter { $0.first == CommandCode.sendMessage.rawValue }
      }
    }

    func shutdown() async {
      await session.stop()
      await queue.shutdown()
      await queue.awaitDrainCompletion()
    }
  }
}
