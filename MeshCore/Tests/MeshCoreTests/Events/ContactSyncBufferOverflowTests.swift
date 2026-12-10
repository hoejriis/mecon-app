import Foundation
@testable import MeshCore
import MeshCoreTestSupport
import Testing

/// Reproduces the contact-list loss behind the 350-contact scenario failures on hosted CI.
///
/// A Companion streams its whole contact list after one `getContacts` command. A default
/// dispatcher subscription keeps only the newest 100 undelivered events, so a consumer that
/// is held back while more than 100 frames arrive loses the oldest. These tests hold the
/// consumer back deterministically: the dispatcher tests do not iterate the stream until
/// every frame is dispatched, and the session test parks the `getContacts` write, which
/// keeps the sync consumer from starting while the frames are dispatched.
@Suite("Contact sync buffer overflow", .timeLimit(.minutes(1)))
struct ContactSyncBufferOverflowTests {
  private static let contactTotal = 350

  @Test
  func `default subscription held back past 100 frames drops events and returns a short contact list`() async {
    let dispatcher = EventDispatcher()
    let (_, stream) = await dispatcher.subscribeTracked()

    // The consumer is not iterating: every frame lands in the buffer.
    for event in Self.contactReplyEvents(count: Self.contactTotal) {
      await dispatcher.dispatch(event)
    }

    // Start, 350 contacts and end are 352 events; the buffer keeps the newest 100.
    #expect(await dispatcher.droppedEventCount == Self.contactTotal + 2 - 100)

    let reply = await Self.collectReply(from: stream)
    #expect(reply.reportedTotal == nil)
    #expect(reply.contacts.count == 99)
    #expect(reply.contacts.first?.publicKey == Self.publicKey(index: Self.contactTotal - 99))
    #expect(reply.sawEnd)
  }

  @Test
  func `default subscription whose consumer keeps up drops nothing for the same frames`() async {
    let dispatcher = EventDispatcher()
    let (_, stream) = await dispatcher.subscribeTracked()
    var iterator = stream.makeAsyncIterator()
    var accumulator = ContactStreamAccumulator()
    var reportedTotal: Int?
    var sawEnd = false

    // Same 352 frames, but each is taken off the stream before the next arrives.
    for event in Self.contactReplyEvents(count: Self.contactTotal) {
      await dispatcher.dispatch(event)
      switch await iterator.next() {
      case let .contactsStart(count):
        reportedTotal = count
        accumulator.begin(reportedCount: count)
      case let .contact(contact):
        accumulator.append(contact)
      case .contactsEnd:
        sawEnd = true
      default:
        Issue.record("unexpected event")
      }
    }

    #expect(await dispatcher.droppedEventCount == 0)
    #expect(reportedTotal == Self.contactTotal)
    #expect(accumulator.contacts.count == Self.contactTotal)
    #expect(sawEnd)
  }

  @Test
  func `contact sync held back past 100 frames still returns every contact`() async throws {
    let transport = MockTransport()
    let session = MeshCoreSession(transport: transport, clock: TestClock())
    let start = Task { try await session.start() }
    try await waitUntil("app start is written") {
      await transport.sentData.contains { $0.first == CommandCode.appStart.rawValue }
    }
    await transport.simulateReceive(
      Data([ResponseCode.selfInfo.rawValue, 1, 22, 22]) + Data(repeating: 0, count: 54)
    )
    try await start.value

    // The sync subscribes before it writes and starts consuming only after the write
    // returns, so parking the write holds the consumer back.
    await transport.holdNextSend()
    let sync = Task { try await session.getContactsReportingTotal(since: nil) }
    try await waitUntil("getContacts write is parked") {
      await transport.sendIsWaiting
    }
    #expect(await transport.sentData.last?.first == CommandCode.getContacts.rawValue)

    for event in Self.contactReplyEvents(count: Self.contactTotal) {
      await session.dispatchForTesting(event)
    }
    await transport.releaseHeldSend()

    let result = try await sync.value
    #expect(result.reportedTotal == Self.contactTotal)
    #expect(result.contacts.count == Self.contactTotal)
    #expect(Set(result.contacts.map(\.publicKey)).count == Self.contactTotal)
    #expect(await session.dispatcher.droppedEventCount == 0)
    await session.stop()
  }

  // MARK: - Helpers

  private struct Reply {
    var contacts: [MeshContact] = []
    var reportedTotal: Int?
    var sawEnd = false
  }

  /// Reads a contact reply the way the sync consumer does, stopping at the end frame.
  private static func collectReply(from stream: AsyncStream<MeshEvent>) async -> Reply {
    var reply = Reply()
    var accumulator = ContactStreamAccumulator()
    for await event in stream {
      switch event {
      case let .contactsStart(count):
        reply.reportedTotal = count
        accumulator.begin(reportedCount: count)
      case let .contact(contact):
        accumulator.append(contact)
      case .contactsEnd:
        reply.sawEnd = true
        reply.contacts = accumulator.contacts
        return reply
      default:
        continue
      }
    }
    reply.contacts = accumulator.contacts
    return reply
  }

  /// Start, `count` contacts and end, parsed from wire frames.
  private static func contactReplyEvents(count: Int) -> [MeshEvent] {
    var startFrame = Data([ResponseCode.contactStart.rawValue])
    startFrame.appendLittleEndian(UInt32(count))
    var frames = [startFrame]
    for index in 0..<count {
      frames.append(contactFrame(index: index))
    }
    var endFrame = Data([ResponseCode.contactEnd.rawValue])
    endFrame.appendLittleEndian(UInt32(100))
    frames.append(endFrame)
    return frames.map { PacketParser.parse($0) }
  }

  private static func publicKey(index: Int) -> Data {
    var key = Data(repeating: 0x40, count: PacketBuilder.publicKeySize)
    key[0] = UInt8(index & 0xFF)
    key[1] = UInt8((index >> 8) & 0xFF)
    return key
  }

  private static func contactFrame(index: Int) -> Data {
    var frame = Data([ResponseCode.contact.rawValue])
    frame.append(publicKey(index: index))
    frame.append(ContactType.chat.rawValue)
    frame.append(0)
    frame.append(PacketBuilder.floodPathSentinel)
    frame.append(Data(repeating: 0, count: 64))
    frame.append(Data(repeating: 0, count: 32))
    frame.appendLittleEndian(UInt32(0))
    frame.appendLittleEndian(Int32(0))
    frame.appendLittleEndian(Int32(0))
    frame.appendLittleEndian(UInt32(0))
    return frame
  }
}
