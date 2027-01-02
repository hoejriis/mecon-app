import Foundation
@testable import MC1
import MC1Services
import MECONReaderAPI
import MeshCore
import Testing

/// A synthetic Backend for one signed-in user. Its event stream sends the given frames
/// and then stays open until the reader goes away. Shared with the discovery tests.
final class FakeBackend: HTTPTransport, EventStreamTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var sessionValid = true
  /// The `code` of the 401 a request gets once the session is no longer valid.
  private var refusalCode = "unauthenticated"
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
  /// The session's `send_extensions` capability.
  let extensions: Bool
  /// How `POST /local-send-reports` answers, one per call; past the end it records.
  private var reportAnswers: [SendAnswer]
  /// Once set, `GET /identities` no longer lists the identity (it was revoked).
  private var identityRevoked = false
  /// While set, `POST /send-attempts` waits before it answers.
  private var holdingSends = false
  private var stream: AsyncThrowingStream<Data, Error>.Continuation?
  private var staging = Staging()

  /// What the staged-load tests change.
  struct Staging {
    /// While set, `GET /conversations` waits before it answers.
    var holdingLists = false
    /// While set, `GET /conversations` answers 503.
    var failingLists = false
    /// While set, `GET /messages` waits before it answers.
    var holdingMessages = false
    /// The conversation's history holds `m2` above `m1`.
    var secondMessage = false
    /// Empty conversations more recent than `conv_1`.
    var extraConversations = 0
    var identityPrefix = "ab12"
    var contactPrefix: String?
    /// While set, the first `GET /session` waits before it answers; later ones answer at once.
    var holdingFirstSession = false
    /// `GET /contacts` has a second page, with one contact more.
    var secondContactsPage = false
    /// While set, that page waits before it answers.
    var holdingContacts = false
    /// While set, that page is refused.
    var refusingContacts = false
    /// While set, the session reports `send` as unavailable: sending was switched off.
    var sendingOff = false
    /// The session offers `assignment_offers`, and one offer is open until it is answered.
    var offeringDevice = false
    /// While set, a read of the offers waits before it answers.
    var holdingOffers = false
    /// While set, a read of the offers is answered with a 503, also one that waited.
    var refusingOffers = false
    /// The posts of an answer to the offer, counted from 1, that wait before they are answered.
    var heldOfferPosts: Set<Int> = []
    /// While set, an answer to the offer is taken and answered with a 503.
    var losingOfferAnswers = false
  }

  func stage(_ change: (inout Staging) -> Void) {
    lock.withLock { change(&staging) }
  }

  private var staged: Staging {
    lock.withLock { staging }
  }

  /// The signed-in user's id.
  let userID: String
  /// Whether the session offers `push_native`.
  let pushNative: Bool

  init(streamFrames: [String] = [], revokeAfterStream: Bool = false, sendCapability: String = "unavailable",
       sendAnswers: [SendAnswer] = [], polledStatus: String = "transmitted", extensions: Bool = false,
       reportAnswers: [SendAnswer] = [], userID: String = "usr_synthetic_alice", signedIn: Bool = true,
       pushNative: Bool = false) {
    self.userID = userID
    self.pushNative = pushNative
    sessionValid = signedIn
    self.streamFrames = streamFrames
    self.revokeAfterStream = revokeAfterStream
    self.sendCapability = sendCapability
    self.sendAnswers = sendAnswers
    self.polledStatus = polledStatus
    self.extensions = extensions
    self.reportAnswers = reportAnswers
  }

  /// Ends the session at the Backend: every later request gets a 401 with this code, and the
  /// open event stream is left as it is.
  func endSession(code: String) {
    lock.withLock {
      sessionValid = false
      refusalCode = code
    }
  }

  /// Revokes the identity and tells the reader through the event stream.
  func revokeIdentity() {
    let frame = #"{"event_id":"e_revoke","kind":"authorization_changed","occurred_at":"2030-01-15T10:00:00Z","resource_id":null,"version":1}"#
    let stream = lock.withLock {
      identityRevoked = true
      return self.stream
    }
    stream?.yield(Data("id: e_revoke\ndata: \(frame)\n\n".utf8))
  }

  func holdSends(_ hold: Bool) {
    lock.withLock { holdingSends = hold }
  }

  var identitiesRevoked: Bool {
    lock.withLock { identityRevoked }
  }

  /// The `POST /local-send-reports` requests, in order.
  var reportRequests: [HTTPRequest] {
    lock.withLock { requests.filter { $0.method == .post && $0.url.path.hasSuffix("/local-send-reports") } }
  }

  /// The `POST /send-attempts` requests, in order.
  var sendRequests: [HTTPRequest] {
    lock.withLock { requests.filter { $0.method == .post && $0.url.path.hasSuffix("/send-attempts") } }
  }

  /// The answers to the device offer, in order.
  var offerPosts: [HTTPRequest] {
    lock.withLock { requests.filter { $0.method == .post && $0.url.path.contains("/assignment-offers/") } }
  }

  private static func offer(_ state: String) -> [String: Any] {
    [
      "id": "aoff_1", "device": ["id": "dev_offered", "role": "companion", "label": "North (synthetic)"],
      "offered_by": ["display_name": "Olga (synthetic)"], "created_at": "2030-01-15T10:00:00Z",
      "expires_at": "2030-01-22T10:00:00Z", "state": state,
    ]
  }

  private func answerOffer(_ request: HTTPRequest) async -> HTTPResponse {
    let post = offerPosts.count
    // Answers late even to a caller that gave up, as a real Backend may.
    while staged.heldOfferPosts.contains(post) {
      await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value
    }
    if staged.losingOfferAnswers { return HTTPResponse(status: 503) }
    return Self.json(Self.offer(request.url.lastPathComponent == "accept" ? "accepted" : "declined"))
  }

  /// Answers a read of the open offers, and a post that accepts or declines one.
  private func answerOffers(_ request: HTTPRequest) async throws -> HTTPResponse {
    guard request.url.path.hasSuffix("/assignment-offers") else { return await answerOffer(request) }
    while staged.holdingOffers {
      try await Task.sleep(for: .milliseconds(5))
    }
    if staged.refusingOffers { return HTTPResponse(status: 503) }
    return Self.list(staged.offeringDevice && offerPosts.isEmpty ? [Self.offer("pending")] : [])
  }

  private func answerReport(_ request: HTTPRequest) -> HTTPResponse {
    let body = request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let answer: SendAnswer = lock.withLock { reportAnswers.isEmpty ? .accept("transmitted") : reportAnswers.removeFirst() }
    switch answer {
    case let .accept(status):
      return Self.json([
        "id": "lsr_server_1", "client_attempt_id": body?["client_attempt_id"] as? String ?? "", "path": "ble",
        "identity_id": "ident_1", "status": status, "matched": false, "message_id": "m_local_1",
        "backend_transmissions": 0, "created_at": "2030-01-15T10:00:00Z", "updated_at": "2030-01-15T10:00:00Z",
      ])
    case .lose: return HTTPResponse(status: 503)
    case let .refuse(status, body):
      return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
    }
  }

  /// The reads of the open offers.
  var offerReads: Int {
    lock.withLock { requests.filter { $0.url.path.hasSuffix("/assignment-offers") }.count }
  }

  /// The `GET /conversations` requests: one per read of the lists.
  var listReads: Int {
    lock.withLock { requests.filter { $0.url.path.hasSuffix("/conversations") }.count }
  }

  /// Ends the open event stream, as a lost connection does.
  func dropStream() {
    lock.withLock { stream }?.finish()
  }

  /// The `GET /events` requests (each opening of the stream), in order.
  var eventOpens: [HTTPRequest] {
    lock.withLock { requests.filter { $0.url.path.hasSuffix("/events") } }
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

  /// The method of each push token call and logout, in order.
  var pushAndLogoutCalls: [String] {
    lock.withLock {
      requests.filter { $0.url.path.hasSuffix("/push/native") || $0.url.path.hasSuffix("/logout") }
        .map { "\($0.method) \($0.url.lastPathComponent)" }
    }
  }

  var sessionReads: Int {
    lock.withLock { requests.count { $0.url.path.hasSuffix("/session") } }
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

  private static func list(_ items: [[String: Any]], next: String? = nil) -> HTTPResponse {
    json(["items": items, "next_cursor": next as Any? ?? NSNull(), "as_of": "2030-01-15T10:00:00Z"])
  }

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    let valid = lock.withLock {
      requests.append(request)
      return sessionValid
    }
    let path = request.url.path
    if path.hasSuffix("/logout") { return HTTPResponse(status: 204) }
    if path.hasSuffix("/push/native"), valid {
      if request.method == .delete { return HTTPResponse(status: 204) }
      return Self.json([
        "platform": "apns", "app_id": "com.example.reader", "environment": "sandbox",
        "registered_at": "2030-01-15T10:00:00Z",
      ])
    }
    if path.hasSuffix("/read"), valid { return HTTPResponse(status: 204) }
    guard valid else {
      let code = lock.withLock { refusalCode }
      return HTTPResponse(status: 401, body: Data(#"{"code":"\#(code)","message":"synthetic","request_id":"req_1","retryable":false}"#.utf8))
    }
    if path.contains("/assignment-offers") { return try await answerOffers(request) }
    if path.hasSuffix("/local-send-reports"), request.method == .post { return answerReport(request) }
    if path.hasSuffix("/send-attempts"), request.method == .post {
      while lock.withLock({ holdingSends }) {
        try await Task.sleep(for: .milliseconds(5))
      }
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
      if sessionReads == 1 {
        while staged.holdingFirstSession {
          try await Task.sleep(for: .milliseconds(5))
        }
      }
      return Self.json([
        "user": ["id": userID, "display_name": "Alice (synthetic)"],
        "capabilities": [
          "devices": "available", "messaging": "available", "send": staged.sendingOff ? "unavailable" : sendCapability, "events": "available", "observations": "unavailable",
          "send_extensions": extensions ? "available" : "unavailable",
          "push_native": pushNative ? "available" : "unavailable",
          "assignment_offers": staged.offeringDevice ? "available" : "unavailable",
        ],
        "contract_version": "1.0", "csrf_token": "synthetic-csrf-not-a-secret", "expires_at": "2030-01-31T00:00:00Z",
      ])
    }
    if path.hasSuffix("/contacts"), let prefix = staged.contactPrefix {
      if request.url.query()?.contains("cursor=") == true {
        while staged.holdingContacts {
          try await Task.sleep(for: .milliseconds(5))
        }
        if staged.refusingContacts { return HTTPResponse(status: 403) }
        return Self.list([["id": "contact_2", "display_name": "Later", "public_key_prefix": prefix, "last_heard_at": NSNull()]])
      }
      return Self.list([["id": "contact_1", "display_name": "Peer", "public_key_prefix": prefix, "last_heard_at": NSNull()]],
                       next: staged.secondContactsPage ? "page_2" : nil)
    }
    if path.hasSuffix("/devices") || path.hasSuffix("/contacts") || path.hasSuffix("/channels") { return Self.list([]) }
    if path.hasSuffix("/identities") {
      if identitiesRevoked { return Self.list([]) }
      return Self.list([[
        "id": "ident_1", "display_name": "Alice primary", "public_key_prefix": staged.identityPrefix, "device_id": "dev_1", "can_send": true, "primary": true,
      ]])
    }
    if path.hasSuffix("/conversations") {
      if staged.failingLists { return HTTPResponse(status: 503) }
      while staged.holdingLists {
        try await Task.sleep(for: .milliseconds(5))
      }
      let extras: [[String: Any]] = (0..<staged.extraConversations).map { n in
        [
          "id": "conv_extra_\(n)", "identity_id": "ident_1", "target": ["kind": "contact", "id": "contact_1"],
          "title": "Extra \(n)", "unread_count": 0, "last_activity_at": "2030-01-15T09:30:00Z",
        ]
      }
      return Self.list([[
        "id": "conv_1", "identity_id": "ident_1", "target": ["kind": "contact", "id": "contact_1"], "title": "Synthetic chat",
        "unread_count": 1, "last_activity_at": "2030-01-15T09:00:00Z",
      ]] + extras)
    }
    if path.hasSuffix("/messages") {
      while staged.holdingMessages {
        try await Task.sleep(for: .milliseconds(5))
      }
      let message = { (id: String, at: String, text: String) -> [String: Any] in
        [
          "message_id": id, "conversation_id": "conv_1", "identity_id": "ident_1", "direction": "inbound", "sender_label": "Peer",
          "source_path": "backend", "observed_at": at, "content": ["kind": "text", "text": text],
        ]
      }
      let first = message("m1", "2030-01-15T09:00:00Z", "Synthetic hello")
      let second = message("m2", "2030-01-15T09:01:00Z", "Synthetic again")
      return Self.list(staged.secondMessage ? [second, first] : [first])
    }
    return HTTPResponse(status: 500)
  }

  func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    lock.withLock { requests.append(request) }
    let frames = streamFrames
    let revoke = revokeAfterStream
    let stream = AsyncThrowingStream<Data, Error> { continuation in
      self.lock.withLock { self.stream = continuation }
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
    try await waitUntil("history read") { model.snapshot?.isHistoryLoaded("conv_1") == true }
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
    try await waitUntil("history read") { model.snapshot?.isHistoryLoaded("conv_1") == true }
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
    try await waitUntil("history read") { model.snapshot?.isHistoryLoaded("conv_1") == true }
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
  func `check again asks the Backend after sending was switched off, and shows the attempt it holds`() async throws {
    let backend = FakeBackend(sendCapability: "available", sendAnswers: [.lose, .accept("queued")], polledStatus: "acked")
    let model = try await sendingModel(backend)
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("not confirmed") { phase(model, id) == .notConfirmed }
    backend.stage { $0.sendingOff = true }
    await model.refresh()
    #expect(backend.sendRequests.count == 1)

    model.checkAgain(id)
    try await waitUntil("acked") { status(model, id) == .acked }
    let posts = backend.sendRequests
    #expect(posts.count == 2)
    #expect(posts.first?.body == posts.last?.body)
    await model.signOut()
  }

  @Test
  func `check again reads as refused only when the answer proves that no attempt is held`() async throws {
    func refusal(_ code: String) -> String {
      #"{"code":"\#(code)","message":"synthetic","request_id":"req_1","retryable":false}"#
    }
    let backend = FakeBackend(sendCapability: "available", sendAnswers: [
      .lose, .refuse(429, refusal("rate_limited")), .refuse(409, refusal("conflict")), .refuse(403, refusal("sending_disabled")),
    ])
    let model = try await sendingModel(backend)
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("not confirmed") { phase(model, id) == .notConfirmed }

    model.checkAgain(id)
    try await waitUntil("limited") { backend.sendRequests.count == 2 && phase(model, id) != .submitting }
    #expect(phase(model, id) == .notConfirmed, "a rate limit says nothing about the first post")

    model.checkAgain(id)
    try await waitUntil("conflict") { backend.sendRequests.count == 3 && phase(model, id) != .submitting }
    #expect(phase(model, id) == .notConfirmed, "a conflict says that something is held under this attempt id")

    model.checkAgain(id)
    try await waitUntil("refused") { backend.sendRequests.count == 4 && phase(model, id) != .submitting }
    #expect(phase(model, id) == .refused(.notAllowed))
    await model.signOut()
  }

  @Test
  func `a send the Backend does not find says the identity changed and is not sent again`() async throws {
    let refusal = #"{"code":"not_found","message":"synthetic","request_id":"req_1","retryable":false}"#
    let backend = FakeBackend(sendCapability: "available", sendAnswers: [.refuse(404, refusal)])
    let model = try await sendingModel(backend)
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("refused") { phase(model, id) == .refused(.identityChanged) }
    model.checkAgain(id)
    try await Task.sleep(for: .milliseconds(100))
    #expect(backend.sendRequests.count == 1)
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
  func `a scope the options did not list is refused before sending and never widened`() async throws {
    let backend = FakeBackend(sendCapability: "available", extensions: true)
    let model = try await sendingModel(backend)
    let local = try JSONDecoder().decode(RegionScope.self, from: Data(
      #"{"id":"scp_local","label":"Local","breadth":1,"default":true,"wider_than_default":false}"#.utf8
    ))
    let refused = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: "scp_wide",
                                          offeredScopes: [local]))
    #expect(phase(model, refused) == .refused(.scopeUnavailable))
    let unlisted = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: "scp_wide"))
    #expect(phase(model, unlisted) == .refused(.scopeUnavailable))
    try await Task.sleep(for: .milliseconds(50))
    #expect(backend.sendRequests.isEmpty, "nothing is posted for a scope that is not offered")

    // A listed scope is sent in exactly that scope.
    let sent = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: "scp_local",
                                       offeredScopes: [local]))
    try await waitUntil("accepted") { status(model, sent) != nil }
    let body = try #require(backend.sendRequests.first?.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
    #expect(body["scope_id"] as? String == "scp_local")
    await model.signOut()
  }

  @Test
  func `the Backend's scope refusal ends the send and nothing is sent in another scope`() async throws {
    let refusal = #"{"code":"scope_not_available","message":"synthetic","request_id":"req_1","retryable":false}"#
    let backend = FakeBackend(sendCapability: "available", sendAnswers: [.refuse(422, refusal)], extensions: true)
    let model = try await sendingModel(backend)
    let local = try JSONDecoder().decode(RegionScope.self, from: Data(
      #"{"id":"scp_local","label":"Local","breadth":1,"default":true,"wider_than_default":false}"#.utf8
    ))
    let id = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: "scp_local",
                                     offeredScopes: [local]))
    try await waitUntil("refused") { phase(model, id) == .refused(.scopeUnavailable) }
    model.checkAgain(id)
    try await Task.sleep(for: .milliseconds(50))
    #expect(backend.sendRequests.count == 1)
    await model.signOut()
  }

  @Test
  func `after the identity is revoked the composer's sends post nothing`() async throws {
    let backend = FakeBackend(sendCapability: "available", extensions: true)
    let model = try await sendingModel(backend)
    try await waitUntil("stream live") { if case .live = model.syncStatus { true } else { false } }
    backend.revokeIdentity()
    try await waitUntil("identity gone") { model.snapshot?.identities.isEmpty == true }

    #expect(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil) == nil)
    let transmits = Counter()
    let local = model.sendLocally(text: "hello (synthetic)", conversationID: "conv_1",
                                  destination: .contact(publicKey: Data(repeating: 0xAB, count: 32)), link: .ble) { _, _ in
      transmits.add()
      return .sent
    }
    #expect(local == nil)
    try await Task.sleep(for: .milliseconds(50))
    #expect(backend.sendRequests.isEmpty)
    #expect(backend.reportRequests.isEmpty)
    #expect(transmits.value == 0)
    await model.signOut()
  }

  @Test
  func `a send in flight when the identity is revoked ends refused, never accepted by guess`() async throws {
    let refusal = #"{"code":"identity_device_absent","message":"synthetic","request_id":"req_1","retryable":false}"#
    let backend = FakeBackend(sendCapability: "available", sendAnswers: [.refuse(403, refusal), .lose], extensions: true)
    let model = try await sendingModel(backend)
    try await waitUntil("stream live") { if case .live = model.syncStatus { true } else { false } }
    backend.holdSends(true)
    let refused = try #require(model.send(text: "hello (synthetic)", conversationID: "conv_1", scopeID: nil))
    let lost = try #require(model.send(text: "hello again (synthetic)", conversationID: "conv_1", scopeID: nil))
    backend.revokeIdentity()
    try await waitUntil("identity gone") { model.snapshot?.identities.isEmpty == true }
    #expect(phase(model, refused) == .submitting)
    backend.holdSends(false)

    try await waitUntil("both resolved") { phase(model, refused) != .submitting && phase(model, lost) != .submitting }
    let phases = [phase(model, refused), phase(model, lost)]
    #expect(phases.contains(.refused(.notAllowed)))
    #expect(phases.contains(.notConfirmed))
    try await Task.sleep(for: .milliseconds(50))
    #expect(backend.sendRequests.count == 2, "neither is posted again")
    await model.signOut()
  }

  // MARK: Local sends

  @Test
  func `a local send transmits once, is reported as a record and listed once`() async throws {
    let backend = FakeBackend(sendCapability: "available", extensions: true)
    let model = try await sendingModel(backend)
    let transmits = Counter()
    let destination = LocalDestination.contact(publicKey: Data(repeating: 0xAB, count: 32))
    let id = try #require(model.sendLocally(text: "hello (synthetic)", conversationID: "conv_1",
                                            destination: destination, link: .ble) { text, to in
        transmits.add()
        return text == "hello (synthetic)" && to == destination ? .sent : .failed
      })
    try await waitUntil("reported") { model.outgoing.first { $0.id == id }?.record != nil }
    #expect(transmits.value == 1)
    #expect(backend.sendRequests.isEmpty, "a local send never goes through the Backend")
    let report = try #require(backend.reportRequests.first)
    #expect(backend.reportRequests.count == 1)
    #expect(report.headers["Idempotency-Key"] == id)
    let body = try #require(report.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
    #expect(body["client_attempt_id"] as? String == id)
    #expect(body["identity_id"] as? String == "ident_1")
    #expect(body["status"] as? String == "transmitted")
    #expect(body["local_path"] as? String == "ble")
    #expect(body["target"] as? [String: String] == ["kind": "contact", "id": "contact_1"])
    #expect(model.outgoing.first { $0.id == id }?.record?.messageID == "m_local_1")
    await model.signOut()
  }

  @Test
  func `a Bluetooth drop mid-send is not confirmed and nothing is sent again`() async throws {
    let backend = FakeBackend(sendCapability: "available", extensions: true)
    let model = try await sendingModel(backend)
    let transmits = Counter()
    let id = try #require(model.sendLocally(text: "hello (synthetic)", conversationID: "conv_1",
                                            destination: .channel(slot: 3), link: .ble) { _, _ in
        transmits.add()
        return LocalSendOutcome.classify(MessageServiceError.sessionError(.notConnected))
      })
    try await waitUntil("not confirmed") { phase(model, id) == .notConfirmed }
    try await waitUntil("reported as unknown") { !backend.reportRequests.isEmpty }
    model.checkAgain(id)
    try await Task.sleep(for: .milliseconds(100))
    #expect(transmits.value == 1, "never transmitted again")
    #expect(backend.sendRequests.isEmpty, "never moved to the Backend path")
    #expect(phase(model, id) == .notConfirmed)
    let body = try #require(backend.reportRequests.first?.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
    #expect(body["status"] as? String == "unknown")
    #expect(backend.reportRequests.count == 1)
    await model.signOut()
  }

  @Test
  func `a send the Companion refuses fails and is not reported`() async throws {
    let backend = FakeBackend(sendCapability: "available", extensions: true)
    let model = try await sendingModel(backend)
    let id = try #require(model.sendLocally(text: "hello (synthetic)", conversationID: "conv_1",
                                            destination: .channel(slot: 3), link: .ble) { _, _ in .failed })
    try await waitUntil("failed") { phase(model, id) == .failedLocally }
    try await Task.sleep(for: .milliseconds(50))
    #expect(backend.reportRequests.isEmpty)
    #expect(backend.sendRequests.isEmpty)
    await model.signOut()
  }

  @Test
  func `a lost report is posted again unchanged, and the radio send is not repeated`() async throws {
    let backend = FakeBackend(sendCapability: "available", extensions: true, reportAnswers: [.lose, .accept("transmitted")])
    let model = try await sendingModel(backend)
    let transmits = Counter()
    let id = try #require(model.sendLocally(text: "hello (synthetic)", conversationID: "conv_1",
                                            destination: .channel(slot: 3), link: .ble) { _, _ in
        transmits.add()
        return .sent
      })
    try await waitUntil("reported") { model.outgoing.first { $0.id == id }?.record != nil }
    let reports = backend.reportRequests
    #expect(reports.count == 2)
    #expect(reports[0].body == reports[1].body)
    #expect(transmits.value == 1)
    await model.signOut()
  }

  @Test
  func `without the extensions, or over Wi-Fi, a local send is not reported`() async throws {
    let plain = FakeBackend(sendCapability: "available")
    let model = try await sendingModel(plain)
    let id = try #require(model.sendLocally(text: "hello (synthetic)", conversationID: "conv_1",
                                            destination: .channel(slot: 3), link: .ble) { _, _ in .sent })
    try await waitUntil("sent") { phase(model, id) == .sentLocally(nil) }
    let wifi = try #require(model.sendLocally(text: "hello (synthetic)", conversationID: "conv_1",
                                              destination: .channel(slot: 3), link: nil) { _, _ in .sent })
    try await waitUntil("sent") { phase(model, wifi) == .sentLocally(nil) }
    try await Task.sleep(for: .milliseconds(50))
    #expect(plain.reportRequests.isEmpty)
    await model.signOut()
  }

  @Test
  func `without the chat send extensions there are no send options`() async throws {
    let model = try await sendingModel(FakeBackend(sendCapability: "available"))
    #expect(try await model.sendOptions(conversationID: "conv_1", scopeID: nil) == nil)
    await model.signOut()
  }
}

/// Counts calls from a sending closure.
private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func add() {
    lock.withLock { count += 1 }
  }

  var value: Int {
    lock.withLock { count }
  }
}
