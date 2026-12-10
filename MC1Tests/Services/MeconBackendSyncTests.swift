import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// A synthetic Backend for one signed-in user. Its event stream sends the given frames
/// and then stays open until the reader goes away.
private final class FakeBackend: HTTPTransport, EventStreamTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var sessionValid = true
  private var requests: [HTTPRequest] = []
  let streamFrames: [String]
  /// After the stream has sent its frames, the session is no longer valid.
  let revokeAfterStream: Bool

  init(streamFrames: [String] = [], revokeAfterStream: Bool = false) {
    self.streamFrames = streamFrames
    self.revokeAfterStream = revokeAfterStream
  }

  var methods: [HTTPMethod] {
    lock.withLock { requests.map(\.method) }
  }

  /// The POST requests, as path and body.
  var posts: [(path: String, body: Data?)] {
    lock.withLock { requests.filter { $0.method == .post }.map { ($0.url.path, $0.body) } }
  }

  private static func json(_ object: Any) -> HTTPResponse {
    HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
  }

  private static func list(_ items: [[String: Any]]) -> HTTPResponse {
    json(["items": items, "next_cursor": NSNull(), "as_of": "2030-01-15T10:00:00Z"])
  }

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    let valid = lock.withLock {
      requests.append(request)
      return sessionValid
    }
    let path = request.url.path
    if path.hasSuffix("/logout") { return HTTPResponse(status: 204) }
    if path.hasSuffix("/read"), valid { return HTTPResponse(status: 204) }
    guard valid else {
      return HTTPResponse(status: 401, body: Data(#"{"code":"unauthenticated","message":"synthetic","request_id":"req_1","retryable":false}"#.utf8))
    }
    if path.hasSuffix("/session") {
      return Self.json([
        "user": ["id": "usr_synthetic_alice", "display_name": "Alice (synthetic)"],
        "capabilities": ["devices": "available", "messaging": "available", "send": "unavailable", "events": "available", "observations": "unavailable"],
        "contract_version": "1.0", "csrf_token": "synthetic-csrf-not-a-secret", "expires_at": "2030-01-31T00:00:00Z",
      ])
    }
    if path.hasSuffix("/devices") || path.hasSuffix("/contacts") || path.hasSuffix("/channels") { return Self.list([]) }
    if path.hasSuffix("/identities") {
      return Self.list([[
        "id": "ident_1", "display_name": "Alice primary", "public_key_prefix": "ab12", "device_id": "dev_1", "can_send": true, "primary": true,
      ]])
    }
    if path.hasSuffix("/conversations") {
      return Self.list([[
        "id": "conv_1", "identity_id": "ident_1", "target": ["kind": "contact", "id": "contact_1"], "title": "Synthetic chat",
        "unread_count": 1, "last_activity_at": "2030-01-15T09:00:00Z",
      ]])
    }
    if path.hasSuffix("/messages") {
      return Self.list([[
        "message_id": "m1", "conversation_id": "conv_1", "identity_id": "ident_1", "direction": "inbound", "sender_label": "Peer",
        "source_path": "backend", "observed_at": "2030-01-15T09:00:00Z", "content": ["kind": "text", "text": "Synthetic hello"],
      ]])
    }
    return HTTPResponse(status: 500)
  }

  func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    lock.withLock { requests.append(request) }
    let frames = streamFrames
    let revoke = revokeAfterStream
    let stream = AsyncThrowingStream<Data, Error> { continuation in
      for frame in frames {
        continuation.yield(Data(frame.utf8))
      }
      if revoke {
        self.lock.withLock { self.sessionValid = false }
        continuation.finish()
      }
    }
    return HTTPStreamResponse(status: 200, headers: ["Content-Type": "text/event-stream"], bytes: stream)
  }
}

@Suite("MECON Backend read-only sync", .serialized)
@MainActor
struct MeconBackendSyncTests {
  private func makeModel(_ backend: FakeBackend) throws -> MeconBackendModel {
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    return MeconBackendModel(account: account)
  }

  private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  @Test
  func `signed in, the snapshot is shown and sign-out drops it`() async throws {
    let backend = FakeBackend()
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { model.snapshot != nil }
    let snapshot = try #require(model.snapshot)
    #expect(snapshot.conversations.map(\.title) == ["Synthetic chat"])
    #expect(snapshot.history(of: "conv_1").map(\.content.text) == ["Synthetic hello"])
    #expect(snapshot.identities.map { snapshot.role(of: $0) } == [.primary])
    try await waitUntil("stream live") { if case .live = model.syncStatus { true } else { false } }

    await model.signOut()
    #expect(model.snapshot == nil)
    #expect(model.syncStatus == nil)
    // Read-only: the only write is the logout.
    #expect(backend.methods.filter { $0 != .get } == [.post])
  }

  @Test
  func `Chats lists the account's conversations and nothing once signed out`() async throws {
    let backend = FakeBackend()
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { model.snapshot != nil }
    let chats = model.chats
    #expect(chats.count == 1)
    let chat = try #require(chats.first)
    #expect(chat.title == "Synthetic chat")
    #expect(chat.conversationID == "conv_1")
    #expect(chat.targetKind == .contact)
    #expect(chat.identityName == "Alice primary")
    #expect(chat.unreadCount == 1)
    #expect(chat.preview == "Synthetic hello")
    #expect(chat.id == BackendChat.stableID(
      scope: AccountScope(host: "reader.example.invalid", userID: "usr_synthetic_alice"), conversationID: "conv_1"
    ))

    await model.signOut()
    #expect(model.chats.isEmpty)
  }

  @Test
  func `opening an unread conversation marks it read up to the newest message`() async throws {
    let backend = FakeBackend()
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { model.snapshot != nil }
    await model.markRead(conversationID: "conv_1")
    let read = try #require(backend.posts.first { $0.path.hasSuffix("/conversations/conv_1/read") })
    let body = try #require(read.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: String] })
    #expect(body == ["up_to": "m1"])

    // An unknown conversation sends nothing.
    let before = backend.posts.count
    await model.markRead(conversationID: "conv_unknown")
    #expect(backend.posts.count == before)
    await model.signOut()
  }

  @Test
  func `a revoked session signs out and shows nothing`() async throws {
    let revoked = #"{"event_id":"e1","kind":"session_revoked","occurred_at":"2030-01-15T10:00:00Z","resource_id":null,"version":1}"#
    let backend = FakeBackend(streamFrames: ["id: e1\ndata: \(revoked)\n\n"], revokeAfterStream: true)
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("signed out after revocation") {
      if case .ended(.sessionExpired) = model.state { true } else { false }
    }
    #expect(model.snapshot == nil)
    #expect(model.syncStatus == nil)
  }

  @Test
  func `removing the endpoint drops the snapshot`() async throws {
    let model = try makeModel(FakeBackend())
    await model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { model.snapshot != nil }
    await model.removeEndpoint()
    #expect(model.snapshot == nil)
    #expect(model.state == .noEndpoint)
  }
}
