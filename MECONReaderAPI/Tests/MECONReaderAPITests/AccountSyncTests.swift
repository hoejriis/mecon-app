import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct AccountSyncTests {
  // MARK: Synthetic Backend

  /// A Backend whose state the test changes between reads. Message ids are `m<n>`;
  /// a higher n is newer. Histories are served newest first, paged by `limit`.
  final class Server: @unchecked Sendable {
    struct State {
      var userID = "usr_synthetic_alice"
      var secret = "ALICE-ONLY-7f3a"
      var history: [String: [Int]] = ["conv_1": [1]]
      var conversationStatus: [String: Int] = [:]
      /// Answers for the next `GET /conversations/{id}` calls, before the normal one.
      var conversationFailures: [Int] = []
      /// Runs once, on the first `GET /conversations/{id}`, before it is answered.
      var onConversationRead: (@Sendable (inout State) -> Void)?
      /// From this many session reads on, the session belongs to Bob.
      var bobAfterSessionReads: Int?
      var sessionReads = 0
      /// `last_activity_at` per conversation, for those that differ from the common one.
      var activity: [String: String] = [:]
    }

    let state = Lock(State())

    func set(_ change: (inout State) -> Void) {
      state.with { change(&$0) }
    }

    static func list(_ items: [[String: Any]], next: String? = nil) -> Data {
      jsonData(["items": items, "next_cursor": next as Any? ?? NSNull(), "as_of": "2030-01-15T10:00:00Z"] as [String: Any])
    }

    static func conversation(_ id: String, _ s: State) -> [String: Any] {
      [
        "id": id, "identity_id": "ident_x_1", "target": ["kind": "contact", "id": "contact_x_1"], "title": "Chat \(s.secret)",
        "unread_count": 0, "last_activity_at": s.activity[id] ?? "2030-01-15T09:00:00Z",
      ]
    }

    static func message(_ n: Int, conv: String, secret: String) -> [String: Any] {
      let at = Date(timeIntervalSince1970: 1_900_000_000 + Double(n) * 60)
      return [
        "message_id": "m\(n)", "conversation_id": conv, "identity_id": NSNull(), "direction": "inbound", "sender_label": "Peer",
        "source_path": "backend", "observed_at": ISO8601DateFormatter().string(from: at),
        "content": ["kind": "text", "text": "Text \(n) \(secret)"],
      ]
    }

    var handler: MockTransport.Handler {
      { [state] request in
        let parts = request.url.pathComponents
        state.with { st in
          if request.url.path.hasSuffix("/session") {
            st.sessionReads += 1
            if let n = st.bobAfterSessionReads, st.sessionReads > n { st.userID = "usr_synthetic_bob"; st.secret = "BOB-ONLY-91c2" }
          }
          if parts.count >= 2, parts[parts.count - 2] == "conversations", let hook = st.onConversationRead {
            st.onConversationRead = nil
            hook(&st)
          }
        }
        let s = state.with { $0 }
        let path = request.url.path
        let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in query.first { $0.name == name }?.value }
        if path.hasSuffix("/session") {
          var object = (try? JSONSerialization.jsonObject(with: sessionData()) as? [String: Any]) ?? [:]
          object["user"] = ["id": s.userID, "display_name": "User \(s.secret)"]
          return jsonResponse(jsonData(object))
        }
        if path.hasSuffix("/devices") {
          return jsonResponse(Self.list([[
            "id": "dev_x_1", "role": "companion", "label": "Device \(s.secret)", "capability_evidence": [:] as [String: Bool],
            "reachability": "online", "observed_at": "2030-01-15T09:00:00Z",
          ]]))
        }
        if path.hasSuffix("/identities") || path.hasSuffix("/contacts") || path.hasSuffix("/channels") {
          return jsonResponse(Self.list([]))
        }
        if path.hasSuffix("/conversations") {
          return jsonResponse(Self.list(s.history.keys.sorted().map { Self.conversation($0, s) }))
        }
        if path.hasSuffix("/messages"), parts.count >= 3 {
          let conv = parts[parts.count - 2]
          let all = (s.history[conv] ?? []).sorted(by: >)
          let offset = Int(value("cursor")?.dropFirst() ?? "0") ?? 0
          let limit = Int(value("limit") ?? "50") ?? 50
          let page = Array(all.dropFirst(offset).prefix(limit))
          let next = offset + limit < all.count ? "o\(offset + limit)" : nil
          return jsonResponse(Self.list(page.map { Self.message($0, conv: conv, secret: s.secret) }, next: next))
        }
        if parts.count >= 2, parts[parts.count - 2] == "conversations" {
          let conv = parts[parts.count - 1]
          let failure: Int? = state.with { $0.conversationFailures.isEmpty ? nil : $0.conversationFailures.removeFirst() }
          if let failure { return jsonResponse(failure, errorBody("synthetic", retryable: true)) }
          if let status = s.conversationStatus[conv] { return jsonResponse(status, errorBody("not_found")) }
          guard s.history[conv] != nil else { return jsonResponse(404, errorBody("not_found")) }
          return jsonResponse(jsonData(Self.conversation(conv, s)))
        }
        return HTTPResponse(status: 500)
      }
    }
  }

  static let host = "reader.example.invalid"
  static let alice = AccountScope(host: host, userID: "usr_synthetic_alice")

  static func make(_ server: Server, scripts: [StreamScript], cache: ReadModelCache = ReadModelCache(),
                   resumeFrom: String? = nil, perConversation: Int = 50, prefetch: Int = 0,
                   sleeper: any Sleeper = SystemSleeper(), stream: EventStreamConfiguration? = nil,
                   handler: MockTransport.Handler? = nil,
                   now: @escaping @Sendable () -> Date = Date.init) -> (AccountSync, MockTransport) {
    let transport = MockTransport(scripts: scripts, handler: handler ?? server.handler)
    let client = ReaderAPIClient(
      baseURL: URL(string: "https://\(host)/api/reader/v1")!, transport: transport, eventTransport: transport,
      sleeper: sleeper, backoffSleeper: RecordingSleeper()
    )
    let sync = AccountSync(client: client, scope: alice, cache: cache, resumeFrom: resumeFrom, messagesPerConversation: perConversation,
                           prefetch: prefetch, streamConfiguration: stream, now: now)
    return (sync, transport)
  }

  /// A cache that already holds the lists and every history, as after the user opened each
  /// conversation. A sync over it resumes from a cursor and reads no lists first.
  static func held(_ server: Server, perConversation: Int = 50) async -> ReadModelCache {
    let cache = ReadModelCache()
    let (sync, _) = make(server, scripts: [], cache: cache, perConversation: perConversation)
    let task = Task { await sync.run() }
    for await update in sync.updates {
      if case .snapshot = update { break }
    }
    for conversation in await sync.snapshot?.conversations ?? [] {
      await sync.loadHistory(of: conversation.id)
    }
    task.cancel()
    await task.value
    return cache
  }

  static func event(_ id: String, _ kind: String, _ resource: String? = "conv_1") -> String {
    frame(id, envelopeJSON(id, kind: kind, resource: resource))
  }

  /// Runs the sync until `stop` holds for the updates so far, or until it ends by itself.
  static func run(_ sync: AccountSync, until stop: @escaping @Sendable ([SyncUpdate]) -> Bool) async -> [SyncUpdate] {
    let task = Task { await sync.run() }
    var updates: [SyncUpdate] = []
    for await update in sync.updates {
      updates.append(update)
      if stop(updates) { break }
    }
    task.cancel()
    await task.value
    return updates
  }

  static func statuses(_ updates: [SyncUpdate]) -> [SyncStatus] {
    updates.compactMap { if case let .status(s) = $0 { s } else { nil } }
  }

  static func snapshots(_ updates: [SyncUpdate]) -> [ReadSnapshot] {
    updates.compactMap { if case let .snapshot(s) = $0 { s } else { nil } }
  }

  static func ids(_ snapshot: ReadSnapshot?, _ conv: String = "conv_1") -> [String] {
    snapshot?.history(of: conv).map(\.messageID) ?? []
  }

  static func count(_ transport: MockTransport, _ suffix: String) -> Int {
    transport.requests.count { $0.url.path.hasSuffix(suffix) }
  }

  // MARK: Changes

  @Test func `a message event refetches the conversation and merges the new message`() async {
    let server = Server()
    let cache = await Self.held(server)
    let before = await cache.snapshot(for: Self.alice)
    expectEqual(Self.ids(before), ["m1"])
    server.set { $0.onConversationRead = { $0.history["conv_1"] = [2, 1] } }
    let (sync, transport) = Self.make(server, scripts: [.frames([Self.event("e1", "message")], ends: false)],
                                      cache: cache, resumeFrom: "c0")
    let updates = await Self.run(sync) { Self.snapshots($0).count == 1 }
    expectEqual(Self.ids(Self.snapshots(updates).last), ["m2", "m1"])
    let cursor = await sync.cursor
    expectEqual(cursor, "e1")
    expectTrue(Self.statuses(updates).contains { if case .live = $0 { true } else { false } })
    expectTrue(transport.requests.allSatisfy { $0.method == .get })
  }

  @Test func `a replayed event is applied once and attempt status reads nothing`() async {
    let server = Server()
    let (sync, transport) = Self.make(server, scripts: [.frames([
      Self.event("e1", "message"), Self.event("e1", "message"), Self.event("e2", "attempt_status", "att_1"),
      Self.event("e3", "device_status", "dev_x_1"),
    ], ends: false)])
    _ = await Self.run(sync) { Self.snapshots($0).count == 3 }
    expectEqual(Self.count(transport, "/conversations/conv_1"), 1)
    expectEqual(Self.count(transport, "/attempts/att_1"), 0)
    let cursor = await sync.cursor
    expectEqual(cursor, "e3")
  }

  @Test func `the same message delivered by two events, or twice on a page, is held once`() async {
    let server = Server()
    // Two event ids for one change, and a page that lists the new message twice.
    let cache = await Self.held(server)
    server.set { $0.onConversationRead = { $0.history["conv_1"] = [2, 2, 1] } }
    let (sync, _) = Self.make(server, scripts: [.frames([
      Self.event("e1", "message"), Self.event("e2", "message"),
    ], ends: false)], cache: cache, resumeFrom: "c0")
    let updates = await Self.run(sync) { Self.snapshots($0).count == 2 }
    expectEqual(Self.ids(Self.snapshots(updates).last), ["m2", "m1"])
  }

  @Test func `events out of order end in the Backend's current state`() async {
    let server = Server()
    let cache = await Self.held(server)
    server.set { $0.history["conv_1"] = [3, 2, 1] }
    let (sync, _) = Self.make(server, scripts: [.frames([
      Self.event("e3", "message"), Self.event("e1", "message"), Self.event("e2", "conversation"),
    ], ends: false)], cache: cache, resumeFrom: "c0")
    let updates = await Self.run(sync) { Self.snapshots($0).count == 3 }
    expectEqual(Self.ids(Self.snapshots(updates).last), ["m3", "m2", "m1"])
  }

  @Test func `a lost stream reconnects from the last event and keeps the snapshot`() async {
    let server = Server()
    let cache = await Self.held(server)
    let (sync, transport) = Self.make(server, scripts: [
      .frames([Self.event("e1", "message")]),
      .frames([Self.event("e2", "device_status", "dev_x_1")], ends: false),
    ], cache: cache, resumeFrom: "c0")
    let updates = await Self.run(sync) { Self.snapshots($0).count == 2 }
    let statuses = Self.statuses(updates)
    let reconnecting = statuses.firstIndex { if case .reconnecting(attempt: 1, _) = $0 { true } else { false } }
    let liveAgain = statuses.lastIndex { if case .live = $0 { true } else { false } }
    expectNotNil(reconnecting)
    expectTrue((reconnecting ?? 99) < (liveAgain ?? -1))
    let streams = transport.requests.filter { $0.url.path.hasSuffix("/events") }
    expectEqual(streams.map { $0.header("Last-Event-ID") }, ["c0", "e1"])
    let stored = await sync.snapshot
    expectEqual(Self.ids(stored), ["m1"])
  }

  @Test func `an expired cursor reloads the snapshot and reconnects without a cursor`() async throws {
    let server = Server()
    let cache = ReadModelCache()
    let (sync, transport) = Self.make(server, scripts: [
      .status(410, body: errorBody("cursor_expired")),
      .frames([Self.event("e9", "message")], ends: false),
    ], cache: cache, resumeFrom: "cursor_old")
    // A snapshot from an earlier launch.
    let earlier = await Self.held(server)
    try await cache.store(#require(await earlier.snapshot(for: Self.alice)), for: Self.alice)
    server.set { $0.history["conv_1"] = [5, 1] }

    // The reload's snapshot, then the one from the event.
    let updates = await Self.run(sync) { Self.snapshots($0).count == 2 }
    expectTrue(Self.statuses(updates).contains(.reloading))
    let streams = transport.requests.filter { $0.url.path.hasSuffix("/events") }
    expectEqual(streams.map { $0.header("Last-Event-ID") }, ["cursor_old", nil])
    expectEqual(Self.count(transport, "/identities"), 1)
    // The lists were read anew: the old history is not shown as current.
    expectEqual(Self.snapshots(updates).first?.isHistoryLoaded("conv_1"), false)
  }

  // MARK: Ending

  @Test func `session revoked discards the account and does not reconnect`() async {
    let server = Server()
    let cache = ReadModelCache()
    let (sync, transport) = Self.make(server, scripts: [.frames([Self.event("e1", "session_revoked", nil)])], cache: cache)
    let updates = await Self.run(sync) { _ in false }
    expectEqual(Self.statuses(updates).last, .ended(.revoked))
    let stored = await cache.snapshot(for: Self.alice)
    expectNil(stored)
    let cursor = await sync.cursor
    expectNil(cursor)
    expectEqual(Self.count(transport, "/events"), 1)
  }

  /// The Backend gives `session_revoked` the stream's current cursor as its event id, which
  /// is the id of the last event already delivered. It must not be dropped as a repeat.
  @Test func `session revoked ends the account even when it reuses the last event id`() async {
    let server = Server()
    let cache = ReadModelCache()
    let frames = [Self.event("e1", "conversation"), Self.event("e1", "session_revoked", nil)]
    let (sync, _) = Self.make(server, scripts: [.frames(frames)], cache: cache)
    let updates = await Self.run(sync) { _ in false }
    expectEqual(Self.statuses(updates).last, .ended(.revoked))
    let stored = await cache.snapshot(for: Self.alice)
    expectNil(stored)
  }

  @Test func `a 401 on the stream signs out and discards the account`() async {
    let server = Server()
    let cache = ReadModelCache()
    let (sync, _) = Self.make(server, scripts: [.status(401, body: errorBody("unauthenticated"))], cache: cache)
    let updates = await Self.run(sync) { _ in false }
    expectEqual(Self.statuses(updates).last, .ended(.signedOut))
    let stored = await cache.snapshot(for: Self.alice)
    expectNil(stored)
  }

  /// A 401 whose code confirms a revocation ends the account as revoked (the offline cache is
  /// purged on it); a plain 401 above stays a sign-out.
  @Test(arguments: ["session_revoked", "credential_revoked"])
  func `a 401 confirming revocation ends the account as revoked`(code: String) async {
    let server = Server()
    let cache = ReadModelCache()
    let (sync, _) = Self.make(server, scripts: [.status(401, body: errorBody(code))], cache: cache)
    let updates = await Self.run(sync) { _ in false }
    expectEqual(Self.statuses(updates).last, .ended(.revoked))
    let stored = await cache.snapshot(for: Self.alice)
    expectNil(stored)
  }

  @Test func `another user after authorization changed discards and shows none of their data`() async {
    let server = Server()
    let cache = ReadModelCache()
    // The first load reads the session twice; the reload after the event sees Bob.
    server.set { $0.bobAfterSessionReads = 2 }
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", "authorization_changed", nil)], ends: false)], cache: cache)
    let updates = await Self.run(sync) { _ in false }
    expectEqual(Self.statuses(updates).last, .ended(.accountChanged))
    let stored = await cache.snapshot(for: Self.alice)
    expectNil(stored)
    let shown = Self.snapshots(updates).flatMap { s in
      s.conversations.map(\.title) + s.devices.map(\.label) + s.messages.values.flatMap { $0.map(\.content.text) }
    }
    expectTrue(shown.allSatisfy { !$0.contains("BOB-ONLY") })
    let scopes = await cache.scopes
    expectTrue(scopes.isEmpty)
  }

  @Test func `a user change in the middle of a reload discards the account`() async {
    let server = Server()
    let cache = ReadModelCache()
    // The reload's first session read is still Alice; its closing read is Bob.
    server.set { $0.bobAfterSessionReads = 3 }
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", "resync_required", nil)], ends: false)], cache: cache)
    let updates = await Self.run(sync) { _ in false }
    expectEqual(Self.statuses(updates).last, .ended(.accountChanged))
    expectEqual(Self.snapshots(updates).count, 1)
    let scopes = await cache.scopes
    expectTrue(scopes.isEmpty)
  }

  // MARK: Conversations

  @Test func `a conversation the user can no longer read is dropped with its history`() async throws {
    let server = Server()
    server.set { $0.history["conv_2"] = [7] }
    let cache = await Self.held(server)
    let before = await cache.snapshot(for: Self.alice)
    expectEqual(before?.conversations.map(\.id), ["conv_1", "conv_2"])
    server.set { $0.onConversationRead = { $0.conversationStatus["conv_2"] = 403 } }
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", "conversation", "conv_2")], ends: false)],
                              cache: cache, resumeFrom: "c0")
    let updates = await Self.run(sync) { Self.snapshots($0).count == 1 }
    let last = try unwrap(Self.snapshots(updates).last)
    expectEqual(last.conversations.map(\.id), ["conv_1"])
    expectNil(last.messages["conv_2"])
  }

  @Test func `a gap is read back until a held message`() async throws {
    let server = Server()
    let cache = await Self.held(server, perConversation: 5)
    server.set { $0.onConversationRead = { $0.history["conv_1"] = Array(1...28) } }
    let (sync, transport) = Self.make(server, scripts: [.frames([Self.event("e1", "message")], ends: false)],
                                      cache: cache, resumeFrom: "c0", perConversation: 5)
    let updates = await Self.run(sync) { Self.snapshots($0).count == 1 }
    let last = try unwrap(Self.snapshots(updates).last)
    expectEqual(Self.ids(last), (1...28).reversed().map { "m\($0)" })
    expectFalse(last.moreHistory.contains("conv_1"))
    expectEqual(Self.count(transport, "/messages"), 6)
  }

  @Test func `a gap too long to close leaves no hole`() async throws {
    let server = Server()
    let cache = await Self.held(server, perConversation: 5)
    server.set { $0.onConversationRead = { $0.history["conv_1"] = Array(1...100) } }
    let (sync, transport) = Self.make(server, scripts: [.frames([Self.event("e1", "message")], ends: false)],
                                      cache: cache, resumeFrom: "c0", perConversation: 5)
    let updates = await Self.run(sync) { Self.snapshots($0).count == 1 }
    let last = try unwrap(Self.snapshots(updates).last)
    // Ten pages of five: the newest 50, without the old m1 below the gap.
    expectEqual(Self.ids(last), (51...100).reversed().map { "m\($0)" })
    expectTrue(last.moreHistory.contains("conv_1"))
    expectEqual(Self.count(transport, "/messages"), AccountSync.maximumGapPages)
  }

  @Test func `history is capped per conversation`() async throws {
    let server = Server()
    server.set { $0.history["conv_1"] = Array(1...200) }
    let cache = await Self.held(server, perConversation: 200)
    server.set { $0.onConversationRead = { $0.history["conv_1"] = Array(1...600) } }
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", "message")], ends: false)],
                              cache: cache, resumeFrom: "c0", perConversation: 200)
    let updates = await Self.run(sync) { Self.snapshots($0).count == 1 }
    let last = try unwrap(Self.snapshots(updates).last)
    expectEqual(last.history(of: "conv_1").count, AccountSync.maximumMessagesPerConversation)
    expectEqual(last.history(of: "conv_1").first?.messageID, "m600")
    expectTrue(last.moreHistory.contains("conv_1"))
  }

  @Test func `a failed refresh reloads before the next change`() async {
    let server = Server()
    server.set { $0.conversationFailures = [503] }
    let (sync, transport) = Self.make(server, scripts: [.frames([
      Self.event("e1", "message"), Self.event("e2", "device_status", "dev_x_1"),
    ], ends: false)])
    _ = await Self.run(sync) { Self.snapshots($0).count == 3 }
    expectEqual(Self.count(transport, "/identities"), 2)
  }

  // MARK: Requested reload

  /// A running sync over the mock, with a clock the test moves, and identity reads that can
  /// be held back or made to fail.
  final class Running: Sendable {
    static let start = Date(timeIntervalSince1970: 1_900_000_000)
    let clock = Lock(Running.start)
    let held = Lock(false)
    let failIdentities = Lock(false)
    let updates = Lock<[SyncUpdate]>([])
    let sync: AccountSync
    let transport: MockTransport
    private let tasks: [Task<Void, Never>]

    init() {
      let base = Server().handler
      let (clock, held, failIdentities, updates) = (clock, held, failIdentities, updates)
      let (sync, transport) = AccountSyncTests.make(
        Server(), scripts: [.frames([], ends: false)],
        handler: { request in
          if request.url.path.hasSuffix("/session") {
            return jsonResponse(sessionData(extra: ["contact_channel_writes": "available"]))
          }
          if request.method == .delete { return jsonResponse(404, errorBody("not_found")) }
          if request.url.path.hasSuffix("/identities") {
            while held.with({ $0 }) {
              try await Task.sleep(for: .milliseconds(2))
            }
            if failIdentities.with({ $0 }) { return jsonResponse(503, errorBody("synthetic", retryable: true)) }
          }
          return try await base(request)
        },
        now: { clock.with { $0 } }
      )
      self.sync = sync
      self.transport = transport
      tasks = [
        Task { await sync.run() },
        Task { for await update in sync.updates {
          updates.with { $0.append(update) }
        } },
      ]
    }

    var reads: Int {
      AccountSyncTests.count(transport, "/identities")
    }

    var snapshotCount: Int {
      AccountSyncTests.snapshots(updates.with { $0 }).count
    }

    var lastStatus: SyncStatus? {
      AccountSyncTests.statuses(updates.with { $0 }).last
    }

    var isLive: Bool {
      if case .live = lastStatus { true } else { false }
    }

    func at(_ seconds: TimeInterval) {
      clock.with { $0 = Running.start.addingTimeInterval(seconds) }
    }

    func until(_ condition: () -> Bool) async throws {
      let clock = ContinuousClock()
      let start = clock.now
      while start.duration(to: clock.now) < testWaitLimit {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(2))
      }
      Issue.record("timed out after \(start.duration(to: clock.now))")
    }

    func stop() async {
      tasks[0].cancel()
      for task in tasks {
        await task.value
      }
    }
  }

  @Test func `requested reloads are coalesced into one and limited to one per interval`() async throws {
    let running = Running()
    try await running.until { running.isLive }
    expectEqual(running.reads, 1)

    running.held.with { $0 = true }
    await running.sync.requestReload()
    try await running.until { running.reads == 2 }
    try await running.until { running.lastStatus == .reloading }
    // Past the interval, but one is under way.
    running.at(31)
    await running.sync.requestReload()
    await running.sync.requestReload()
    running.held.with { $0 = false }
    try await running.until { running.snapshotCount == 2 && running.isLive }
    try await Task.sleep(for: .milliseconds(50))
    expectEqual(running.reads, 2)

    // The last one was asked for at 0.
    running.at(29)
    await running.sync.requestReload()
    try await Task.sleep(for: .milliseconds(50))
    expectEqual(running.reads, 2)
    running.at(30)
    await running.sync.requestReload()
    try await running.until { running.snapshotCount == 3 && running.isLive }
    expectEqual(running.reads, 3)
    expectEqual(Self.count(running.transport, "/events"), 1)
    await running.stop()
  }

  @Test func `a change that arrives during a requested reload adds no second read`() async throws {
    let running = Running()
    try await running.until { running.isLive }
    running.held.with { $0 = true }
    await running.sync.requestReload()
    try await running.until { running.reads == 2 }
    let envelope = try JSONDecoder().decode(EventEnvelope.self, from: Data(envelopeJSON("e1", kind: "device_status", resource: "dev_x_1").utf8))
    let applied = Task { await running.sync.apply(envelope) }
    try await Task.sleep(for: .milliseconds(50))
    expectEqual(Self.count(running.transport, "/devices"), 1 + 1)
    running.held.with { $0 = false }
    let carriedOn = await applied.value
    expectTrue(carriedOn)
    expectEqual(running.reads, 2)
    await running.stop()
  }

  @Test func `a reload after a change follows one under way and is not limited by the interval`() async throws {
    let running = Running()
    try await running.until { running.isLive }
    running.held.with { $0 = true }
    await running.sync.requestReload()
    try await running.until { running.reads == 2 }
    let changed = Task { await running.sync.reloadAfterChange() }
    try await Task.sleep(for: .milliseconds(30))
    running.held.with { $0 = false }
    await changed.value
    // The one under way may have been answered before the change.
    expectEqual(running.reads, 3)
    await running.sync.reloadAfterChange()
    expectEqual(running.reads, 4)
    try await running.until { running.snapshotCount == 4 && running.isLive }
    await running.stop()
    await running.sync.reloadAfterChange()
    expectEqual(running.reads, 4)
  }

  @Test func `a reload after a change that fails for a while keeps the sync running and stays owed`() async throws {
    let running = Running()
    try await running.until { running.isLive }
    running.failIdentities.with { $0 = true }
    await running.sync.reloadAfterChange()
    try await running.until { running.reads == 2 && running.isLive }
    let cursor = await running.sync.resumeCursor
    expectNil(cursor)
    await running.stop()
  }

  @Test func `a reload after a change asked for before the sync runs is read by it`() async {
    let server = Server()
    let cache = await Self.held(server)
    let (sync, transport) = Self.make(server, scripts: [.frames([], ends: false)], cache: cache, resumeFrom: "e0")
    await sync.reloadAfterChange()
    expectEqual(Self.count(transport, "/identities"), 0)
    _ = await Self.run(sync) { Self.snapshots($0).count == 1 }
    expectEqual(Self.count(transport, "/identities"), 1)
  }

  @Test func `a requested reload that fails for a while keeps the sync running`() async throws {
    let running = Running()
    try await running.until { running.isLive }
    running.failIdentities.with { $0 = true }
    await running.sync.requestReload()
    try await running.until { running.reads == 2 && running.isLive }
    try await Task.sleep(for: .milliseconds(50))
    expectTrue(running.isLive)
    expectEqual(running.snapshotCount, 1)
    let held = await running.sync.snapshot
    expectNotNil(held)
    // Still owed: no cursor to resume past it.
    let cursor = await running.sync.resumeCursor
    expectNil(cursor)
    await running.stop()
  }

  @Test func `a change after a failed requested reload keeps the sync running while the failure lasts`() async throws {
    let running = Running()
    try await running.until { running.isLive }
    running.failIdentities.with { $0 = true }
    await running.sync.requestReload()
    try await running.until { running.reads == 2 && running.isLive }
    let envelope = try JSONDecoder().decode(EventEnvelope.self, from: Data(envelopeJSON("e1", kind: "device_status", resource: "dev_x_1").utf8))
    let carriedOn = await running.sync.apply(envelope)
    expectTrue(carriedOn)
    expectEqual(running.reads, 3)
    expectTrue(running.isLive)
    // Read once the failure has passed.
    running.failIdentities.with { $0 = false }
    let next = try JSONDecoder().decode(EventEnvelope.self, from: Data(envelopeJSON("e2", kind: "device_status", resource: "dev_x_1").utf8))
    let carriedOnAgain = await running.sync.apply(next)
    expectTrue(carriedOnAgain)
    expectEqual(running.reads, 4)
    await running.stop()
  }

  @Test func `cancelling a change that waits for a requested reload cancels the reload`() async throws {
    let running = Running()
    try await running.until { running.isLive }
    running.held.with { $0 = true }
    await running.sync.requestReload()
    try await running.until { running.reads == 2 }
    let envelope = try JSONDecoder().decode(EventEnvelope.self, from: Data(envelopeJSON("e1", kind: "device_status", resource: "dev_x_1").utf8))
    let applied = Task { await running.sync.apply(envelope) }
    try await Task.sleep(for: .milliseconds(30))
    applied.cancel()
    running.held.with { $0 = false }
    _ = await applied.value
    try await Task.sleep(for: .milliseconds(80))
    // The cancelled read stored nothing.
    expectEqual(running.snapshotCount, 1)
    await running.stop()
  }

  @Test func `a write naming a stale identity reads the snapshot again once and is not sent again`() async throws {
    let running = Running()
    try await running.until { running.isLive }
    let client = makeClient(running.transport)
    for (n, key) in ["idem_1", "idem_2"].enumerated() {
      do {
        _ = try await client.leaveChannel(channelID: "chan_x_1", identityID: "ident_old", idempotencyKey: key)
        Issue.record("the write succeeded")
      } catch let error as ReaderAPIError {
        await running.sync.requestReload(after: error)
      }
      try await running.until { running.snapshotCount == 2 && running.isLive }
      try await Task.sleep(for: .milliseconds(50))
      expectEqual(running.reads, 2)
      expectEqual(running.transport.requests.count { $0.method == .delete }, n + 1)
    }
    // Another failure reads nothing.
    running.at(60)
    await running.sync.requestReload(after: .forbidden(nil))
    try await Task.sleep(for: .milliseconds(50))
    expectEqual(running.reads, 2)
    await running.stop()
  }

  @Test func `a reload request before the sync runs does nothing`() async {
    let (sync, transport) = Self.make(Server(), scripts: [])
    await sync.requestReload()
    expectTrue(transport.requests.isEmpty)
    let status = await sync.status
    expectEqual(status, .connecting)
  }

  // MARK: Staged load

  static func conversationIDs(_ count: Int) -> [String: [Int]] {
    Dictionary(uniqueKeysWithValues: (1...count).map { ("conv_\($0)", [$0]) })
  }

  /// The server's answers, except that history reads never come back.
  static func withoutHistories(_ server: Server) -> MockTransport.Handler {
    let base = server.handler
    return { request in
      if request.url.path.hasSuffix("/messages") { try await Task.sleep(for: .seconds(3600)) }
      return try await base(request)
    }
  }

  @Test func `the lists are published while no history has been answered`() async throws {
    let server = Server()
    server.set { $0.history = Self.conversationIDs(3) }
    let (sync, transport) = Self.make(server, scripts: [], prefetch: 10, handler: Self.withoutHistories(server))
    let task = Task { await sync.run() }
    let limit = Self.deadline(task)
    var updates: [SyncUpdate] = []
    for await update in sync.updates {
      updates.append(update)
      if case .status(.live) = update { break }
    }
    task.cancel()
    limit.cancel()
    await task.value

    let first = try unwrap(Self.snapshots(updates).first)
    expectEqual(first.conversations.count, 3)
    expectTrue(first.messages.isEmpty)
    let statuses = Self.statuses(updates)
    expectEqual(Array(statuses.prefix(3)), [.connecting, .loading, .connecting])
    let paths = transport.requests.map(\.url.path)
    let stream = try unwrap(paths.firstIndex { $0.hasSuffix("/events") })
    expectTrue(paths[..<stream].allSatisfy { !$0.hasSuffix("/messages") })
  }

  @Test func `the requests before the stream opens do not grow with the conversations`() async throws {
    var counts: [Int] = []
    for count in [1, 40] {
      let server = Server()
      server.set { $0.history = Self.conversationIDs(count) }
      let (sync, transport) = Self.make(server, scripts: [], prefetch: 10)
      _ = await Self.run(sync) { Self.statuses($0).contains { if case .live = $0 { true } else { false } } }
      let paths = transport.requests.map(\.url.path)
      try counts.append(unwrap(paths.firstIndex { $0.hasSuffix("/events") }))
    }
    expectEqual(counts[0], counts[1])
  }

  @Test func `the most recent histories are read in the background, a few at a time`() async {
    let server = Server()
    server.set { $0.history = Self.conversationIDs(30) }
    let flight = Lock((now: 0, most: 0))
    let base = server.handler
    let (sync, transport) = Self.make(server, scripts: [], prefetch: 10) { request in
      guard request.url.path.hasSuffix("/messages") else { return try await base(request) }
      flight.with { $0.now += 1; $0.most = max($0.most, $0.now) }
      // Held until as many as are allowed are under way, so a busy host cannot answer one before the next is asked; then a moment more,
      // in which one too many would show. A sync that asks fewer at once is let go by the deadline and fails below.
      while flight.with({ $0.most }) < AccountSync.maximumConcurrentPrefetches {
        try await Task.sleep(for: .milliseconds(5))
      }
      try await Task.sleep(for: .milliseconds(20))
      flight.with { $0.now -= 1 }
      return try await base(request)
    }
    let run = Task { await sync.run() }
    let limit = Self.deadline(run)
    var updates: [SyncUpdate] = []
    for await update in sync.updates {
      updates.append(update)
      if Self.snapshots(updates).last?.messages.count == 10 { break }
    }
    limit.cancel()
    run.cancel()
    await run.value
    expectEqual(Self.snapshots(updates).last?.messages.count, 10)
    expectEqual(Self.count(transport, "/messages"), 10)
    expectEqual(flight.with { $0.most }, AccountSync.maximumConcurrentPrefetches)
  }

  /// Cancels a run that has not ended by itself, so a broken one fails a test instead of
  /// hanging it. On the wall clock, so no shorter than `testWaitLimit`: a loaded host holds a
  /// run that works for longer than it takes one to break.
  static func deadline(_ run: Task<Void, Never>) -> Task<Void, any Error> {
    Task {
      try await Task.sleep(for: testWaitLimit)
      run.cancel()
    }
  }

  /// Runs `body` against a live sync.
  static func live(_ sync: AccountSync, _ body: () async throws -> Void) async rethrows {
    let task = Task { await sync.run() }
    let limit = deadline(task)
    defer { limit.cancel() }
    for await update in sync.updates {
      if case .status(.live) = update { break }
    }
    try await body()
    task.cancel()
    await task.value
  }

  @Test func `opening a conversation reads its messages once`() async {
    let server = Server()
    server.set { $0.history["conv_1"] = [3, 2, 1] }
    let (sync, transport) = Self.make(server, scripts: [], perConversation: 2)
    await Self.live(sync) {
      async let first = sync.loadHistory(of: "conv_1")
      async let second = sync.loadHistory(of: "conv_1")
      let both = await [first, second]
      expectEqual(both, [true, true])
      let again = await sync.loadHistory(of: "conv_1")
      expectTrue(again)
      let held = await sync.snapshot
      expectEqual(Self.ids(held), ["m3", "m2"])
      expectEqual(held?.moreHistory, ["conv_1"])
      expectEqual(Self.count(transport, "/messages"), 1)
      let unknown = await sync.loadHistory(of: "conv_unknown")
      expectFalse(unknown)
    }
  }

  @Test func `a failed history read leaves it unloaded and can be asked again`() async {
    let server = Server()
    let failures = Lock(1)
    let base = server.handler
    let (sync, _) = Self.make(server, scripts: []) { request in
      if request.url.path.hasSuffix("/messages"), failures.with({ let n = $0; $0 = 0; return n }) == 1 {
        return jsonResponse(503, errorBody("synthetic", retryable: true))
      }
      return try await base(request)
    }
    await Self.live(sync) {
      let failed = await sync.loadHistory(of: "conv_1")
      expectFalse(failed)
      let held = await sync.snapshot
      expectEqual(held?.isHistoryLoaded("conv_1"), false)
      let retried = await sync.loadHistory(of: "conv_1")
      expectTrue(retried)
    }
  }

  @Test func `a user change found by a history read discards the account`() async {
    let server = Server()
    let cache = ReadModelCache()
    // The lists' two session reads are Alice; the one after the history is Bob.
    server.set { $0.bobAfterSessionReads = 2 }
    let (sync, _) = Self.make(server, scripts: [], cache: cache)
    let task = Task { await sync.run() }
    let limit = Self.deadline(task)
    defer { limit.cancel() }
    var updates: [SyncUpdate] = []
    for await update in sync.updates {
      updates.append(update)
      if case .status(.live) = update {
        let loaded = await sync.loadHistory(of: "conv_1")
        expectFalse(loaded)
      }
    }
    // The stream stays open by itself: the ending ended the run.
    await task.value
    expectEqual(Self.statuses(updates).last, .ended(.accountChanged))
    expectTrue(Self.snapshots(updates).allSatisfy(\.messages.isEmpty))
    let scopes = await cache.scopes
    expectTrue(scopes.isEmpty)
  }

  @Test func `a message event for an unloaded conversation reads its whole latest page`() async throws {
    let server = Server()
    server.set { $0.onConversationRead = { $0.history["conv_1"] = [4, 3, 2, 1] } }
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", "message")], ends: false)], perConversation: 2)
    let updates = await Self.run(sync) { Self.snapshots($0).count == 2 }
    expectEqual(Self.snapshots(updates).first?.isHistoryLoaded("conv_1"), false)
    let last = try unwrap(Self.snapshots(updates).last)
    expectEqual(Self.ids(last), ["m4", "m3"])
    expectTrue(last.moreHistory.contains("conv_1"))
  }

  @Test func `a conversation event for an unloaded conversation reads no messages`() async throws {
    let server = Server()
    let (sync, transport) = Self.make(server, scripts: [.frames([Self.event("e1", "conversation")], ends: false)])
    let updates = await Self.run(sync) { Self.snapshots($0).count == 2 }
    let last = try unwrap(Self.snapshots(updates).last)
    expectFalse(last.isHistoryLoaded("conv_1"))
    expectEqual(Self.count(transport, "/messages"), 0)
    expectEqual(Self.count(transport, "/conversations/conv_1"), 1)
  }

  @Test func `a history read during an event's refetch is not overwritten by it`() async {
    let server = Server()
    server.set { $0.history = Self.conversationIDs(2) }
    let asked = Lock(false)
    let release = Lock(false)
    let base = server.handler
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", "conversation", "conv_2")], ends: false)]) { request in
      if request.url.path.hasSuffix("/conversations/conv_2") {
        asked.with { $0 = true }
        await waitUntil { release.with { $0 } }
      }
      return try await base(request)
    }
    await Self.live(sync) {
      await waitUntil { asked.with { $0 } }
      let loaded = await sync.loadHistory(of: "conv_1")
      expectTrue(loaded)
      release.with { $0 = true }
      for await update in sync.updates {
        if case let .snapshot(snapshot) = update {
          expectEqual(Self.ids(snapshot), ["m1"])
          break
        }
      }
      let held = await sync.snapshot
      expectEqual(Self.ids(held), ["m1"])
    }
  }

  /// Holds the first `GET /messages`, answered with what the Backend held before, until
  /// `release` is set. `before` sees every other request first.
  static func holdingFirstHistory(
    _ server: Server, asked: Lock<Bool>, release: Lock<Bool>,
    before: @escaping @Sendable (HTTPRequest) async -> Void = { _ in }
  ) -> MockTransport.Handler {
    let base = server.handler
    let reads = Lock(0)
    return { request in
      guard request.url.path.hasSuffix("/messages") else {
        await before(request)
        return try await base(request)
      }
      let answer = try await base(request)
      if reads.with({ $0 += 1; return $0 }) == 1 {
        asked.with { $0 = true }
        await waitUntil { release.with { $0 } }
      }
      return answer
    }
  }

  /// A `message` event files the newer page while the read is under way (the read must not
  /// overwrite it); a `conversation` event must not lose its change to that read.
  @Test(arguments: ["message", "conversation"])
  func `an event during a history read is not lost to it`(kind: String) async {
    let server = Server()
    let asked = Lock(false)
    let release = Lock(false)
    let handler = Self.holdingFirstHistory(server, asked: asked, release: release) { request in
      if request.url.path.hasSuffix("/conversations/conv_1") {
        await waitUntil { asked.with { $0 } }
        server.set { $0.history["conv_1"] = [2, 1] }
      }
    }
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", kind)], ends: false)], handler: handler)
    let task = Task { await sync.run() }
    let limit = Self.deadline(task)
    defer { limit.cancel() }
    var read: Task<Bool, Never>?
    var snapshots = 0
    for await update in sync.updates {
      if case .status(.live) = update { read = Task { await sync.loadHistory(of: "conv_1") } }
      if case .snapshot = update {
        snapshots += 1
        // The first is the lists, the second the event's.
        if snapshots == 2 { break }
      }
    }
    release.with { $0 = true }
    let loaded = await read?.value
    expectEqual(loaded, true)
    let held = await sync.snapshot
    expectEqual(Self.ids(held), ["m2", "m1"])
    task.cancel()
    await task.value
  }

  @Test func `a history read begun before the lists were read again is read once more`() async {
    let server = Server()
    let asked = Lock(false)
    let release = Lock(false)
    let lists = Lock(0)
    let handler = Self.holdingFirstHistory(server, asked: asked, release: release) { request in
      if request.url.path.hasSuffix("/identities"), lists.with({ $0 += 1; return $0 }) == 2 {
        await waitUntil { asked.with { $0 } }
        server.set { $0.history["conv_1"] = [2, 1] }
      }
    }
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", "resync_required", nil)], ends: false)],
                              handler: handler)
    let task = Task { await sync.run() }
    let limit = Self.deadline(task)
    defer { limit.cancel() }
    var read: Task<Bool, Never>?
    var snapshots = 0
    for await update in sync.updates {
      if read == nil, case .status(.live) = update { read = Task { await sync.loadHistory(of: "conv_1") } }
      if case .snapshot = update {
        snapshots += 1
        if snapshots == 2 { break }
      }
    }
    release.with { $0 = true }
    let loaded = await read?.value
    expectEqual(loaded, true)
    let held = await sync.snapshot
    expectEqual(Self.ids(held), ["m2", "m1"])
    task.cancel()
    await task.value
  }

  @Test func `a prefetch started again keeps to the limit of reads in flight`() async {
    let server = Server()
    server.set {
      $0.history = Self.conversationIDs(6)
      for n in 1...3 {
        $0.activity["conv_\(n)"] = "2030-01-15T09:30:00Z"
      }
    }
    let flight = Lock((now: 0, most: 0))
    let release = Lock(false)
    let lists = Lock(0)
    let base = server.handler
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", "resync_required", nil)], ends: false)],
                              prefetch: 3) { request in
      if request.url.path.hasSuffix("/identities"), lists.with({ $0 += 1; return $0 }) == 2 {
        // Read again with the first three under way, and the other three now the most recent.
        await waitUntil { flight.with { $0.now } == 3 }
        server.set { for n in 4...6 {
          $0.activity["conv_\(n)"] = "2030-01-15T09:45:00Z"
        } }
      }
      guard request.url.path.hasSuffix("/messages") else { return try await base(request) }
      flight.with { $0.now += 1; $0.most = max($0.most, $0.now) }
      await waitUntil { release.with { $0 } }
      flight.with { $0.now -= 1 }
      return try await base(request)
    }
    let task = Task { await sync.run() }
    let limit = Self.deadline(task)
    defer { limit.cancel() }
    var live = 0
    for await update in sync.updates {
      if case .status(.live) = update {
        live += 1
        // The stream's opening, then the end of the reload.
        if live == 2 { break }
      }
    }
    try? await Task.sleep(for: .milliseconds(200))
    expectEqual(flight.with { $0.most }, AccountSync.maximumConcurrentPrefetches)
    release.with { $0 = true }
    for await update in sync.updates {
      if case let .snapshot(snapshot) = update, (4...6).allSatisfy({ snapshot.isHistoryLoaded("conv_\($0)") }) { break }
    }
    let held = await sync.snapshot
    expectTrue((4...6).allSatisfy { held?.isHistoryLoaded("conv_\($0)") == true })
    expectEqual(flight.with { $0.most }, AccountSync.maximumConcurrentPrefetches)
    task.cancel()
    await task.value
  }

  @Test func `asking for a held history publishes it again`() async {
    let server = Server()
    let cache = await Self.held(server)
    let (sync, transport) = Self.make(server, scripts: [], cache: cache, resumeFrom: "c0")
    let task = Task { await sync.run() }
    let limit = Self.deadline(task)
    defer { limit.cancel() }
    var published: ReadSnapshot?
    for await update in sync.updates {
      if case .status(.live) = update {
        let loaded = await sync.loadHistory(of: "conv_1")
        expectTrue(loaded)
      }
      if case let .snapshot(snapshot) = update {
        published = snapshot
        break
      }
    }
    expectEqual(Self.ids(published), ["m1"])
    expectEqual(Self.count(transport, "/messages"), 0)
    task.cancel()
    await task.value
  }

  /// A background read's plain 401 can arrive before the stream's `session_revoked`. It
  /// must not end the sync as a sign-out, which would keep what a revocation purges.
  @Test func `a background read's 401 leaves a revocation to the stream`() async {
    let server = Server()
    let refused = Lock(false)
    let devices = Lock(0)
    let base = server.handler
    let (sync, _) = Self.make(server, scripts: [.frames([
      Self.event("e1", "device_status", "dev_x_1"), Self.event("e2", "session_revoked", nil),
    ])], prefetch: 1) { request in
      if request.url.path.hasSuffix("/messages") {
        refused.with { $0 = true }
        return jsonResponse(401, errorBody("unauthenticated"))
      }
      if request.url.path.hasSuffix("/devices"), devices.with({ $0 += 1; return $0 }) == 2 {
        await waitUntil { refused.with { $0 } }
        try await Task.sleep(for: .milliseconds(50))
      }
      return try await base(request)
    }
    let updates = await Self.run(sync) { _ in false }
    expectEqual(Self.statuses(updates).last, .ended(.revoked))
  }

  // MARK: Cut off

  /// Returns for the first-byte bound only once `release` is set; every other sleep waits.
  private struct GatedSleeper: Sleeper {
    let bound: Duration
    let release: Lock<Bool>
    let returned = Lock(false)

    func sleep(for duration: Duration) async throws {
      guard duration == bound else { return try await Task.sleep(for: .seconds(3600)) }
      while !release.with({ $0 }) {
        try await Task.sleep(for: .milliseconds(5))
      }
      returned.with { $0 = true }
    }
  }

  private static func firstByteBound(_ bound: Duration) -> EventStreamConfiguration {
    var configuration = EventStreamConfiguration()
    configuration.firstByteTimeout = bound
    return configuration
  }

  /// Runs until the stream is live for the second time, or the run ends, or the limit.
  private static func untilLiveTwice(_ sync: AccountSync) async -> [SyncStatus] {
    let task = Task { await sync.run() }
    let limit = deadline(task)
    var statuses: [SyncStatus] = []
    var live = 0
    for await update in sync.updates {
      guard case let .status(status) = update else { continue }
      statuses.append(status)
      if case .live = status { live += 1 }
      if live == 2 { break }
    }
    limit.cancel()
    task.cancel()
    await task.value
    return statuses
  }

  @Test func `an opened stream that sends nothing is dropped and reconnected`() async {
    let server = Server()
    let bound = Duration.seconds(7)
    let (sync, transport) = Self.make(server, scripts: [StreamScript(endsCleanly: false)],
                                      sleeper: SelectiveSleeper(instantFor: bound), stream: Self.firstByteBound(bound))
    let statuses = await Self.untilLiveTwice(sync)
    expectTrue(statuses.contains { if case .reconnecting(attempt: 1, _) = $0 { true } else { false } })
    expectEqual(Self.count(transport, "/events"), 2)
  }

  @Test func `a stream that has sent a heartbeat outlives the first-byte bound`() async {
    let server = Server()
    let bound = Duration.seconds(7)
    let sleeper = GatedSleeper(bound: bound, release: Lock(false))
    let script = StreamScript.frames([": heartbeat\n", Self.event("e1", "device_status", "dev_x_1")], ends: false)
    let (sync, transport) = Self.make(server, scripts: [script], sleeper: sleeper, stream: Self.firstByteBound(bound))
    let task = Task { await sync.run() }
    let limit = Self.deadline(task)
    defer { limit.cancel() }
    var snapshots = 0
    for await update in sync.updates {
      // The lists, then the event's: the bytes are read by now.
      if case .snapshot = update { snapshots += 1 }
      if snapshots == 2 { break }
    }
    sleeper.release.with { $0 = true }
    await waitUntil { sleeper.returned.with { $0 } }
    try? await Task.sleep(for: .milliseconds(100))
    let status = await sync.status
    let live = if case .live = status { true } else { false }
    expectTrue(live)
    expectEqual(Self.count(transport, "/events"), 1)
    task.cancel()
    await task.value
  }

  @Test func `a stream request cancelled by the system is reconnected`() async {
    let server = Server()
    let (sync, transport) = Self.make(server, scripts: [
      StreamScript(), StreamScript(openError: URLError(.cancelled)),
    ])
    let statuses = await Self.untilLiveTwice(sync)
    expectTrue(statuses.contains { if case .reconnecting = $0 { true } else { false } })
    expectEqual(Self.count(transport, "/events"), 3)
  }

  @Test func `the cursor resumes a new sync only when its changes were read`() async {
    let server = Server()
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", "device_status", "dev_x_1")], ends: false)])
    _ = await Self.run(sync) { Self.snapshots($0).count == 2 }
    let read = await sync.resumeCursor
    expectEqual(read, "e1")

    server.set { $0.conversationFailures = [503] }
    let (failing, transport) = Self.make(server, scripts: [.frames([Self.event("e2", "message")], ends: false)])
    let task = Task { await failing.run() }
    let limit = Self.deadline(task)
    defer { limit.cancel() }
    await waitUntil { Self.count(transport, "/conversations/conv_1") == 1 }
    try? await Task.sleep(for: .milliseconds(100))
    let cursor = await failing.cursor
    expectEqual(cursor, "e2")
    let unread = await failing.resumeCursor
    expectNil(unread)
    task.cancel()
    await task.value
  }

  @Test(arguments: ["message", "resync_required"])
  func `a cut off change leaves no cursor to resume from`(kind: String) async {
    let server = Server()
    let lists = Lock(0)
    let asked = Lock(false)
    let base = server.handler
    let (sync, _) = Self.make(server, scripts: [.frames([Self.event("e1", kind)], ends: false)]) { request in
      let isEventRead = request.url.path.hasSuffix("/conversations/conv_1")
        || (request.url.path.hasSuffix("/identities") && lists.with { $0 += 1; return $0 } == 2)
      if isEventRead {
        asked.with { $0 = true }
        try await Task.sleep(for: .seconds(3600))
      }
      return try await base(request)
    }
    let task = Task { await sync.run() }
    let limit = Self.deadline(task)
    defer { limit.cancel() }
    await waitUntil { asked.with { $0 } }
    let during = await sync.resumeCursor
    expectNil(during)
    task.cancel()
    await task.value
    let after = await sync.resumeCursor
    expectNil(after)
  }

  // MARK: Bounds and merge

  @Test func `remembered event ids are bounded`() async throws {
    let server = Server()
    let (sync, _) = Self.make(server, scripts: [])
    let envelope = { (id: String) in
      try JSONDecoder().decode(EventEnvelope.self, from: Data(envelopeJSON(id, kind: "typing_started", resource: nil).utf8))
    }
    for i in 0...AccountSync.rememberedEventIDs {
      _ = try await sync.apply(envelope("e\(i)"))
    }
    _ = try await sync.apply(envelope("e_last"))
    _ = try await sync.apply(envelope("e\(AccountSync.rememberedEventIDs)"))
    let afterReplay = await sync.cursor
    expectEqual(afterReplay, "e_last")
    _ = try await sync.apply(envelope("e0"))
    let afterForgotten = await sync.cursor
    expectEqual(afterForgotten, "e0")
  }

  @Test func `merge keeps one copy per id, the fresh one, newest first`() throws {
    let decode = { (n: Int, text: String) -> Message in
      var o = Server.message(n, conv: "c", secret: "")
      o["content"] = ["kind": "text", "text": text]
      return try JSONDecoder().decode(Message.self, from: jsonData(o))
    }
    let merged = try mergeNewestFirst([decode(3, "new"), decode(2, "fresh")], [decode(2, "held"), decode(1, "held")])
    expectEqual(merged.map(\.messageID), ["m3", "m2", "m1"])
    expectEqual(merged[1].content.text, "fresh")
  }
}
