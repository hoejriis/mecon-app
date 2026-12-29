import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct ReadModelTests {
  // MARK: Synthetic Backend

  /// One synthetic user's data. `secret` is text that must never appear in another
  /// account's snapshot.
  /// Immutable once built; `@unchecked` only because the identity rows are JSON objects.
  struct Account: @unchecked Sendable {
    var userID: String
    var secret: String
    var identities: [[String: Any]]
    var conversations: [String] = ["conv_x_1"]
    var messaging = "available"
    var devices = "available"
  }

  static func identity(_ id: String, canSend: Bool = true, primary: Bool? = nil, auth: String? = nil, device: String? = "dev_x_1") -> [String: Any] {
    var o: [String: Any] = [
      "id": id, "display_name": "Identity \(id)", "public_key_prefix": "ab12",
      "device_id": device as Any? ?? NSNull(), "can_send": canSend,
    ]
    if let primary { o["primary"] = primary }
    if let auth { o["send_authorization"] = auth }
    return o
  }

  static func list(_ items: [[String: Any]], next: String? = nil) -> Data {
    jsonData(["items": items, "next_cursor": next as Any? ?? NSNull(), "as_of": "2030-01-15T10:00:00Z"] as [String: Any])
  }

  static func message(_ id: String, conv: String, text: String) -> [String: Any] {
    [
      "message_id": id, "conversation_id": conv, "identity_id": NSNull(), "direction": "inbound", "sender_label": "Peer",
      "source_path": "backend", "observed_at": "2030-01-15T09:00:00Z", "content": ["kind": "text", "text": text],
    ]
  }

  /// The shared synthetic session, with this account's user.
  static func session(_ a: Account) -> Data {
    let base = sessionData(messaging: a.messaging, devices: a.devices, events: "unavailable")
    var object = (try? JSONSerialization.jsonObject(with: base) as? [String: Any]) ?? [:]
    object["user"] = ["id": a.userID, "display_name": "User \(a.userID)"]
    return jsonData(object)
  }

  /// Serves one account. Every message text, title and name carries the account's secret.
  static func backend(_ a: Account) -> MockTransport.Handler {
    { request in
      let path = request.url.path
      if path.hasSuffix("/session") { return jsonResponse(session(a)) }
      if path.hasSuffix("/devices") {
        return jsonResponse(list([[
          "id": "dev_x_1", "role": "companion", "label": "Device \(a.secret)", "capability_evidence": [:] as [String: Bool],
          "reachability": "online", "observed_at": "2030-01-15T09:00:00Z",
        ]]))
      }
      if path.hasSuffix("/identities") { return jsonResponse(list(a.identities)) }
      if path.hasSuffix("/conversations") {
        return jsonResponse(list(a.conversations.map {
          [
            "id": $0, "identity_id": "ident_x_1", "target": ["kind": "contact", "id": "contact_x_1"], "title": "Chat \(a.secret)",
            "unread_count": 0, "last_activity_at": "2030-01-15T09:00:00Z",
          ] as [String: Any]
        }))
      }
      if path.hasSuffix("/messages") {
        let conv = request.url.pathComponents.dropLast().last ?? ""
        return jsonResponse(list([message("msg_\(conv)", conv: conv, text: "Text \(a.secret)")]))
      }
      if path.hasSuffix("/contacts") {
        return jsonResponse(list([["id": "contact_x_1", "display_name": "Contact \(a.secret)", "public_key_prefix": "cd34", "last_heard_at": NSNull()]]))
      }
      if path.hasSuffix("/channels") {
        return jsonResponse(list([["id": "chan_x_1", "name": "Channel \(a.secret)", "visibility": "private", "hash": "5f"]]))
      }
      return HTTPResponse(status: 500)
    }
  }

  static let alice = Account(userID: "usr_synthetic_alice", secret: "ALICE-ONLY-7f3a", identities: [identity("ident_x_1", primary: true)])
  static let bob = Account(userID: "usr_synthetic_bob", secret: "BOB-ONLY-91c2", identities: [identity("ident_x_1", primary: true)])

  static func client(_ host: String, _ transport: MockTransport) -> ReaderAPIClient {
    ReaderAPIClient(
      baseURL: URL(string: "https://\(host)/api/reader/v1")!, transport: transport, eventTransport: transport,
      sleeper: SystemSleeper(), backoffSleeper: RecordingSleeper()
    )
  }

  static func load(_ host: String, _ handler: @escaping MockTransport.Handler) async throws -> ReadSnapshot {
    try await load(ReadModelLoader(client: client(host, MockTransport(handler: handler))))
  }

  /// The lists, then every conversation's history, as opening each of them would.
  static func load(_ loader: ReadModelLoader) async throws -> ReadSnapshot {
    var snapshot = try await loader.load()
    for conversation in snapshot.conversations {
      let history = try await loader.history(of: conversation.id)
      snapshot.messages[conversation.id] = history.messages
      if history.more { snapshot.moreHistory.insert(conversation.id) }
    }
    return snapshot
  }

  /// Every string a snapshot would show a user.
  static func shownText(_ s: ReadSnapshot) -> [String] {
    [s.user.displayName] + s.devices.map(\.label) + s.identities.map(\.displayName) + s.conversations.map(\.title)
      + s.contacts.map(\.displayName) + s.channels.map(\.name) + s.messages.values.flatMap { $0.map(\.content.text) }
  }

  // MARK: Isolation

  @Test func `two accounts on two hosts never see each other's text`() async throws {
    let cache = ReadModelCache()
    let a = try await Self.load("reader-a.example.invalid", Self.backend(Self.alice))
    let b = try await Self.load("reader-b.example.invalid", Self.backend(Self.bob))
    try await cache.store(a, for: a.scope)
    try await cache.store(b, for: b.scope)

    let storedA = await cache.snapshot(for: AccountScope(host: "reader-a.example.invalid", userID: "usr_synthetic_alice"))
    let storedB = await cache.snapshot(for: AccountScope(host: "READER-B.example.invalid", userID: "usr_synthetic_bob"))
    let gotA = try unwrap(storedA)
    let gotB = try unwrap(storedB)
    expectTrue(Self.shownText(gotA).allSatisfy { !$0.contains("BOB-ONLY") })
    expectTrue(Self.shownText(gotB).allSatisfy { !$0.contains("ALICE-ONLY") })
    expectTrue(Self.shownText(gotA).contains("Text ALICE-ONLY-7f3a"))
    expectTrue(Self.shownText(gotB).contains("Text BOB-ONLY-91c2"))

    // Another user on the same host, or the same user on another host, gets nothing.
    let crossUser = await cache.snapshot(for: AccountScope(host: "reader-a.example.invalid", userID: "usr_synthetic_bob"))
    let crossHost = await cache.snapshot(for: AccountScope(host: "reader-b.example.invalid", userID: "usr_synthetic_alice"))
    expectNil(crossUser)
    expectNil(crossHost)

    await cache.discard(a.scope)
    let afterA = await cache.snapshot(for: a.scope)
    let afterB = await cache.snapshot(for: b.scope)
    expectNil(afterA)
    expectNotNil(afterB)
  }

  @Test func `two users on one host are scoped apart`() async throws {
    let host = "reader.example.invalid"
    let a = try await Self.load(host, Self.backend(Self.alice))
    let b = try await Self.load(host, Self.backend(Self.bob))
    expectEqual(a.scope, AccountScope(host: host, userID: "usr_synthetic_alice"))
    expectTrue(a.scope != b.scope)
    let cache = ReadModelCache()
    try await cache.store(a, for: a.scope)
    try await cache.store(b, for: b.scope)
    await cache.discard(host: "READER.example.invalid")
    let left = await cache.scopes
    expectTrue(left.isEmpty)
  }

  @Test func `a snapshot is refused under another scope`() async throws {
    let a = try await Self.load("reader-a.example.invalid", Self.backend(Self.alice))
    let cache = ReadModelCache()
    let bobScope = AccountScope(host: "reader-a.example.invalid", userID: "usr_synthetic_bob")
    do { try await cache.store(a, for: bobScope); failTest() } catch { expectEqual(error as? ReadModelError, .scopeMismatch) }
    let stored = await cache.snapshot(for: bobScope)
    expectNil(stored)
  }

  @Test func `a user change during the load keeps nothing`() async throws {
    let calls = Lock(0)
    let aliceHandler = Self.backend(Self.alice)
    let bobHandler = Self.backend(Self.bob)
    let handler: MockTransport.Handler = { request in
      if request.url.path.hasSuffix("/session") {
        let n = calls.with { $0 += 1; return $0 }
        return try await (n == 1 ? aliceHandler : bobHandler)(request)
      }
      return try await aliceHandler(request)
    }
    do {
      _ = try await Self.load("reader-a.example.invalid", handler)
      failTest()
    } catch { expectEqual(error as? ReadModelError, .accountChanged) }
  }

  @Test func `a message filed under another conversation is dropped`() async throws {
    let base = Self.backend(Self.alice)
    let s = try await Self.load("reader-a.example.invalid") { request in
      if request.url.path.hasSuffix("/messages") {
        return jsonResponse(Self.list([
          Self.message("msg_own", conv: "conv_x_1", text: "own"),
          Self.message("msg_stray", conv: "conv_other", text: "stray"),
          Self.message("msg_own", conv: "conv_x_1", text: "own again"),
        ], next: "more_1"))
      }
      return try await base(request)
    }
    expectEqual(s.history(of: "conv_x_1").map(\.messageID), ["msg_own"])
    expectEqual(s.history(of: "conv_x_1").map(\.content.text), ["own"])
    expectNil(s.messages["conv_other"])
    expectEqual(s.moreHistory, ["conv_x_1"])
  }

  // MARK: Reads

  @Test func `the load sends only GETs`() async throws {
    let transport = MockTransport(handler: Self.backend(Self.alice))
    _ = try await Self.load(ReadModelLoader(client: Self.client("reader-a.example.invalid", transport)))
    let requests = transport.requests
    let paths = Set(requests.map(\.url.lastPathComponent))
    expectEqual(paths, ["session", "devices", "identities", "conversations", "contacts", "channels", "messages"])
    expectTrue(requests.allSatisfy { $0.method == .get })
    expectTrue(requests.allSatisfy { $0.header("X-CSRF-Token") == nil })
  }

  @Test func `the load reads the lists and no messages`() async throws {
    let transport = MockTransport(handler: Self.backend(Self.alice))
    let s = try await ReadModelLoader(client: Self.client("reader-a.example.invalid", transport)).load()
    expectFalse(s.conversations.isEmpty)
    expectFalse(s.contacts.isEmpty)
    expectFalse(s.isHistoryLoaded("conv_x_1"))
    expectEqual(transport.requests.count { $0.url.path.hasSuffix("/messages") }, 0)
  }

  @Test func `unavailable capabilities are not read`() async throws {
    var account = Self.alice
    account.messaging = "unavailable"
    account.devices = "forbidden"
    let transport = MockTransport(handler: Self.backend(account))
    let s = try await ReadModelLoader(client: Self.client("reader-a.example.invalid", transport)).load()
    expectTrue(s.devices.isEmpty && s.identities.isEmpty && s.conversations.isEmpty && s.channels.isEmpty)
    expectTrue(transport.requests.allSatisfy { $0.url.path.hasSuffix("/session") })
  }

  @Test func `paging follows cursors, stops on a repeated cursor and drops repeated ids`() async throws {
    let base = Self.backend(Self.alice)
    let transport = MockTransport { request in
      if request.url.path.hasSuffix("/contacts") {
        let cursor = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "cursor" }?.value
        let c: (String) -> [String: Any] = { ["id": $0, "display_name": $0, "public_key_prefix": "cd34", "last_heard_at": NSNull()] }
        switch cursor {
        case nil: return jsonResponse(Self.list([c("contact_1"), c("contact_2")], next: "p2"))
        case "p2": return jsonResponse(Self.list([c("contact_2"), c("contact_3")], next: "p3"))
        default: return jsonResponse(Self.list([c("contact_4")], next: "p3"))
        }
      }
      return try await base(request)
    }
    let s = try await ReadModelLoader(client: Self.client("reader-a.example.invalid", transport)).load()
    expectEqual(s.contacts.map(\.id), ["contact_1", "contact_2", "contact_3", "contact_4"])
    expectEqual(transport.requests.count { $0.url.path.hasSuffix("/contacts") }, 3)
  }

  @Test func `an endless cursor chain stops at the page bound`() async throws {
    let base = Self.backend(Self.alice)
    let n = Lock(0)
    _ = try await Self.load("reader-a.example.invalid") { request in
      if request.url.path.hasSuffix("/conversations") {
        let i = n.with { $0 += 1; return $0 }
        return jsonResponse(Self.list([], next: "c\(i)"))
      }
      return try await base(request)
    }
    expectEqual(n.with { $0 }, ReadModelLoader.maximumPages)
  }

  @Test func `draft lists a Backend does not serve read as empty`() async throws {
    let base = Self.backend(Self.alice)
    let s = try await Self.load("reader-a.example.invalid") { request in
      let path = request.url.path
      if path.hasSuffix("/contacts") || path.hasSuffix("/channels") { return jsonResponse(404, errorBody("not_found")) }
      return try await base(request)
    }
    expectEqual(s.unservedLists, ["contacts", "channels"])
    expectTrue(s.contacts.isEmpty && s.channels.isEmpty)
    expectFalse(s.conversations.isEmpty)
  }

  @Test func `another error on a draft list fails the load`() async throws {
    let base = Self.backend(Self.alice)
    do {
      _ = try await Self.load("reader-a.example.invalid") { request in
        request.url.path.hasSuffix("/channels") ? jsonResponse(403, errorBody("forbidden")) : try await base(request)
      }
      failTest()
    } catch {
      guard case .forbidden = error as? ReaderAPIError else { failTest("\(error)"); return }
    }
  }

  // MARK: Identities

  @Test func `identity roles`() async throws {
    var account = Self.alice
    account.identities = [
      Self.identity("ident_b", primary: false, auth: "authorized"),
      Self.identity("ident_a", primary: true, auth: "authorized"),
      Self.identity("ident_c", canSend: false, primary: false, auth: "receive_only", device: "dev_x_2"),
      Self.identity("ident_d", canSend: false, primary: false, auth: "device_absent", device: nil),
    ]
    let s = try await Self.load("reader-a.example.invalid", Self.backend(account))
    let roles = Dictionary(uniqueKeysWithValues: s.identities.map { ($0.id, s.role(of: $0)) })
    expectEqual(roles, ["ident_a": .primary, "ident_b": .alternate, "ident_c": .receiveOnly, "ident_d": .deviceAbsent])
    expectEqual(s.identities(onDevice: "dev_x_1").map(\.id), ["ident_b", "ident_a"])
  }

  @Test func `without the primary marker the lowest-id sendable identity is primary`() async throws {
    var account = Self.alice
    account.identities = [Self.identity("ident_b"), Self.identity("ident_a", canSend: false), Self.identity("ident_c")]
    let s = try await Self.load("reader-a.example.invalid", Self.backend(account))
    expectEqual(s.primaryIdentity?.id, "ident_b")
    let roles = s.identities.map { s.role(of: $0) }
    expectEqual(roles, [.primary, .receiveOnly, .alternate])
  }

  @Test func `a Backend that marks no identity primary has none`() async throws {
    var account = Self.alice
    account.identities = [Self.identity("ident_a", primary: false), Self.identity("ident_b", primary: false)]
    let s = try await Self.load("reader-a.example.invalid", Self.backend(account))
    expectNil(s.primaryIdentity)
    expectEqual(s.role(of: s.identities[0]), .alternate)
  }

  @Test func `conversations of an identity, most recent first`() async throws {
    var account = Self.alice
    account.conversations = ["conv_x_1", "conv_x_2"]
    let base = Self.backend(account)
    let s = try await Self.load("reader-a.example.invalid") { request in
      if request.url.path.hasSuffix("/conversations") {
        let conv: (String, String, String) -> [String: Any] = { id, ident, at in
          [
            "id": id, "identity_id": ident, "target": ["kind": "channel", "id": "chan_x_1"], "title": id,
            "unread_count": 0, "last_activity_at": at,
          ]
        }
        return jsonResponse(Self.list([
          conv("conv_old", "ident_x_1", "2030-01-15T08:00:00Z"),
          conv("conv_other", "ident_x_2", "2030-01-15T09:30:00Z"),
          conv("conv_new", "ident_x_1", "2030-01-15T09:00:00Z"),
        ]))
      }
      return try await base(request)
    }
    expectEqual(s.conversations(of: "ident_x_1").map(\.id), ["conv_new", "conv_old"])
  }

  // MARK: Contract fixtures

  @Test func `channel and contact fixtures decode`() throws {
    let withHash = try JSONDecoder().decode(Page<Channel>.self, from: Contract.fixture("channels-list"))
    expectEqual(withHash.items.map(\.hash), ["11", "5f"])
    expectEqual(withHash.items[1].visibility, .private)
    let noHash = try JSONDecoder().decode(Page<Channel>.self, from: Contract.fixture("channels-list-no-hash"))
    expectEqual(noHash.items.map(\.hash), [nil, nil])

    let badHash = jsonData(["id": "chan_1", "name": "x", "visibility": "public", "hash": "5F"])
    try expectThrows(JSONDecoder().decode(Channel.self, from: badHash))
    let contact = jsonData(["id": "c_1", "display_name": "x", "public_key_prefix": "ab", "kind": "satellite", "last_heard_at": NSNull()] as [String: Any])
    try expectEqual(JSONDecoder().decode(Contact.self, from: contact).kind, .unknown)
    let badPrefix = jsonData(["id": "c_1", "display_name": "x", "public_key_prefix": "AB", "last_heard_at": NSNull()] as [String: Any])
    try expectThrows(JSONDecoder().decode(Contact.self, from: badPrefix))
  }
}
