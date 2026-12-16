import Foundation
@testable import MC1Services
import MeshCore
import Testing

@Suite("Initial queued send admission", .timeLimit(.minutes(1)))
@MainActor
struct ChatSendQueueAdmissionTests {
  private nonisolated static let text = "Initial queued message"
  private nonisolated static let localNodeName = "Local Radio"
  private static let acknowledgementTimeoutMilliseconds: UInt32 = 30000
  private static let originalTimestamp: UInt32 = 1_700_000_000

  @Test(arguments: [false, true])
  func `admission publishes the persisted Message before queue execution`(isChannel: Bool) async throws {
    let fixture = try await Fixture.make()
    let observation = Observation()
    await fixture.store.setPendingSendInsertHandler {
      let published = try #require(await observation.message)
      #expect(try await fixture.store.fetchMessage(id: published.id)?.text == Self.text)
      #expect(try await fixture.store.fetchPendingSends(radioID: fixture.radioID).isEmpty)
      #expect(await fixture.transport.sentData.isEmpty)
    }
    do {
      let result = try await fixture.submit(isChannel: isChannel) { observation.message = $0 }
      await fixture.queue.shutdown()
      guard case let .queued(message) = result else {
        Issue.record("Expected durable queue admission")
        return
      }
      #expect(observation.message?.id == message.id)
      #expect(try await fixture.messages(isChannel: isChannel).map(\.id) == [message.id])
      if !isChannel {
        #expect(try await fixture.store.fetchContact(id: fixture.contact.id)?.lastMessageDate == message.date)
      }
    } catch {
      await fixture.queue.shutdown()
      throw error
    }
  }

  @Test(arguments: [false, true])
  func `foreign Radio IDs reject before creating a Message`(isChannel: Bool) async throws {
    let fixture = try await Fixture.make(recipientRadioID: UUID())
    do {
      _ = try await fixture.submit(isChannel: isChannel)
      Issue.record("Expected admission to reject the unavailable queue")
    } catch ChatSendQueueServiceError.notConnected {
      #expect(try await fixture.messages(isChannel: isChannel).isEmpty)
      #expect(try await fixture.store.fetchPendingSends(radioID: fixture.radioID).isEmpty)
      #expect(try await fixture.store.fetchPendingSends(radioID: fixture.contact.radioID).isEmpty)
    } catch {
      await fixture.queue.shutdown()
      throw error
    }
    await fixture.queue.shutdown()
  }

  @Test(arguments: [false, true])
  func `retirement waits for admission repair and preserves inserted work for hydration`(isChannel: Bool) async throws {
    let fixture = try await Fixture.make()
    let gate = Gate()
    let observation = Observation()
    await fixture.store.setPendingSendInsertHandler { await gate.wait() }
    let admission = Task { try await fixture.submit(isChannel: isChannel) }
    do {
      try await waitUntil("admission should reach pending-send insertion") { gate.arrived }
      let retirement = Task {
        await fixture.queue.shutdown()
        observation.retirementFinished = true
      }
      try await waitUntil("retirement should revoke new admission") { fixture.queue.isRetiredForTesting }
      #expect(!observation.retirementFinished)
      gate.open()
      let result = try await admission.value
      await retirement.value
      guard case let .enqueueFailed(message, error) = result else {
        Issue.record("Text admission must report retirement after saving its Message")
        return
      }
      #expect(error is CancellationError)
      #expect(try await fixture.store.fetchMessage(id: message.id)?.status == .failed)
      let pending = try #require(try await fixture.store.fetchPendingSends(radioID: fixture.radioID).first)
      #expect(pending.messageID == message.id)
      #expect(pending.attemptCount == 0)
      #expect(await fixture.transport.sentData.isEmpty)

    } catch {
      gate.open()
      _ = await admission.result
      await fixture.queue.shutdown()
      throw error
    }
  }

  @Test
  func `a replacement queue records delivery after retirement interrupted initial admission`() async throws {
    let store = try PersistenceStore(modelContainer: PersistenceStore.createContainer(inMemory: true))
    let radio = ConnectionTestRadioTransport()
    let session = MeshCoreSession(transport: radio)
    try await session.start()
    let contact = ContactDTO.testContact()
    try await store.saveContact(contact)
    await radio.setContact(contact.toContactFrame().toMeshContact())
    let original = makeRecoveryQueue(store: store, session: session, radioID: contact.radioID)
    await store.setPendingSendInsertHandler {
      Task { await original.shutdown() }
      try await waitUntil("retirement should interrupt the pending-send write") { original.isRetiredForTesting }
    }

    let message: MessageDTO
    do {
      let admission = try await original.enqueueDirectMessage(text: "Recover initial admission", to: contact)
      await original.shutdown()
      guard case let .enqueueFailed(saved, _) = admission else {
        Issue.record("Expected retirement after Message creation to report an enqueue failure")
        await session.stop()
        return
      }
      message = saved
      #expect(try await store.fetchMessage(id: message.id)?.status == .failed)
      #expect(try await store.fetchPendingSends(radioID: contact.radioID).first?.attemptCount == 0)
    } catch {
      await original.shutdown()
      await session.stop()
      throw error
    }

    await store.setPendingSendInsertHandler(nil)
    let messageService = makeRecoveryMessageService(store: store, session: session)
    await messageService.startEventMonitoring()
    let replacement = makeRecoveryQueue(
      store: store,
      session: session,
      radioID: contact.radioID,
      messageService: messageService
    )
    do {
      await radio.holdSubmissions(for: .sendMessage)
      await replacement.hydrate()
      try await waitUntil("the replacement queue should submit the retained send") {
        await radio.submissionIsHeld(for: .sendMessage)
      }
      let submitted = try #require(try await store.fetchMessage(id: message.id))
      let acknowledgement = AckCodeBuilder.expectedAck(
        timestamp: submitted.timestamp, attempt: 0, text: submitted.text, senderPublicKey: radio.publicKey
      )
      var accepted = Data([ResponseCode.messageSent.rawValue, 0]) + acknowledgement
      withUnsafeBytes(of: Self.acknowledgementTimeoutMilliseconds.littleEndian) { accepted.append(contentsOf: $0) }
      await radio.setResponsePackets(
        for: .sendMessage,
        packets: [accepted, Data([ResponseCode.ack.rawValue]) + acknowledgement]
      )
      await radio.releaseSubmissions(for: .sendMessage)
      await replacement.awaitDrainCompletion()

      let resolved = try await store.fetchMessage(id: message.id)
      #expect(resolved?.status == .delivered)
      #expect(try await !store.hasPendingSend(messageID: message.id))
      #expect(await radio.sentData.filter { $0.first == CommandCode.sendMessage.rawValue }.count == 1)
    } catch {
      await radio.releaseAllGates()
      await replacement.shutdown()
      await messageService.stopEventMonitoring()
      await session.stop()
      throw error
    }
    await replacement.shutdown()
    await messageService.stopEventMonitoring()
    await session.stop()
  }

  @Test
  func `a failed recovery save parks its DM without preventing later hydration`() async throws {
    let fixture = try await RetryFixture.make()
    let interrupted = try #require(fixture.directMessages.first)
    await fixture.store.setPendingSendAttemptSaveFaultInjection { messageID in
      if messageID == interrupted.id { throw CocoaError(.fileWriteUnknown) }
    }

    do {
      await fixture.queue.hydrate()
      try await waitUntil("the failed DM should park while the later channel send completes") {
        guard await fixture.queue.parkedDrainCountForTesting > 0 else { return false }
        guard try await fixture.store.fetchMessage(id: fixture.channelMessage.id)?.status == .sent else { return false }
        return try await !fixture.store.hasPendingSend(messageID: fixture.channelMessage.id)
      }

      let retained = try #require(try await fixture.store.fetchMessage(id: interrupted.id))
      #expect(retained.status == .failed)
      #expect(retained.timestamp == Self.originalTimestamp)
      let pending = try await fixture.store.fetchPendingSends(radioID: fixture.contact.radioID)
      #expect(pending.map(\.messageID) == fixture.directMessages.map(\.id))
      #expect(pending.allSatisfy { $0.attemptCount == 0 && $0.ackDeadline == nil })
      #expect(await fixture.sendFrames(for: .sendMessage).isEmpty)
      #expect(await fixture.sendFrames(for: .sendChannelMessage).count == 1)

      await fixture.store.setPendingSendAttemptSaveFaultInjection(nil)
      fixture.queue.transportDidOpen()
      for (index, message) in fixture.directMessages.enumerated() {
        try await fixture.acknowledge(message, submissionCount: index + 1)
      }
      await fixture.queue.awaitDrainCompletion()

      #expect(try await fixture.store.fetchPendingSends(radioID: fixture.contact.radioID).isEmpty)
      #expect(await fixture.sendFrames(for: .sendMessage).count == fixture.directMessages.count)
      #expect(await fixture.sendFrames(for: .sendChannelMessage).count == 1)
      #expect(!fixture.queue.isRetiredForTesting)
    } catch {
      await fixture.close()
      throw error
    }
    await fixture.close()
  }

  private func makeRecoveryMessageService(store: PersistenceStore, session: MeshCoreSession) -> MessageService {
    MessageService(
      session: session, dataStore: store, contactService: nil,
      config: MessageServiceConfig(triggerPathDiscoveryAfterFlood: false),
      dmSendBudget: { .singleAttempt }
    )
  }

  private func makeRecoveryQueue(
    store: PersistenceStore, session: MeshCoreSession, radioID: UUID, messageService: MessageService? = nil
  ) -> ChatSendQueueService {
    ChatSendQueueService(
      radioID: radioID, dataStore: store,
      messageService: messageService ?? makeRecoveryMessageService(store: store, session: session),
      channelService: ChannelService(session: session, dataStore: store, rxLogService: nil),
      reactionService: ReactionService()
    )
  }

  @MainActor
  private struct RetryFixture {
    let store: PersistenceStore
    let contact: ContactDTO
    let directMessages: [MessageDTO]
    let channelMessage: MessageDTO
    let radio: ConnectionTestRadioTransport
    let session: MeshCoreSession
    let messageService: MessageService
    let queue: ChatSendQueueService

    static func make() async throws -> RetryFixture {
      let store = try PersistenceStore(modelContainer: PersistenceStore.createContainer(inMemory: true))
      let contact = ContactDTO.testContact()
      let channel = ChannelDTO.testChannel(radioID: contact.radioID)
      try await store.saveContact(contact)
      try await store.saveChannel(channel)
      let interrupted = MessageDTO.testDirectMessage(
        radioID: contact.radioID, contactID: contact.id, text: "Interrupted admission",
        timestamp: ChatSendQueueAdmissionTests.originalTimestamp, status: .failed
      )
      let following = MessageDTO.testDirectMessage(
        radioID: contact.radioID, contactID: contact.id, text: "Following DM"
      )
      let channelMessage = MessageDTO.testChannelMessage(
        radioID: channel.radioID, channelIndex: channel.index, text: "Following channel send", status: .pending
      )
      for message in [interrupted, following] {
        try await store.saveMessage(message)
        _ = try await store.insertPendingSendAssigningSequence(PendingSendDTO(
          envelope: DirectMessageEnvelope(messageID: message.id, contactID: contact.id), radioID: contact.radioID
        ))
      }
      try await store.saveMessage(channelMessage)
      _ = try await store.insertPendingSendAssigningSequence(PendingSendDTO(
        envelope: ChannelMessageEnvelope(
          messageID: channelMessage.id, channelIndex: channel.index, isResend: false,
          messageText: channelMessage.text, messageTimestamp: channelMessage.timestamp, localNodeName: nil
        ),
        radioID: channel.radioID
      ))

      let radio = ConnectionTestRadioTransport()
      await radio.setContact(contact.toContactFrame().toMeshContact())
      await radio.setChannel(index: channel.index, name: channel.name, secret: channel.secret)
      await radio.setResponsePackets(for: .sendMessage, packets: [])
      let session = MeshCoreSession(transport: radio)
      try await session.start()
      let messageService = MessageService(
        session: session, dataStore: store, contactService: nil,
        config: MessageServiceConfig(triggerPathDiscoveryAfterFlood: false), dmSendBudget: { .singleAttempt }
      )
      await messageService.startEventMonitoring()
      let queue = ChatSendQueueService(
        radioID: contact.radioID, dataStore: store, messageService: messageService,
        channelService: ChannelService(session: session, dataStore: store, rxLogService: nil),
        reactionService: ReactionService()
      )
      return RetryFixture(
        store: store, contact: contact, directMessages: [interrupted, following], channelMessage: channelMessage,
        radio: radio, session: session, messageService: messageService, queue: queue
      )
    }

    func acknowledge(_ message: MessageDTO, submissionCount: Int) async throws {
      try await waitUntil("the same queue should submit the next retained DM") {
        await sendFrames(for: .sendMessage).count == submissionCount
      }
      let submitted = try #require(try await store.fetchMessage(id: message.id))
      let pending = try #require(try await store.fetchPendingSendsForMessage(messageID: message.id).first)
      #expect(pending.attemptCount == 1)
      #expect(submitted.status == .pending)
      let frames = await sendFrames(for: .sendMessage)
      #expect(frames.last == PacketBuilder.sendMessage(
        to: contact.publicKey.prefix(6), text: submitted.text,
        timestamp: Date(timeIntervalSince1970: TimeInterval(submitted.timestamp)), attempt: 0
      ))

      let acknowledgement = AckCodeBuilder.expectedAck(
        timestamp: submitted.timestamp, attempt: 0, text: submitted.text, senderPublicKey: radio.publicKey
      )
      var accepted = Data([ResponseCode.messageSent.rawValue, 0]) + acknowledgement
      withUnsafeBytes(of: ChatSendQueueAdmissionTests.acknowledgementTimeoutMilliseconds.littleEndian) {
        accepted.append(contentsOf: $0)
      }
      await radio.inject(accepted)
      await radio.inject(Data([ResponseCode.ack.rawValue]) + acknowledgement)
      try await waitUntil("the recovered DM should record delivery") {
        try await store.fetchMessage(id: message.id)?.status == .delivered
      }
    }

    func sendFrames(for command: CommandCode) async -> [Data] {
      await radio.sentData.filter { $0.first == command.rawValue }
    }

    func close() async {
      await session.stop()
      await queue.shutdown()
      await messageService.stopEventMonitoring()
    }
  }

  @MainActor
  private struct Fixture {
    let radioID: UUID
    let store: PersistenceStore
    let contact: ContactDTO
    let channel: ChannelDTO
    let transport: MockTransport
    let queue: ChatSendQueueService

    static func make(recipientRadioID: UUID? = nil) async throws -> Fixture {
      let radioID = UUID()
      let store = try PersistenceStore(modelContainer: PersistenceStore.createContainer(inMemory: true))
      let contact = ContactDTO.testContact(radioID: recipientRadioID ?? radioID)
      let channel = ChannelDTO.testChannel(radioID: recipientRadioID ?? radioID)
      try await store.saveContact(contact)
      try await store.saveChannel(channel)
      let transport = MockTransport()
      let session = MeshCoreSession(transport: transport)
      let queue = ChatSendQueueService(
        radioID: radioID, dataStore: store,
        messageService: MessageService(session: session, dataStore: store, contactService: nil),
        channelService: ChannelService(session: session, dataStore: store, rxLogService: nil),
        reactionService: ReactionService()
      )
      return Fixture(
        radioID: radioID, store: store, contact: contact, channel: channel,
        transport: transport, queue: queue
      )
    }

    func submit(
      isChannel: Bool, onMessageCreated: (@MainActor (MessageDTO) -> Void)? = nil
    ) async throws -> ChatSendAdmission {
      if isChannel {
        return try await queue.enqueueChannelMessage(
          text: ChatSendQueueAdmissionTests.text, to: channel,
          localNodeName: ChatSendQueueAdmissionTests.localNodeName, onMessageCreated: onMessageCreated
        )
      }
      return try await queue.enqueueDirectMessage(
        text: ChatSendQueueAdmissionTests.text, to: contact, onMessageCreated: onMessageCreated
      )
    }

    func messages(isChannel: Bool) async throws -> [MessageDTO] {
      if isChannel {
        return try await store.fetchMessages(radioID: channel.radioID, channelIndex: channel.index)
      }
      return try await store.fetchMessages(contactID: contact.id)
    }
  }

  @MainActor
  private final class Observation {
    var message: MessageDTO?
    var retirementFinished = false
  }

  @MainActor
  private final class Gate {
    var arrived = false
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
      arrived = true
      guard !opened else { return }
      await withCheckedContinuation { continuation = $0 }
    }

    func open() {
      opened = true
      continuation?.resume()
      continuation = nil
    }
  }
}
