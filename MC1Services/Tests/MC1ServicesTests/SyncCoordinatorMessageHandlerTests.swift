import Foundation
@testable import MC1Services
import MeshCoreTestSupport
import Testing

@Suite("SyncCoordinator Message Handler Tests")
@MainActor
struct SyncCoordinatorMessageHandlerTests {
  // MARK: - Test Helpers

  private func createTestDataStore(radioID: UUID) async throws -> PersistenceStore {
    let container = try PersistenceStore.createContainer(inMemory: true)
    let store = PersistenceStore(modelContainer: container)
    let device = DeviceDTO.testDevice(id: radioID, radioID: radioID, nodeName: "TestNode")
    try await store.saveDevice(device)
    return store
  }

  private func createTestServices(
    dataStore: PersistenceStore? = nil,
    radioID: UUID = UUID()
  ) async throws -> (MeshCoreSession, ServiceContainer) {
    let transport = SimulatorMockTransport()
    let session = MeshCoreSession(transport: transport)
    if let dataStore {
      let services = ServiceContainer(session: session, dataStore: dataStore, radioID: radioID)
      return (session, services)
    }
    let services = try await ServiceContainer.forTesting(session: session, radioID: radioID)
    return (session, services)
  }

  // MARK: - parseChannelMessage Tests

  @Test(arguments: [
    ("NodeAlpha: Hello world", "NodeAlpha", "Hello world"),
    ("Node: time is 12:30:00", "Node", "time is 12:30:00"),
    ("just plain text", nil, "just plain text"),
    ("", nil, ""),
    (":", nil, ":"),
    ("  NodeName  :  hello there  ", "NodeName", "hello there"),
    (": some text", nil, ": some text"),
    ("Node🔥: hello", "Node🔥", "hello"),
    ("Ñoño: café time", "Ñoño", "café time"),
    ("NodeName:", nil, "NodeName:")
  ])
  func `parseChannelMessage splits sender and text`(
    raw: String,
    expectedSender: String?,
    expectedText: String
  ) {
    let (sender, text) = SyncCoordinator.parseChannelMessage(raw)
    #expect(sender == expectedSender)
    #expect(text == expectedText)
  }

  // MARK: - Blocked Sender Cache Tests

  @Test
  func `isBlockedSender returns false for empty cache`() async {
    let coordinator = SyncCoordinator()
    let result = await coordinator.isBlockedSender("SomeNode")
    #expect(!result)
  }

  @Test
  func `refreshBlockedContactsCache loads blocked contacts by name`() async throws {
    let coordinator = SyncCoordinator()
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)

    let blockedContact = ContactDTO.testContact(
      radioID: radioID,
      name: "BlockedPerson",
      isBlocked: true
    )
    try await dataStore.saveContact(blockedContact)

    await coordinator.refreshBlockedContactsCache(radioID: radioID, dataStore: dataStore)

    let result = await coordinator.isBlockedSender("BlockedPerson")
    #expect(result, "Blocked contact name should be in cache")
  }

  @Test
  func `refreshBlockedContactsCache does not cache non-blocked contacts`() async throws {
    let coordinator = SyncCoordinator()
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)

    let normalContact = ContactDTO.testContact(
      radioID: radioID,
      name: "NormalPerson",
      isBlocked: false
    )
    try await dataStore.saveContact(normalContact)

    await coordinator.refreshBlockedContactsCache(radioID: radioID, dataStore: dataStore)

    let result = await coordinator.isBlockedSender("NormalPerson")
    #expect(!result, "Non-blocked contact name should not be in cache")
  }

  @Test
  func `refreshBlockedContactsCache replaces previous cache`() async throws {
    let coordinator = SyncCoordinator()
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)

    // First: add a blocked contact
    let contact = ContactDTO.testContact(
      id: UUID(),
      radioID: radioID,
      name: "WasBlocked",
      isBlocked: true
    )
    try await dataStore.saveContact(contact)
    await coordinator.refreshBlockedContactsCache(radioID: radioID, dataStore: dataStore)
    #expect(await coordinator.isBlockedSender("WasBlocked"))

    // Delete the contact and refresh — cache should be empty
    try await dataStore.deleteContact(id: contact.id)
    await coordinator.refreshBlockedContactsCache(radioID: radioID, dataStore: dataStore)
    #expect(await !coordinator.isBlockedSender("WasBlocked"))
  }

  @Test
  func `isBlockedSender returns false for nil name`() async {
    let coordinator = SyncCoordinator()
    let result = await coordinator.isBlockedSender(nil)
    #expect(!result)
  }

  @Test
  func `blockedSenderNames returns snapshot of cached names`() async throws {
    let coordinator = SyncCoordinator()
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)

    let blocked1 = ContactDTO.testContact(radioID: radioID, name: "Blocked1", isBlocked: true)
    let blocked2 = ContactDTO.testContact(radioID: radioID, name: "Blocked2", isBlocked: true)
    try await dataStore.saveContact(blocked1)
    try await dataStore.saveContact(blocked2)

    await coordinator.refreshBlockedContactsCache(radioID: radioID, dataStore: dataStore)

    let names = await coordinator.blockedSenderNames()
    #expect(names.contains("Blocked1"))
    #expect(names.contains("Blocked2"))
  }

  // MARK: - lastHeard mesh-liveness stamps

  @Test
  func `inbound DM stamps contact lastHeard`() async throws {
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)
    let publicKey = Data(repeating: 0xAB, count: 32)
    let contact = ContactDTO.testContact(
      radioID: radioID,
      publicKey: publicKey,
      name: "Peer",
      lastHeardTimestamp: 0
    )
    try await dataStore.saveContact(contact)

    let mockPolling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: dataStore, radioID: radioID)
    let dependencies = services.syncDependencies
      .with(dataStore: dataStore, messagePollingService: mockPolling)

    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(dependencies: dependencies, radioID: radioID)

    let message = ContactMessage(
      senderPublicKeyPrefix: Data(publicKey.prefix(6)),
      pathLength: 0,
      textType: 0,
      senderTimestamp: Date(),
      signature: nil,
      text: "hello mesh",
      snr: nil
    )
    let scope = try #require(await dataStore.captureReceiveScope(radioID: radioID, link: .init()))
    let persisted = try #require(await dataStore.fetchContact(id: contact.id))
    await mockPolling.capturedContactMessageHandler?(message, persisted, .live, scope, nil)

    let updated = try #require(
      await dataStore.fetchContact(radioID: radioID, publicKey: publicKey)
    )
    #expect((updated.lastHeardTimestamp ?? 0) > 0)
  }

  @Test
  func `inbound cliCommand textType is persisted not clamped to plain`() async throws {
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)
    let publicKey = Data(repeating: 0xAB, count: 32)
    let contact = ContactDTO.testContact(
      radioID: radioID,
      publicKey: publicKey,
      name: "Peer"
    )
    try await dataStore.saveContact(contact)

    let mockPolling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: dataStore, radioID: radioID)
    let dependencies = services.syncDependencies
      .with(dataStore: dataStore, messagePollingService: mockPolling)

    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(dependencies: dependencies, radioID: radioID)

    let message = ContactMessage(
      senderPublicKeyPrefix: Data(publicKey.prefix(6)),
      pathLength: 0,
      textType: 0x03,
      senderTimestamp: Date(),
      signature: nil,
      text: "get cad",
      snr: nil
    )
    let scope = try #require(await dataStore.captureReceiveScope(radioID: radioID, link: .init()))
    let persisted = try #require(await dataStore.fetchContact(id: contact.id))
    await mockPolling.capturedContactMessageHandler?(message, persisted, .live, scope, nil)

    let saved = try await dataStore.fetchMessages(contactID: contact.id)
    #expect(saved.count == 1)
    #expect(saved[0].textType == .cliCommand)
  }

  @Test
  func `DM rule drop and replay leave conversation effects untouched`() async throws {
    let radioID = UUID()
    let store = try await createTestDataStore(radioID: radioID)
    let key = Data(repeating: 0xB6, count: 32)
    let inputContact = ContactDTO.testContact(radioID: radioID, publicKey: key, name: "Peer", lastHeardTimestamp: 0)
    try await store.saveContact(inputContact)
    let scope = try #require(await store.captureReceiveScope(radioID: radioID, link: .init()))
    let contact = try #require(await store.fetchContact(id: inputContact.id))
    let polling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: store, radioID: radioID)
    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(
      dependencies: services.syncDependencies.with(dataStore: store, messagePollingService: polling),
      radioID: radioID
    )
    let deliver = try #require(await polling.capturedContactMessageHandler)
    var preference = TextRulesPreference()
    preference.setSelection(.all, for: .directMessage)
    preference.append(.init(phrase: "ALERT", lookIn: .message, match: .contains))

    let arrival = makeDirectArrival("  alert!  ", key: key, timestamp: 50)
    await deliver(arrival, contact, .live, scope, preference)
    await deliver(arrival, contact, .live, scope, nil)

    let entries = try await store.recentlyBlockedMessages()
    #expect(entries.count == 1)
    #expect(entries.first?.body == arrival.text)
    #expect(entries.first?.identity.senderTimestamp == 50)
    #expect(entries.first?.contactID == contact.id)
    #expect(try await store.fetchMessages(contactID: contact.id).isEmpty)
    let current = try #require(await store.fetchContact(id: contact.id))
    #expect(current.unreadCount == 0)
    #expect(current.lastMessageDate == nil)
    #expect(current.lastHeardTimestamp == contact.lastHeardTimestamp)
    #expect(await coordinator.conversationsVersion == 0)

    await deliver(makeDirectArrival("safe", key: key, timestamp: 51), contact, .live, scope, preference)
    #expect(try await store.fetchMessages(contactID: contact.id).map(\.text) == ["safe"])
    #expect(try await store.fetchContact(id: contact.id)?.unreadCount == 1)
    #expect(await coordinator.conversationsVersion == 1)
  }

  @Test
  func `DM short key collision uses current policy and exact saved replay`() async throws {
    let radioID = UUID()
    let store = try await createTestDataStore(radioID: radioID)
    let key = Data(repeating: 0xB7, count: 32)
    let inputContact = ContactDTO.testContact(radioID: radioID, publicKey: key)
    try await store.saveContact(inputContact)
    let scope = try #require(await store.captureReceiveScope(radioID: radioID, link: .init()))
    let contact = try #require(await store.fetchContact(id: inputContact.id))
    let polling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: store, radioID: radioID)
    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(
      dependencies: services.syncDependencies.with(dataStore: store, messagePollingService: polling),
      radioID: radioID
    )
    let deliver = try #require(await polling.capturedContactMessageHandler)
    let first = makeDirectArrival("collision fixture 58777", key: key, timestamp: 50)
    let second = makeDirectArrival("collision fixture 123682", key: key, timestamp: 50)
    let firstKey = DeduplicationKey.contentBased(
      contactID: contact.id, channelIndex: nil, senderNodeName: nil, timestamp: 50, content: first.text
    )
    let secondKey = DeduplicationKey.contentBased(
      contactID: contact.id, channelIndex: nil, senderNodeName: nil, timestamp: 50, content: second.text
    )
    try #require(firstKey == secondKey)

    await deliver(first, contact, .live, scope, nil)
    var preference = TextRulesPreference()
    preference.setSelection(.all, for: .directMessage)
    preference.append(.init(phrase: "collision", lookIn: .message, match: .contains))
    await deliver(second, contact, .live, scope, preference)
    await deliver(first, contact, .live, scope, preference)
    #expect(try await store.fetchMessages(contactID: contact.id).map(\.text) == [first.text])
    #expect(try await store.recentlyBlockedMessages().map(\.body) == [second.text])
  }

  @Test
  func `removed Contact authority cannot write after same ID is restored`() async throws {
    let radioID = UUID()
    let store = try await createTestDataStore(radioID: radioID)
    let key = Data(repeating: 0xB8, count: 32)
    let inputContact = ContactDTO.testContact(radioID: radioID, publicKey: key)
    try await store.saveContact(inputContact)
    let scope = try #require(await store.captureReceiveScope(radioID: radioID, link: .init()))
    let captured = try #require(await store.fetchContact(id: inputContact.id))
    let polling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: store, radioID: radioID)
    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(
      dependencies: services.syncDependencies.with(dataStore: store, messagePollingService: polling),
      radioID: radioID
    )
    let deliver = try #require(await polling.capturedContactMessageHandler)
    try await store.deleteContact(id: captured.id)
    try await store.saveContact(inputContact)
    let restored = try #require(await store.fetchContact(id: captured.id))
    try #require(restored.textRulesID != captured.textRulesID)
    var preference = TextRulesPreference()
    preference.setSelection(.all, for: .directMessage)
    preference.append(.init(phrase: "alert", lookIn: .message, match: .contains))

    await deliver(makeDirectArrival("alert", key: key, timestamp: 50), captured, .live, scope, preference)
    await deliver(makeDirectArrival("safe", key: key, timestamp: 51), captured, .live, scope, preference)
    #expect(try await store.fetchMessages(contactID: captured.id).isEmpty)
    #expect(try await store.recentlyBlockedMessages().isEmpty)
    #expect(await coordinator.conversationsVersion == 0)
  }

  @Test
  func `DM sender rule suppresses reactions while existing Contact block keeps ordinary history`() async throws {
    let radioID = UUID()
    let store = try await createTestDataStore(radioID: radioID)
    let key = Data(repeating: 0xB9, count: 32)
    let inputContact = ContactDTO.testContact(radioID: radioID, publicKey: key, name: "Peer")
    try await store.saveContact(inputContact)
    let scope = try #require(await store.captureReceiveScope(radioID: radioID, link: .init()))
    let contact = try #require(await store.fetchContact(id: inputContact.id))
    let polling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: store, radioID: radioID)
    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(
      dependencies: services.syncDependencies.with(dataStore: store, messagePollingService: polling),
      radioID: radioID
    )
    let deliver = try #require(await polling.capturedContactMessageHandler)
    let target = MessageDTO.testDirectMessage(radioID: radioID, contactID: contact.id, text: "Ready")
    try await store.saveMessage(target)
    let reaction = services.reactionService.buildDMReactionText(
      emoji: "👍", targetText: target.text, targetTimestamp: target.timestamp
    )
    let arrival = makeDirectArrival(reaction, key: key, timestamp: target.timestamp)
    var preference = TextRulesPreference()
    preference.setSelection(.all, for: .directMessage)
    preference.append(.init(phrase: "Peer", lookIn: .sender, match: .wholeField))
    await deliver(arrival, contact, .live, scope, preference)
    #expect(try await store.fetchReactions(for: target.id).isEmpty)
    #expect(try await store.recentlyBlockedMessages().isEmpty)

    await deliver(arrival, contact, .live, scope, nil)
    #expect(try await store.fetchReactions(for: target.id).map(\.emoji) == ["👍"])

    _ = try await store.updateContactLocalPreferences(
      contactID: contact.id, nickname: .unchanged, isBlocked: true, isFavorite: nil, clearRemoteCLI: false
    )
    await deliver(makeDirectArrival("ordinary body", key: key, timestamp: 60), contact, .live, scope, preference)
    #expect(try await store.recentlyBlockedMessages().isEmpty)
    #expect(try await store.fetchMessages(contactID: contact.id).contains { $0.text == "ordinary body" })
    #expect(try await store.fetchContact(id: contact.id)?.unreadCount == 0)
  }

  private func makeDirectArrival(_ text: String, key: Data, timestamp: UInt32) -> ContactMessage {
    ContactMessage(
      senderPublicKeyPrefix: Data(key.prefix(6)),
      pathLength: 0,
      textType: 0,
      senderTimestamp: Date(timeIntervalSince1970: TimeInterval(timestamp)),
      signature: nil,
      text: text,
      snr: nil
    )
  }

  @Test
  func `cli data from a chat contact does not reach admin handlers`() async throws {
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)
    let mockPolling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: dataStore, radioID: radioID)
    let hits = CLIHandlerHits()
    await services.repeaterAdminService.setCLIHandler { _, _ in
      await hits.recordRepeater()
    }
    await services.roomAdminService.setCLIHandler { _, _ in
      await hits.recordRoom()
    }

    let dependencies = services.syncDependencies
      .with(dataStore: dataStore, messagePollingService: mockPolling)
    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(dependencies: dependencies, radioID: radioID)

    let message = ContactMessage(
      senderPublicKeyPrefix: Data(repeating: 0xAB, count: 6),
      pathLength: 0,
      textType: 0x01,
      senderTimestamp: Date(),
      signature: nil,
      text: "ok",
      snr: nil
    )
    let chat = ContactDTO.testContact(radioID: radioID, name: "Peer")
    await mockPolling.capturedCLIMessageHandler?(message, chat)
    #expect(await hits.repeater == 0)
    #expect(await hits.room == 0)

    let repeater = ContactDTO.testContact(
      radioID: radioID,
      name: "Relay",
      typeRawValue: ContactType.repeater.rawValue
    )
    await mockPolling.capturedCLIMessageHandler?(message, repeater)
    #expect(await hits.repeater == 1)
    #expect(await hits.room == 0)
  }

  @Test
  func `inbound channel message does not stamp lastHeard on a contact`() async throws {
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)
    let publicKey = Data(repeating: 0xCD, count: 32)
    let contact = ContactDTO.testContact(
      radioID: radioID,
      publicKey: publicKey,
      name: "ChannelPeer",
      lastHeardTimestamp: 0
    )
    try await dataStore.saveContact(contact)

    let mockPolling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: dataStore, radioID: radioID)
    let dependencies = services.syncDependencies
      .with(dataStore: dataStore, messagePollingService: mockPolling)

    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(dependencies: dependencies, radioID: radioID)

    let channelMessage = ChannelMessage(
      channelIndex: 0,
      pathLength: 0,
      textType: 0,
      senderTimestamp: Date(),
      text: "ChannelPeer: hello channel",
      snr: nil
    )
    let scope = try #require(await dataStore.captureReceiveScope(radioID: radioID, link: .init()))
    await mockPolling.capturedChannelMessageHandler?(channelMessage, nil, .live, scope, nil, .now)

    let updated = try #require(
      await dataStore.fetchContact(radioID: radioID, publicKey: publicKey)
    )
    #expect((updated.lastHeardTimestamp ?? 0) == 0)
  }

  // MARK: - Live receive region propagation

  @Test(.timeLimit(.minutes(1)))
  func `channel arrival cannot cross a retired receive scope`() async throws {
    let radioID = UUID()
    let store = try await createTestDataStore(radioID: radioID)
    let radio = try #require(await store.fetchDevice(radioID: radioID))
    let lifetime = ReceiveScope.Lifetime()
    let mesh = MockMeshCoreSession()
    let poller = MessagePollingService(
      session: mesh, dataStore: store, receiveLifetime: lifetime
    )
    let mockPolling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: store, radioID: radioID)
    let dependencies = services.syncDependencies.with(dataStore: store, messagePollingService: mockPolling)
    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(dependencies: dependencies, radioID: radioID)
    let handler = try #require(await mockPolling.capturedChannelMessageHandler)

    let (captured, capture) = AsyncStream<ReceiveScope>.makeStream()
    let (released, release) = AsyncStream<Void>.makeStream()
    await poller.setChannelMessageHandler { message, channel, context, scope, preference, arrivedAt in
      if message.text == "Peer: before erase" {
        capture.yield(scope)
        var iterator = released.makeAsyncIterator()
        _ = await iterator.next()
      }
      await handler(message, channel, context, scope, preference, arrivedAt)
    }
    await poller.startMessageEventMonitoring(radioID: radioID)
    try await waitUntil("poller did not subscribe") { await mesh.eventSubscriptionCount == 1 }
    let stamp = Date()
    await mesh.yieldEvent(.channelMessageReceived(ChannelMessage(
      channelIndex: 0, pathLength: 0, textType: 0, senderTimestamp: stamp, text: "Peer: before erase", snr: nil
    )))
    var captureIterator = captured.makeAsyncIterator()
    let oldScope = try #require(await captureIterator.next())

    _ = try await store.beginRadioErase(radio)
    try await store.cancelRadioErase(radioID: radioID)
    #expect(!oldScope.isCurrent)
    let lateWrite = MessageDTO.testChannelMessage(radioID: radioID, channelIndex: 0, text: "Before erase")
    #expect(try await store.saveReceivedChannelMessage(lateWrite, scope: oldScope, conversationID: nil) == false)

    release.finish()
    await mesh.yieldEvent(.channelMessageReceived(ChannelMessage(
      channelIndex: 0, pathLength: 0, textType: 0, senderTimestamp: stamp, text: "Peer: after cancellation", snr: nil
    )))
    try await waitUntil("fresh channel arrival was not published") {
      await coordinator.conversationsVersion == 1
    }
    #expect(try await store.fetchMessages(radioID: radioID, channelIndex: 0).map(\.text) == ["after cancellation"])

    await poller.stopMessageEventMonitoring()
    await mesh.finishEventStreams()
  }

  @Test
  func `live channel receive with undecryptable RX does not copy regionScope onto Message`() async throws {
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)
    let channelIndex: UInt8 = 0
    // Dummy 0x88 payload cannot re-decrypt, so DeduplicationKey matching misses.
    let senderTimestamp: UInt32 = 1_704_000_500

    let parsed = ParsedRxLogData(
      snr: 5,
      rssi: -80,
      rawPayload: Data([0x10, 0x20, 0x30]),
      routeType: .flood,
      payloadType: .groupText,
      payloadVersion: 0,
      payloadTypeBits: 5,
      transportCode: nil,
      pathLength: 0,
      pathNodes: [],
      packetPayload: Data([0xAA, 0xBB, 0xCC])
    )
    let rxEntry = RxLogEntryDTO(
      radioID: radioID,
      from: parsed,
      channelIndex: channelIndex,
      channelName: "Public",
      decryptStatus: .success,
      senderTimestamp: senderTimestamp,
      regionScope: "Germany",
      regionScopeMatches: ["Germany"]
    )
    try await dataStore.saveRxLogEntry(rxEntry)

    let mockPolling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: dataStore, radioID: radioID)
    let dependencies = services.syncDependencies
      .with(dataStore: dataStore, messagePollingService: mockPolling)

    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(dependencies: dependencies, radioID: radioID)

    let channelMessage = ChannelMessage(
      channelIndex: channelIndex,
      pathLength: 0,
      textType: 0,
      senderTimestamp: Date(timeIntervalSince1970: TimeInterval(senderTimestamp)),
      text: "NodeAlpha: region scope test",
      snr: nil
    )
    let scope = try #require(await dataStore.captureReceiveScope(radioID: radioID, link: .init()))
    await mockPolling.capturedChannelMessageHandler?(channelMessage, nil, .live, scope, nil, .now)

    let saved = try await dataStore.fetchMessages(radioID: radioID, channelIndex: channelIndex)
    let message = try #require(saved.first)
    #expect(message.regionScope == nil)
    #expect(message.regionScopeMatches.isEmpty)
  }

  // MARK: - Incoming extra-path harvest and duplicate backstop

  @Test
  func `channel save with undecryptable RX harvests no extras and still broadcasts`() async throws {
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)
    let channelIndex: UInt8 = 0
    let senderTimestamp: UInt32 = 1_704_000_700
    let pathA: [UInt8] = [0xA1]
    let pathB: [UInt8] = [0xB2]
    let earlier = Date(timeIntervalSince1970: TimeInterval(senderTimestamp))
    try await dataStore.saveRxLogEntry(makeGroupTextRX(
      radioID: radioID,
      channelIndex: channelIndex,
      senderTimestamp: senderTimestamp,
      pathNodes: pathA,
      receivedAt: earlier
    ))
    try await dataStore.saveRxLogEntry(makeGroupTextRX(
      radioID: radioID,
      channelIndex: channelIndex,
      senderTimestamp: senderTimestamp,
      pathNodes: pathB,
      receivedAt: earlier.addingTimeInterval(1)
    ))

    let heardRepeatsService = HeardRepeatsService(dataStore: dataStore)
    await heardRepeatsService.configure(radioID: radioID)
    let mockPolling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: dataStore, radioID: radioID)
    let dependencies = services.syncDependencies.with(
      dataStore: dataStore,
      messagePollingService: mockPolling,
      heardRepeatsService: heardRepeatsService
    )
    let coordinator = SyncCoordinator()
    let events = coordinator.dataEventBroadcaster.subscribe()
    await coordinator.wireMessageHandlers(dependencies: dependencies, radioID: radioID)

    let scope = try #require(await dataStore.captureReceiveScope(radioID: radioID, link: .init()))
    await mockPolling.capturedChannelMessageHandler?(
      ChannelMessage(
        channelIndex: channelIndex,
        pathLength: 1,
        textType: 0,
        senderTimestamp: Date(timeIntervalSince1970: TimeInterval(senderTimestamp)),
        text: "NodeAlpha: harvest broadcast",
        snr: nil
      ),
      nil,
      .live, scope, nil, .now
    )

    let saved = try await dataStore.fetchMessages(radioID: radioID, channelIndex: channelIndex)
    #expect(saved.count == 1)
    #expect(saved.first?.heardRepeats == 0)
    let extras = try await dataStore.fetchMessageRepeats(messageID: #require(saved.first?.id))
    #expect(extras.isEmpty)

    var iterator = events.makeAsyncIterator()
    var broadcast: MessageDTO?
    for _ in 0..<8 {
      guard let event = await iterator.next() else { break }
      if case let .channelMessageReceived(message, _, _) = event {
        broadcast = message
        break
      }
    }
    #expect(broadcast?.heardRepeats == 0)
  }

  @Test
  func `duplicate channel receive with unknown path does not save a second message`() async throws {
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)
    let channel = ChannelDTO.testChannel(radioID: radioID, index: 0)
    try await dataStore.saveChannel(channel)
    let channelIndex: UInt8 = 0
    let senderTimestamp: UInt32 = 1_704_000_800
    let pathA = Data([0xA1])
    let key = DeduplicationKey.contentBased(
      contactID: nil,
      channelIndex: channelIndex,
      senderNodeName: "NodeAlpha",
      timestamp: senderTimestamp,
      content: "dup path"
    )
    var existing = MessageDTO.testChannelMessage(
      radioID: radioID,
      channelIndex: channelIndex,
      text: "dup path",
      timestamp: senderTimestamp,
      direction: .incoming,
      pathLength: 1,
      senderNodeName: "NodeAlpha",
      heardRepeats: 0
    )
    existing.pathNodes = pathA
    existing.deduplicationKey = key
    try await dataStore.saveMessage(existing)
    try await dataStore.saveRxLogEntry(makeGroupTextRX(
      radioID: radioID,
      channelIndex: channelIndex,
      senderTimestamp: senderTimestamp,
      pathNodes: [0xB2]
    ))

    let heardRepeatsService = HeardRepeatsService(dataStore: dataStore)
    await heardRepeatsService.configure(radioID: radioID)
    let mockPolling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: dataStore, radioID: radioID)
    let dependencies = services.syncDependencies.with(
      dataStore: dataStore,
      messagePollingService: mockPolling,
      heardRepeatsService: heardRepeatsService
    )
    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(dependencies: dependencies, radioID: radioID)

    let scope = try #require(await dataStore.captureReceiveScope(radioID: radioID, link: .init()))
    await mockPolling.capturedChannelMessageHandler?(
      ChannelMessage(
        channelIndex: channelIndex,
        pathLength: 1,
        textType: 0,
        senderTimestamp: Date(timeIntervalSince1970: TimeInterval(senderTimestamp)),
        text: "NodeAlpha: dup path",
        snr: nil
      ),
      channel,
      .live, scope, nil, .now
    )

    let saved = try await dataStore.fetchMessages(radioID: radioID, channelIndex: channelIndex)
    #expect(saved.count == 1)
    #expect(saved.first?.id == existing.id)
    let repeats = try await dataStore.fetchMessageRepeats(messageID: existing.id)
    #expect(repeats.count == 0)
    let updated = try #require(await dataStore.fetchMessage(id: existing.id))
    #expect(updated.heardRepeats == 0)
    let unread = try #require(await dataStore.fetchChannel(id: channel.id))
    #expect(unread.unreadCount == 0)
  }

  @Test
  func `same-path duplicate channel receive inserts nothing`() async throws {
    let radioID = UUID()
    let dataStore = try await createTestDataStore(radioID: radioID)
    let channelIndex: UInt8 = 0
    let senderTimestamp: UInt32 = 1_704_000_900
    let pathA: [UInt8] = [0xA1]
    let key = DeduplicationKey.contentBased(
      contactID: nil,
      channelIndex: channelIndex,
      senderNodeName: "NodeAlpha",
      timestamp: senderTimestamp,
      content: "same path"
    )
    var existing = MessageDTO.testChannelMessage(
      radioID: radioID,
      channelIndex: channelIndex,
      text: "same path",
      timestamp: senderTimestamp,
      direction: .incoming,
      pathLength: 1,
      senderNodeName: "NodeAlpha"
    )
    existing.pathNodes = Data(pathA)
    existing.deduplicationKey = key
    try await dataStore.saveMessage(existing)
    try await dataStore.saveRxLogEntry(makeGroupTextRX(
      radioID: radioID,
      channelIndex: channelIndex,
      senderTimestamp: senderTimestamp,
      pathNodes: pathA
    ))

    let heardRepeatsService = HeardRepeatsService(dataStore: dataStore)
    let mockPolling = MockMessagePollingService()
    let (_, services) = try await createTestServices(dataStore: dataStore, radioID: radioID)
    let dependencies = services.syncDependencies.with(
      dataStore: dataStore,
      messagePollingService: mockPolling,
      heardRepeatsService: heardRepeatsService
    )
    let coordinator = SyncCoordinator()
    await coordinator.wireMessageHandlers(dependencies: dependencies, radioID: radioID)

    let scope = try #require(await dataStore.captureReceiveScope(radioID: radioID, link: .init()))
    await mockPolling.capturedChannelMessageHandler?(
      ChannelMessage(
        channelIndex: channelIndex,
        pathLength: 1,
        textType: 0,
        senderTimestamp: Date(timeIntervalSince1970: TimeInterval(senderTimestamp)),
        text: "NodeAlpha: same path",
        snr: nil
      ),
      nil,
      .live, scope, nil, .now
    )

    #expect(try await dataStore.fetchMessages(radioID: radioID, channelIndex: channelIndex).count == 1)
    #expect(try await dataStore.fetchMessageRepeats(messageID: existing.id).isEmpty)
    #expect(try await dataStore.fetchMessage(id: existing.id)?.heardRepeats == 0)
  }

  @Test
  func `Channel reaction matches a stored message older than five minutes`() async throws {
    let radioID = UUID()
    let (_, services) = try await createTestServices(radioID: radioID)
    defer { Task { await services.tearDown() } }

    let channelIndex: UInt8 = 0
    let senderNodeName = "Contact"
    let oldTimestamp: UInt32 = 1_700_000_000
    let message = MessageDTO.testChannelMessage(
      radioID: radioID,
      channelIndex: channelIndex,
      text: "Old channel message",
      timestamp: oldTimestamp,
      createdAt: Date(timeIntervalSince1970: TimeInterval(oldTimestamp)),
      direction: .incoming,
      status: .delivered,
      senderNodeName: senderNodeName
    )
    try await services.dataStore.saveMessage(message)

    let reactionText = services.reactionService.buildReactionText(
      emoji: "👍",
      targetSender: senderNodeName,
      targetText: message.text,
      targetTimestamp: message.reactionTimestamp
    )
    let consumed = await SyncCoordinator().handleChannelReaction(
      text: reactionText,
      channelIndex: channelIndex,
      senderNodeName: "Reactor",
      selfNodeName: "Local",
      radioID: radioID,
      dependencies: services.syncDependencies
    )

    #expect(consumed)
    #expect(try await services.dataStore.fetchReactions(for: message.id).count == 1)
  }

  private func makeGroupTextRX(
    radioID: UUID,
    channelIndex: UInt8,
    senderTimestamp: UInt32,
    pathNodes: [UInt8],
    receivedAt: Date = Date()
  ) -> RxLogEntryDTO {
    let parsed = ParsedRxLogData(
      snr: 5,
      rssi: -80,
      rawPayload: Data([0x10, 0x20, 0x30]),
      routeType: .flood,
      payloadType: .groupText,
      payloadVersion: 0,
      payloadTypeBits: 5,
      transportCode: nil,
      pathLength: UInt8(pathNodes.count),
      pathNodes: pathNodes,
      packetPayload: Data([0xAA, 0xBB, 0xCC])
    )
    return RxLogEntryDTO(
      radioID: radioID,
      receivedAt: receivedAt,
      from: parsed,
      channelIndex: channelIndex,
      channelName: "Public",
      decryptStatus: .success,
      senderTimestamp: senderTimestamp
    )
  }
}

private actor CLIHandlerHits {
  var repeater = 0
  var room = 0

  func recordRepeater() {
    repeater += 1
  }

  func recordRoom() {
    room += 1
  }
}

// MARK: - SyncDependencies test helpers

extension SyncDependencies {
  /// Copy with a different data store and message polling service for tests.
  func with(
    dataStore: any PersistenceStoreProtocol,
    messagePollingService: any MessagePollingServiceProtocol,
    heardRepeatsService: HeardRepeatsService? = nil
  ) -> SyncDependencies {
    SyncDependencies(
      dataStore: dataStore,
      contactService: contactService,
      channelService: channelService,
      messagePollingService: messagePollingService,
      notificationService: notificationService,
      reactionService: reactionService,
      advertisementService: advertisementService,
      rxLogService: rxLogService,
      heardRepeatsService: heardRepeatsService ?? self.heardRepeatsService,
      roomServerService: roomServerService,
      roomAdminService: roomAdminService,
      repeaterAdminService: repeaterAdminService,
      appStateProvider: appStateProvider,
      startEventMonitoring: startEventMonitoring,
      exportPrivateKey: exportPrivateKey
    )
  }
}
