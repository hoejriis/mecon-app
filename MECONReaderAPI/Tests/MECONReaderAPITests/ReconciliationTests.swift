import Foundation
@testable import MECONReaderAPI
import Testing

/// Synthetic accounts, identities, hashes and text only. Each test names the acceptance
/// item of the approved design (Issue #7) it covers.
struct ReconciliationTests {
  static let alice = AccountScope(host: "reader.example.invalid", userID: "usr_alice")
  static let carol = AccountScope(host: "reader.example.invalid", userID: "usr_carol")
  static let peer = Target(kind: .contact, id: "cnt_peer")
  static let channel = Target(kind: .channel, id: "chan_synthetic")
  static let key = ReconciliationKey(account: alice, identityID: "idn_alice", destination: peer)
  static let linked = Date(timeIntervalSince1970: 1_800_000_000)
  static let hashA = "0123456789ABCDEF"
  static let hashB = "FEDCBA9876543210"

  static func at(_ seconds: TimeInterval) -> Date {
    linked.addingTimeInterval(seconds)
  }

  static func iso(_ date: Date) -> String {
    date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
  }

  static func conversation(id: String = "cnv_alice_peer", identity: String = "idn_alice", target: Target = peer) throws -> Conversation {
    try JSONDecoder().decode(Conversation.self, from: jsonData([
      "id": id, "identity_id": identity, "target": ["kind": target.kind.rawValue, "id": target.id],
      "title": "Synthetic peer", "unread_count": 0, "last_activity_at": iso(linked),
    ] as [String: Any]))
  }

  static func message(_ id: String, _ text: String, at seconds: TimeInterval, direction: String = "inbound",
                      conversation: String = "cnv_alice_peer", identity: String? = "idn_alice",
                      hash: String? = nil, attempt: String? = nil, heard: Int? = nil) throws -> Message {
    var object: [String: Any] = [
      "message_id": id, "conversation_id": conversation, "identity_id": identity as Any? ?? NSNull(),
      "direction": direction, "source_path": "backend", "observed_at": iso(at(seconds)),
      "content": ["kind": "text", "text": text],
    ]
    if let hash { object["packet_hash"] = hash }
    if let attempt { object["attempt_id"] = attempt }
    if let heard { object["heard"] = ["count": heard, "first_heard_at": NSNull()] }
    return try JSONDecoder().decode(Message.self, from: jsonData(object))
  }

  static func history(_ messages: [Message], account: AccountScope = alice, conversation: Conversation? = nil) throws -> BackendHistory {
    try BackendHistory(account: account, conversation: conversation ?? Self.conversation(), messages: messages)
  }

  static func local(_ id: String, _ text: String, at seconds: TimeInterval, direction: Message.Direction = .inbound,
                    authority: CompanionAuthority = .assigned(account: alice, identityID: "idn_alice"),
                    destination: Target? = peer, hash: String? = nil, send: LocalSendOutcome? = nil) -> LocalReception {
    LocalReception(localID: id, authority: authority, destination: destination, direction: direction, text: text,
                   receivedAt: at(seconds), senderTimestamp: at(seconds - 2), packetHash: hash,
                   path: LocalPathEvidence(pathLength: 2, hops: ["a1", "b2"], snr: 7.5), send: send)
  }

  static func run(_ backend: BackendHistory?, _ local: [LocalReception], key: ReconciliationKey = key,
                  integratedAt: Date = linked) -> ReconciledTimeline {
    ConversationReconciler.reconcile(key: key, integratedAt: integratedAt, backend: backend, local: local)
  }

  // MARK: Duplicate reception across paths

  @Test func `a packet the Companion and the Backend both heard is one message with both copies' evidence`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hello", at: 10, hash: Self.hashA)]),
                                [Self.local("loc_1", "hello", at: 11, hash: Self.hashA)])
    try expectEqual(timeline.entries.count, 1)
    let entry = try unwrap(timeline.entries.first)
    expectEqual(entry.id, "backend:msg_1")
    expectEqual(entry.localIDs, ["loc_1"])
    expectEqual(entry.correlations, [.packetHash])
    expectEqual(entry.evidence.map(\.source), [.backend(.backend), .companion(localID: "loc_1")])
    expectEqual(entry.evidence.last?.path?.hops, ["a1", "b2"])
  }

  @Test func `a lowercase hash from the device matches the Backend's uppercase hash`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, hash: Self.hashA)]),
                                [Self.local("loc_1", "hi", at: 11, hash: Self.hashA.lowercased())])
    expectEqual(timeline.entries.count, 1)
  }

  @Test func `two local receptions of one packet are one message`() {
    let timeline = Self.run(nil, [Self.local("loc_1", "hi", at: 10, hash: Self.hashA),
                                  Self.local("loc_2", "hi", at: 12, hash: Self.hashA)])
    expectEqual(timeline.entries.map(\.localIDs), [["loc_1", "loc_2"]])
  }

  @Test func `a malformed hash is no hash`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, hash: Self.hashA)]),
                                [Self.local("loc_1", "hi", at: 11, hash: "0123456789ABCDEZ")])
    expectEqual(timeline.entries.count, 2)
    expectNil(ConversationReconciler.normalisedPacketHash("0123456789ABCDE"))
    expectNil(ConversationReconciler.normalisedPacketHash("0123456789ABCDEF0"))
    expectEqual(ConversationReconciler.normalisedPacketHash("abcdef0123456789"), "ABCDEF0123456789")
  }

  @Test func `a hash two Backend messages share proves nothing`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, hash: Self.hashA),
                                              Self.message("msg_2", "hi", at: 20, hash: Self.hashA)]),
                                [Self.local("loc_1", "hi", at: 11, hash: Self.hashA)])
    expectEqual(timeline.entries.count, 3)
  }

  @Test func `an inbound copy never joins an outbound message with the same hash`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, direction: "outbound", hash: Self.hashA)]),
                                [Self.local("loc_1", "hi", at: 11, hash: Self.hashA)])
    expectEqual(timeline.entries.count, 2)
  }

  // MARK: Distinct messages with identical text

  @Test func `the same text received twice without a common hash stays two messages`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "ok", at: 10)]),
                                [Self.local("loc_1", "ok", at: 10), Self.local("loc_2", "ok", at: 10)])
    expectEqual(timeline.entries.count, 3)
    expectTrue(timeline.entries.allSatisfy(\.correlations.isEmpty))
  }

  @Test func `the same text in two packets stays two messages`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "ok", at: 10, hash: Self.hashA)]),
                                [Self.local("loc_1", "ok", at: 10, hash: Self.hashB)])
    expectEqual(timeline.entries.count, 2)
  }

  // MARK: Account and identity isolation

  @Test func `a Companion assigned in another account is never merged`() throws {
    let other = CompanionAuthority.assigned(account: Self.carol, identityID: "idn_alice")
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, hash: Self.hashA)]),
                                [Self.local("loc_1", "hi", at: 11, authority: other, hash: Self.hashA)])
    expectEqual(timeline.entries.map(\.id), ["backend:msg_1"])
    expectEqual(timeline.exclusions, [Exclusion(item: .local("loc_1"), reason: .otherAccount)])
  }

  @Test func `the same user on another host is another account`() throws {
    let otherHost = AccountScope(host: "other.example.invalid", userID: "usr_alice")
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, hash: Self.hashA)]),
                                [Self.local("loc_1", "hi", at: 11, authority: .assigned(account: otherHost, identityID: "idn_alice"),
                                            hash: Self.hashA)])
    expectEqual(timeline.exclusions.map(\.reason), [.otherAccount])
  }

  @Test func `a Companion holding another identity is never merged`() throws {
    let other = CompanionAuthority.assigned(account: Self.alice, identityID: "idn_alt")
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, hash: Self.hashA)]),
                                [Self.local("loc_1", "hi", at: 11, authority: other, hash: Self.hashA)])
    expectEqual(timeline.entries.count, 1)
    expectEqual(timeline.exclusions.map(\.reason), [.otherIdentity])
  }

  @Test func `a local message for another destination is left out`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, hash: Self.hashA)]),
                                [Self.local("loc_1", "hi", at: 11, destination: Self.channel, hash: Self.hashA),
                                 Self.local("loc_2", "hi", at: 12, destination: nil, hash: Self.hashA)])
    expectEqual(timeline.entries.count, 1)
    expectEqual(timeline.exclusions.map(\.reason), [.otherDestination, .otherDestination])
  }

  @Test func `Backend history read for another account is not shown`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10)], account: Self.carol), [])
    expectTrue(timeline.entries.isEmpty)
    expectEqual(timeline.exclusions, [Exclusion(item: .backend("msg_1"), reason: .backendOtherConversation)])
  }

  @Test func `Backend history of another identity or destination is not shown`() throws {
    let otherIdentity = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10)],
                                                  conversation: Self.conversation(identity: "idn_alt")), [])
    let otherTarget = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10)],
                                                conversation: Self.conversation(target: Self.channel)), [])
    expectTrue(otherIdentity.entries.isEmpty)
    expectTrue(otherTarget.entries.isEmpty)
  }

  @Test func `a message filed under another conversation is left out`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, conversation: "cnv_other")]), [])
    expectEqual(timeline.exclusions.map(\.reason), [.backendMessageOtherConversation])
  }

  @Test func `a folded message of another identity is shown but never merged`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, identity: "idn_alt", hash: Self.hashA)]),
                                [Self.local("loc_1", "hi", at: 11, hash: Self.hashA)])
    expectEqual(timeline.entries.map(\.id), ["backend:msg_1", "local:loc_1"])
  }

  @Test func `a channel message with a null identity is the conversation's identity`() throws {
    let key = ReconciliationKey(account: Self.alice, identityID: "idn_alice", destination: Self.channel)
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, identity: nil, hash: Self.hashA)],
                                             conversation: Self.conversation(target: Self.channel)),
                                [Self.local("loc_1", "hi", at: 11, destination: Self.channel, hash: Self.hashA)], key: key)
    expectEqual(timeline.entries.count, 1)
  }

  // MARK: Unassigned Companion

  @Test func `an unassigned Companion's messages never join a MECON conversation`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "hi", at: 10, hash: Self.hashA)]),
                                [Self.local("loc_1", "hi", at: 11, authority: .unassigned, hash: Self.hashA)])
    expectEqual(timeline.entries.map(\.id), ["backend:msg_1"])
    expectEqual(timeline.exclusions, [Exclusion(item: .local("loc_1"), reason: .unassignedCompanion)])
  }

  // MARK: Historical import prohibition

  @Test func `local messages from before the integration point are not imported`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "old", at: -60, hash: Self.hashA)]),
                                [Self.local("loc_old", "old", at: -60, hash: Self.hashA),
                                 Self.local("loc_edge", "edge", at: 0),
                                 Self.local("loc_new", "new", at: 5)])
    expectEqual(timeline.entries.map(\.id), ["backend:msg_1", "local:loc_edge", "local:loc_new"])
    expectEqual(timeline.entries.first?.localIDs, [])
    expectEqual(timeline.exclusions, [Exclusion(item: .local("loc_old"), reason: .beforeIntegration)])
  }

  // MARK: Reconnect and reconciliation

  @Test func `the Backend page arriving after local receptions merges them`() throws {
    let receptions = [Self.local("loc_1", "a", at: 10, hash: Self.hashA), Self.local("loc_2", "b", at: 20)]
    let before = Self.run(nil, receptions)
    expectEqual(before.entries.map(\.id), ["local:loc_1", "local:loc_2"])
    let after = try Self.run(Self.history([Self.message("msg_1", "a", at: 9, hash: Self.hashA)]), receptions)
    expectEqual(after.entries.map(\.id), ["backend:msg_1", "local:loc_2"])
  }

  @Test func `local receptions arriving after the Backend page join it`() throws {
    let backend = try Self.history([Self.message("msg_1", "a", at: 10, hash: Self.hashA)])
    expectEqual(Self.run(backend, []).entries.map(\.id), ["backend:msg_1"])
    let after = Self.run(backend, [Self.local("loc_1", "a", at: 12, hash: Self.hashA)])
    expectEqual(after.entries.map(\.id), ["backend:msg_1"])
    expectEqual(after.entries.first?.localIDs, ["loc_1"])
  }

  @Test func `input order does not change the timeline`() throws {
    let messages = try [Self.message("msg_1", "a", at: 10, hash: Self.hashA), Self.message("msg_2", "b", at: 20, hash: Self.hashB)]
    let receptions = [Self.local("loc_1", "a", at: 11, hash: Self.hashA), Self.local("loc_2", "b", at: 21, hash: Self.hashB),
                      Self.local("loc_3", "c", at: 30)]
    let forward = try Self.run(Self.history(messages), receptions)
    let reversed = try Self.run(Self.history(messages.reversed()), receptions.reversed())
    expectEqual(forward, reversed)
  }

  @Test func `running again over the same and repeated inputs is idempotent`() throws {
    let messages = try [Self.message("msg_1", "a", at: 10, hash: Self.hashA)]
    let receptions = [Self.local("loc_1", "a", at: 11, hash: Self.hashA)]
    let once = try Self.run(Self.history(messages), receptions)
    let again = try Self.run(Self.history(messages + messages), receptions + receptions)
    expectEqual(once, again)
    expectEqual(again.entries.first?.localIDs, ["loc_1"])
    expectEqual(again.entries.first?.evidence.count, 2)
  }

  @Test func `a repeated Backend message uses its later copy`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_1", "a", at: 10, direction: "outbound", heard: 0),
                                              Self.message("msg_1", "a", at: 10, direction: "outbound", heard: 3)]), [])
    expectEqual(timeline.entries.first?.evidence.first?.heardCount, 3)
  }

  // MARK: Own sends and uncertain sends

  @Test func `a reported local send joins the message its record names`() throws {
    let send = LocalSendOutcome(status: .transmitted, recordID: "lsr_1", messageID: "msg_obs")
    let timeline = try Self.run(Self.history([Self.message("msg_obs", "out", at: 10, direction: "outbound")]),
                                [Self.local("loc_1", "out", at: 9, direction: .outbound, send: send)])
    expectEqual(timeline.entries.count, 1)
    expectEqual(timeline.entries.first?.correlations, [.recordMessageID])
  }

  @Test func `a record joins only the message it names, not another send with the same text`() throws {
    let send = LocalSendOutcome(status: .transmitted, recordID: "lsr_2", messageID: "msg_2")
    let timeline = try Self.run(Self.history([Self.message("msg_1", "out", at: 10, direction: "outbound"),
                                              Self.message("msg_2", "out", at: 20, direction: "outbound")]),
                                [Self.local("loc_1", "out", at: 19, direction: .outbound, send: send)])
    expectEqual(timeline.entries.map(\.id), ["backend:msg_1", "backend:msg_2"])
    expectEqual(timeline.entries.map(\.localIDs), [[], ["loc_1"]])
  }

  @Test func `a reported local send joins the message listed under its record id`() throws {
    let send = LocalSendOutcome(status: .acked, recordID: "lsr_1")
    let timeline = try Self.run(Self.history([Self.message("msg_rep", "out", at: 10, direction: "outbound", attempt: "lsr_1")]),
                                [Self.local("loc_1", "out", at: 9, direction: .outbound, send: send)])
    expectEqual(timeline.entries.count, 1)
    expectEqual(timeline.entries.first?.correlations, [.recordAttemptID])
    expectEqual(timeline.entries.first?.state, .acknowledged)
  }

  @Test func `a record id is not compared with another message's attempt`() throws {
    let send = LocalSendOutcome(status: .transmitted, recordID: "lsr_1")
    let timeline = try Self.run(Self.history([Self.message("msg_x", "out", at: 10, direction: "outbound", attempt: "att_other")]),
                                [Self.local("loc_1", "out", at: 9, direction: .outbound, send: send)])
    expectEqual(timeline.entries.count, 2)
  }

  @Test func `an uncertain local send stays one not-confirmed entry beside a Backend message with its text`() throws {
    let send = LocalSendOutcome(status: .unknown, recordID: "lsr_1")
    let timeline = try Self.run(Self.history([Self.message("msg_obs", "out", at: 10, direction: "outbound", heard: 1)]),
                                [Self.local("loc_1", "out", at: 9, direction: .outbound, send: send)])
    expectEqual(timeline.entries.map(\.state), [.notConfirmed, .sent])
    expectEqual(timeline.entries.first?.localIDs, ["loc_1"])
  }

  @Test func `a timed-out send is not confirmed and a failed one failed`() {
    let timeline = Self.run(nil, [
      Self.local("loc_1", "a", at: 1, direction: .outbound, send: LocalSendOutcome(status: .timedOut)),
      Self.local("loc_2", "b", at: 2, direction: .outbound, send: LocalSendOutcome(status: .failed)),
      Self.local("loc_3", "c", at: 3, direction: .outbound, send: nil),
      Self.local("loc_4", "d", at: 4, direction: .outbound, send: LocalSendOutcome(status: .transmitted))
    ])
    expectEqual(timeline.entries.map(\.state), [.notConfirmed, .failed, .notConfirmed, .sent])
  }

  @Test func `an uncertain send the Backend proves transmitted by packet hash shows as sent`() throws {
    let timeline = try Self.run(Self.history([Self.message("msg_obs", "out", at: 10, direction: "outbound", hash: Self.hashA)]),
                                [Self.local("loc_1", "out", at: 9, direction: .outbound, hash: Self.hashA,
                                            send: LocalSendOutcome(status: .unknown))])
    expectEqual(timeline.entries.map(\.state), [.sent])
  }
}
