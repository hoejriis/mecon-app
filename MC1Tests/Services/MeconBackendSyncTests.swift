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
  /// The session's `send` capability.
  let sendCapability: String

  /// How `POST /send-attempts` answers, one per call; past the end it accepts as queued.
  enum SendAnswer {
    case accept(String)
    /// The answer is lost: a 503, after which the attempt may or may not exist.
    case lose
    case refuse(Int, String)
  }

  private var sendAnswers: [SendAnswer]
  /// The status `GET /send-attempts/{id}` answers.
  private var polledStatus: String
  private var lastClientAttemptID = ""

  init(streamFrames: [String] = [], revokeAfterStream: Bool = false, sendCapability: String = "unavailable",
       sendAnswers: [SendAnswer] = [], polledStatus: String = "transmitted") {
    self.streamFrames = streamFrames
    self.revokeAfterStream = revokeAfterStream
    self.sendCapability = sendCapability
    self.sendAnswers = sendAnswers
    self.polledStatus = polledStatus
  }

  /// The `POST /send-attempts` requests, in order.
  var sendRequests: [HTTPRequest] {
    lock.withLock { requests.filter { $0.method == .post && $0.url.path.hasSuffix("/send-attempts") } }
  }

  var attemptReads: Int {
    lock.withLock { requests.filter { $0.method == .get && $0.url.path.contains("/send-attempts/") }.count }
  }

  private static func attempt(_ clientAttemptID: String, _ status: String) -> HTTPResponse {
    json([
      "id": "att_server_1", "client_attempt_id": clientAttemptID, "path": "backend", "identity_id": "ident_1",
      "status": status, "status_evidence": ["accepted_at": "2030-01-15T10:00:00Z", "source": "device"],
      "created_at": "2030-01-15T10:00:00Z", "updated_at": "2030-01-15T10:00:00Z",
    ])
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
    if path.hasSuffix("/send-attempts"), request.method == .post {
      let body = request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
      let clientAttemptID = body?["client_attempt_id"] as? String ?? ""
      let answer: SendAnswer = lock.withLock {
        lastClientAttemptID = clientAttemptID
        return sendAnswers.isEmpty ? .accept("queued") : sendAnswers.removeFirst()
      }
      switch answer {
      case let .accept(status): return Self.attempt(clientAttemptID, status)
      case .lose: return HTTPResponse(status: 503)
      case let .refuse(status, body):
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
      }
    }
    if path.contains("/send-attempts/") {
      let (client, status) = lock.withLock { (lastClientAttemptID, polledStatus) }
      return Self.attempt(client, status)
    }
    if path.hasSuffix("/session") {
      return Self.json([
        "user": ["id": "usr_synthetic_alice", "display_name": "Alice (synthetic)"],
        "capabilities": ["devices": "available", "messaging": "available", "send": sendCapability, "events": "available", "observations": "unavailable"],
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

  // MARK: Sending

  private func sendingModel(_ backend: FakeBackend) async throws -> MeconBackendModel {
    let model = try makeModel(backend)
    model.sendPollInterval = .milliseconds(10)
    await model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { model.snapshot != nil }
    return model
  }

  private func phase(_ model: MeconBackendModel, _ id: String) -> BackendOutgoing.Phase? {
    model.outgoing.first { $0.id == id }?.phase
  }

  private func status(_ model: MeconBackendModel, _ id: String) -> SendStatus? {
    if case let .accepted(attempt)? = phase(model, id) { attempt.status } else { nil }
  }

  @Test
  func `a send is posted once as the conversation's identity and followed until final`() async throws {
    let backend = FakeBackend(sendCapability: "available", sendAnswers: [.accept("queued")], polledStatus: "transmitted")
    let model = try await sendingModel(backend)
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("transmitted") { status(model, id) == .transmitted }

    let posts = backend.sendRequests
    #expect(posts.count == 1)
    let post = try #require(posts.first)
    #expect(post.headers["Idempotency-Key"] == id)
    let body = try #require(post.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
    #expect(body["client_attempt_id"] as? String == id)
    #expect(body["identity_id"] as? String == "ident_1")
    #expect(body["target"] as? [String: String] == ["kind": "contact", "id": "contact_1"])
    #expect(body["scope_id"] == nil)
    // The send stays in the model, not in a view, and the poll stops once final.
    #expect(model.outgoing(in: "conv_1").map(\.id) == [id])
    let reads = backend.attemptReads
    try await Task.sleep(for: .milliseconds(100))
    #expect(backend.attemptReads == reads)
    await model.signOut()
  }

  @Test
  func `a lost answer is not confirmed, is never resent by itself, and check again repeats it exactly`() async throws {
    let backend = FakeBackend(sendCapability: "available", sendAnswers: [.lose, .accept("queued")], polledStatus: "acked")
    let model = try await sendingModel(backend)
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("not confirmed") { phase(model, id) == .notConfirmed }
    try await Task.sleep(for: .milliseconds(150))
    #expect(backend.sendRequests.count == 1, "never resent without the user")

    model.checkAgain(id)
    try await waitUntil("acked") { status(model, id) == .acked }
    let posts = backend.sendRequests
    #expect(posts.count == 2)
    #expect(posts[0].body == posts[1].body)
    #expect(posts.map { $0.headers["Idempotency-Key"] } == [id, id])
    await model.signOut()
  }

  @Test
  func `a definite refusal ends the send and check again sends nothing`() async throws {
    let budget = #"{"unit":"bytes","encoding":"utf-8","max_bytes":85,"native_payload_bytes":100,"#
      + #""overhead":{"sender_label_bytes":7,"scope_bytes":4,"framing_bytes":4}}"#
    let refusal = #"{"code":"over_budget","message":"synthetic","request_id":"req_1","retryable":false,"#
      + #""budget":\#(budget),"used_bytes":93}"#
    let backend = FakeBackend(sendCapability: "available", sendAnswers: [.refuse(422, refusal)])
    let model = try await sendingModel(backend)
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("refused") { phase(model, id) == .refused(.overBudget(usedBytes: 93, maxBytes: 85)) }
    model.checkAgain(id)
    try await Task.sleep(for: .milliseconds(100))
    #expect(backend.sendRequests.count == 1)
    #expect(phase(model, id) == .refused(.overBudget(usedBytes: 93, maxBytes: 85)))
    await model.signOut()
  }

  @Test
  func `nothing is sent to an unknown conversation, and sign-out forgets the sends`() async throws {
    let backend = FakeBackend(sendCapability: "available", polledStatus: "queued")
    let model = try await sendingModel(backend)
    #expect(model.send(text: "hello", conversationID: "conv_unknown", scopeID: nil) == nil)
    #expect(model.send(text: "", conversationID: "conv_1", scopeID: nil) == nil)
    #expect(backend.sendRequests.isEmpty)

    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("accepted") { status(model, id) != nil }
    await model.signOut()
    #expect(model.outgoing.isEmpty)
  }

  @Test
  func `without the chat send extensions there are no send options`() async throws {
    let model = try await sendingModel(FakeBackend(sendCapability: "available"))
    #expect(try await model.sendOptions(conversationID: "conv_1", scopeID: nil) == nil)
    await model.signOut()
  }
}
