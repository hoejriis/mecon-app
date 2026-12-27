import Foundation
@testable import MC1
import MC1Services
import MECONReaderAPI
import Testing

/// Synthetic accounts, keys and text only. These test the glue that builds the reconciler's
/// inputs; merging itself is tested in the MECONReaderAPI package.
private enum Fixture {
  static let account = AccountScope(host: "reader.example.invalid", userID: "usr_alice")
  static let otherAccount = AccountScope(host: "reader.example.invalid", userID: "usr_carol")
  static let linked = Date(timeIntervalSince1970: 1_800_000_000)
  static let peer = Target(kind: .contact, id: "cnt_peer")
  /// The Companion's key; the identity's prefix is its first three bytes.
  static let companionKey = Data([0xAB, 0x12, 0xCD, 0x34, 0x56, 0x78])
  static let destination = LocalDestination.contact(publicKey: Data(repeating: 0x42, count: 32))

  static func at(_ seconds: TimeInterval) -> Date {
    linked.addingTimeInterval(seconds)
  }

  static func iso(_ date: Date) -> String {
    date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
  }

  static func identity(prefix: String = "ab12cd") throws -> Identity {
    try JSONDecoder().decode(Identity.self, from: JSONSerialization.data(withJSONObject: [
      "id": "idn_alice", "display_name": "Synthetic", "public_key_prefix": prefix,
      "device_id": "dev_synthetic", "can_send": true,
    ] as [String: Any]))
  }

  static func conversation() throws -> MECONReaderAPI.Conversation {
    try JSONDecoder().decode(MECONReaderAPI.Conversation.self, from: JSONSerialization.data(withJSONObject: [
      "id": "cnv_1", "identity_id": "idn_alice", "target": ["kind": "contact", "id": "cnt_peer"],
      "title": "Synthetic peer", "unread_count": 0, "last_activity_at": iso(linked),
    ] as [String: Any]))
  }

  static func message(_ id: String, _ text: String, at seconds: TimeInterval,
                      packetHash: String? = nil) throws -> MECONReaderAPI.Message {
    var json: [String: Any] = [
      "message_id": id, "conversation_id": "cnv_1", "identity_id": "idn_alice", "direction": "inbound",
      "source_path": "backend", "observed_at": iso(at(seconds)), "content": ["kind": "text", "text": text],
    ]
    if let packetHash { json["packet_hash"] = packetHash }
    return try JSONDecoder().decode(MECONReaderAPI.Message.self, from: JSONSerialization.data(withJSONObject: json))
  }

  static func stored(_ text: String, at seconds: TimeInterval, outgoing: Bool = false,
                     readerPacketHash: String? = nil) -> MessageDTO {
    MessageDTO(
      id: UUID(), radioID: UUID(), contactID: UUID(), channelIndex: nil, text: text, timestamp: 1,
      createdAt: at(seconds), direction: outgoing ? .outgoing : .incoming, status: outgoing ? .sent : .delivered,
      textType: .plain, ackCode: nil, pathLength: 2, snr: 6.5, senderKeyPrefix: nil, senderNodeName: "Peer",
      isRead: false, replyToID: nil, roundTripTime: nil, heardRepeats: 0, retryAttempt: 0, maxRetryAttempts: 0,
      senderTimestamp: 1_799_999_990, readerPacketHash: readerPacketHash
    )
  }

  static var mapped: LocalMapping {
    .mapped(destination)
  }

  static func run(companion: Data? = companionKey, identity: Identity? = nil, integratedAt: Date? = linked,
                  mapping: LocalMapping? = mapped, local: [MessageDTO],
                  history: [MECONReaderAPI.Message] = []) throws -> ReconciledTimeline {
    let held = try identity ?? Self.identity()
    return try BackendReconciliation.timeline(
      conversation: conversation(), account: account, integratedAt: integratedAt, history: history,
      authority: BackendReconciliation.authority(companionKey: companion, identity: held, account: account),
      mapping: mapping, local: local
    )
  }
}

@Suite("Backend reconciliation glue")
struct BackendReconciliationTests {
  @Test
  func `a Companion that holds the identity is assigned to this account and identity`() throws {
    let authority = try BackendReconciliation.authority(
      companionKey: Fixture.companionKey, identity: Fixture.identity(), account: Fixture.account
    )
    #expect(authority == .assigned(account: Fixture.account, identityID: "idn_alice"))
  }

  @Test
  func `a Companion with another key, none, or no identity is unassigned`() throws {
    let other = Data([0x01, 0x02, 0x03, 0x04])
    let held = try Fixture.identity()
    #expect(BackendReconciliation.authority(companionKey: other, identity: held, account: Fixture.account) == .unassigned)
    #expect(BackendReconciliation.authority(companionKey: nil, identity: held, account: Fixture.account) == .unassigned)
    #expect(BackendReconciliation.authority(companionKey: Fixture.companionKey, identity: nil, account: Fixture.account) == .unassigned)
  }

  @Test
  func `a key prefix shorter than six digits never assigns a Companion`() throws {
    let short = try Fixture.identity(prefix: "ab12")
    #expect(BackendReconciliation.authority(companionKey: Fixture.companionKey, identity: short, account: Fixture.account) == .unassigned)
    let two = try Fixture.identity(prefix: "ab")
    #expect(BackendReconciliation.authority(companionKey: Fixture.companionKey, identity: two, account: Fixture.account) == .unassigned)
  }

  @Test
  func `only received messages become local receptions, with their evidence`() throws {
    let received = Fixture.stored("hello", at: 10)
    let sent = Fixture.stored("mine", at: 11, outgoing: true)
    let authority = CompanionAuthority.assigned(account: Fixture.account, identityID: "idn_alice")
    let receptions = BackendReconciliation.receptions([received, sent], authority: authority, target: Fixture.peer)
    #expect(receptions.count == 1)
    let reception = try #require(receptions.first)
    #expect(reception.localID == received.id.uuidString)
    #expect(reception.direction == .inbound)
    #expect(reception.destination == Fixture.peer)
    #expect(reception.receivedAt == Fixture.at(10))
    #expect(reception.senderLabel == "Peer")
    #expect(reception.path == LocalPathEvidence(pathLength: 2, snr: 6.5))
    #expect(reception.packetHash == nil)
  }

  @Test
  func `an eligible message after integration is in the timeline with companion evidence`() throws {
    let local = Fixture.stored("hello", at: 10)
    let timeline = try Fixture.run(local: [local])
    #expect(timeline.entries.map(\.text) == ["hello"])
    #expect(timeline.entries.first?.localIDs == [local.id.uuidString])
    #expect(timeline.entries.first?.hasCompanionCopy == true)
    #expect(timeline.exclusions.isEmpty)
  }

  @Test
  func `a message from before integration is not imported`() throws {
    let timeline = try Fixture.run(local: [Fixture.stored("old", at: -1), Fixture.stored("new", at: 0)])
    #expect(timeline.entries.map(\.text) == ["new"])
    #expect(timeline.exclusions.map(\.reason) == [.beforeIntegration])
  }

  @Test
  func `without an integration time nothing local is imported`() throws {
    let timeline = try Fixture.run(integratedAt: nil, local: [Fixture.stored("hello", at: 10)])
    #expect(timeline.entries.isEmpty)
    #expect(timeline.exclusions.map(\.reason) == [.beforeIntegration])
  }

  @Test
  func `an unassigned Companion's messages never enter the conversation`() throws {
    let timeline = try Fixture.run(companion: Data([0x01, 0x02, 0x03, 0x04]), local: [Fixture.stored("private", at: 10)])
    #expect(timeline.entries.isEmpty)
    #expect(timeline.exclusions.map(\.reason) == [.unassignedCompanion])
  }

  @Test
  func `a target that maps to no contact or channel imports nothing`() throws {
    let refused = LocalMapping.refused(.contactNotOnDevice)
    for mapping in [refused, nil] {
      let timeline = try Fixture.run(mapping: mapping, local: [Fixture.stored("elsewhere", at: 10)])
      #expect(timeline.entries.isEmpty)
      #expect(timeline.exclusions.map(\.reason) == [.otherDestination])
    }
  }

  @Test
  func `the Backend history stays and a local copy with the same text is its own entry`() throws {
    // No packet hash on an inbound local copy, so nothing correlates: never merged on text.
    let history = try [Fixture.message("msg_1", "same", at: 5)]
    let timeline = try Fixture.run(local: [Fixture.stored("same", at: 6)], history: history)
    #expect(timeline.entries.map(\.id).first == "backend:msg_1")
    #expect(timeline.entries.count == 2)
    #expect(timeline.entries.first?.hasCompanionCopy == false)
  }

  @Test
  func `a local reception carries the message's contract packet hash`() {
    let authority = CompanionAuthority.assigned(account: Fixture.account, identityID: "idn_alice")
    let hashed = Fixture.stored("hello", at: 10, readerPacketHash: "7513DB074D65C222")
    let receptions = BackendReconciliation.receptions([hashed], authority: authority, target: Fixture.peer)
    #expect(receptions.first?.packetHash == "7513DB074D65C222")
  }

  @Test
  func `a local copy with the Backend copy's packet hash joins it`() throws {
    let history = try [Fixture.message("msg_1", "same", at: 5, packetHash: "7513DB074D65C222")]
    let local = Fixture.stored("same", at: 6, readerPacketHash: "7513DB074D65C222")
    let timeline = try Fixture.run(local: [local], history: history)
    #expect(timeline.entries.count == 1)
    #expect(timeline.entries.first?.backendMessageID == "msg_1")
    #expect(timeline.entries.first?.localIDs == [local.id.uuidString])
    #expect(timeline.entries.first?.correlations == [.packetHash])
  }

  @Test
  func `a local copy with a different packet hash stays its own entry`() throws {
    let history = try [Fixture.message("msg_1", "same", at: 5, packetHash: "7513DB074D65C222")]
    let local = Fixture.stored("same", at: 6, readerPacketHash: "5353B646009147A1")
    let timeline = try Fixture.run(local: [local], history: history)
    #expect(timeline.entries.count == 2)
    let noneJoined = timeline.entries.allSatisfy(\.correlations.isEmpty)
    #expect(noneJoined)
  }

  @Test
  func `the integration store keeps the first link time per account and forgets on request`() throws {
    let name = "BackendReconciliationTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = BackendIntegrationStore(defaults: defaults)
    let scope = OfflineCacheScope.host("reader.example.invalid", userID: "usr_alice")
    let other = OfflineCacheScope.host("reader.example.invalid", userID: "usr_carol")
    #expect(store.integratedAt(scope) == nil)
    #expect(store.recordIfFirst(scope, now: Fixture.at(0)) == Fixture.at(0))
    #expect(store.recordIfFirst(scope, now: Fixture.at(100)) == Fixture.at(0))
    #expect(store.integratedAt(other) == nil)
    store.forget(scope)
    #expect(store.integratedAt(scope) == nil)
    #expect(store.recordIfFirst(scope, now: Fixture.at(200)) == Fixture.at(200))
  }
}

@Suite("Backend conversation timeline in the model", .serialized)
@MainActor
struct MeconBackendTimelineTests {
  private func makeModel(_ backend: FakeBackend, defaults: UserDefaults) throws -> MeconBackendModel {
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    return MeconBackendModel(account: account, integrations: BackendIntegrationStore(defaults: defaults))
  }

  private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  private func defaults() throws -> (UserDefaults, String) {
    let name = "MeconBackendTimelineTests.\(UUID().uuidString)"
    return try (#require(UserDefaults(suiteName: name)), name)
  }

  @Test
  func `signing in records the link time once, and signing out forgets it`() async throws {
    let (defaults, name) = try defaults()
    defer { defaults.removePersistentDomain(forName: name) }
    let model = try makeModel(FakeBackend(), defaults: defaults)
    #expect(model.integratedAt == nil)
    let before = Date.now
    await model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { model.snapshot != nil }
    let linked = try #require(model.integratedAt)
    #expect(linked >= before.addingTimeInterval(-1) && linked <= Date.now)
    await model.refresh()
    #expect(model.integratedAt == linked)
    await model.signOut()
    #expect(model.integratedAt == nil)
    #expect(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(BackendIntegrationStore.keyPrefix) }.isEmpty)
  }

  @Test
  func `the model feeds the reconciler the Backend history and exposes its entries`() async throws {
    let (defaults, name) = try defaults()
    defer { defaults.removePersistentDomain(forName: name) }
    let model = try makeModel(FakeBackend(), defaults: defaults)
    #expect(model.timeline(conversationID: "conv_1", companionKey: nil, mapping: nil, local: []) == nil)
    await model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { model.snapshot != nil }
    let timeline = try #require(model.timeline(conversationID: "conv_1", companionKey: nil, mapping: nil, local: []))
    #expect(timeline.entries.map(\.text) == ["Synthetic hello"])
    #expect(timeline.entries.first?.backendMessageID == "m1")
    #expect(model.timeline(conversationID: "conv_unknown", companionKey: nil, mapping: nil, local: []) == nil)
  }

  @Test
  func `a Companion whose key does not meet the identity's prefix is not read or merged`() async throws {
    let (defaults, name) = try defaults()
    defer { defaults.removePersistentDomain(forName: name) }
    let model = try makeModel(FakeBackend(), defaults: defaults)
    await model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { model.snapshot != nil }
    // The synthetic identity's prefix is "ab12": under six digits, so no key is assigned.
    let key = Data([0xAB, 0x12, 0xCD, 0x34])
    #expect(model.companionIsAssigned(conversationID: "conv_1", companionKey: key) == false)
    #expect(model.companionIsAssigned(conversationID: "conv_1", companionKey: nil) == false)
    let local = [Fixture.stored("private", at: 10_000_000_000)]
    let timeline = try #require(model.timeline(conversationID: "conv_1", companionKey: key, mapping: Fixture.mapped, local: local))
    #expect(timeline.entries.map(\.text) == ["Synthetic hello"])
    #expect(timeline.exclusions.map(\.reason) == [.unassignedCompanion])
  }
}
