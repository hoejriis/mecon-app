import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// A synthetic Backend for the contact and channel writes: one signed-in user with a
/// sendable identity (`ident_1`) and a receive-only one (`ident_2`), the contact Bob and the
/// channels Ops (shareable) and Public. Writes answer as scripted, one answer per call.
final class WriteBackend: HTTPTransport, EventStreamTransport, @unchecked Sendable {
  enum Answer {
    /// Accepted, with the device write in this status.
    case accept(String)
    /// The answer is lost: a 503, after which the write may or may not exist.
    case lose
    /// A definite refusal with the contract's error code.
    case refuse(Int, String)
  }

  private let lock = NSLock()
  private var requests: [HTTPRequest] = []
  private var answers: [Answer]
  private var polledStatus: String
  private var sessionValid = true
  private var bobRevision = 3
  private var bobLabel: String?
  private var bobFavourite = false
  private var socialJoined = false
  /// While set, `GET /contacts` has a second page, which waits before it answers.
  private var holdingMoreContacts = false
  private let hasMoreContacts: Bool
  /// The read of that page, counted from 1, which waits on its own.
  private var heldContactsRead: Int?
  private var bobRemoved = false
  /// The session's `contact_channel_writes` capability.
  let writesCapability: String
  let userID: String

  init(writes: String = "available", answers: [Answer] = [], polledStatus: String = "applied", userID: String = "usr_synthetic_alice",
       holdingMoreContacts: Bool = false) {
    writesCapability = writes
    self.holdingMoreContacts = holdingMoreContacts
    hasMoreContacts = holdingMoreContacts
    self.answers = answers
    self.polledStatus = polledStatus
    self.userID = userID
  }

  func setPolledStatus(_ status: String) {
    lock.withLock { polledStatus = status }
  }

  func releaseMoreContacts() {
    lock.withLock { holdingMoreContacts = false }
  }

  /// Holds the next read of the second page of contacts; its first page is answered at once. Nil lets it go.
  func holdNextContactsRead(_ held: Bool) {
    lock.withLock { heldContactsRead = held ? moreContactsReads.count + 1 : nil }
  }

  /// The reads of the second page of contacts, under the lock.
  private var moreContactsReads: [HTTPRequest] {
    requests.filter { $0.url.path.hasSuffix("/contacts") && $0.url.query()?.contains("cursor=") == true }
  }

  var contactsReadsToTheEnd: Int {
    lock.withLock { moreContactsReads.count }
  }

  /// Changes Bob's label elsewhere, moving his revision on.
  func changeBobElsewhere() {
    lock.withLock {
      bobRevision += 1
      bobLabel = "set elsewhere (synthetic)"
    }
  }

  var all: [HTTPRequest] {
    lock.withLock { requests }
  }

  /// Every request that is not a read, apart from the logout.
  var writeRequests: [HTTPRequest] {
    all.filter { $0.method != .get && !$0.url.path.hasSuffix("/logout") }
  }

  /// The device-write posts and deletes, in order.
  var deviceWriteRequests: [HTTPRequest] {
    writeRequests.filter { $0.method == .post || $0.method == .delete }.filter { !$0.url.path.hasSuffix("/invites") }
  }

  var deviceWriteReads: Int {
    all.filter { $0.method == .get && $0.url.path.contains("/device-writes/") }.count
  }

  var identityReads: Int {
    all.filter { $0.method == .get && $0.url.path.hasSuffix("/identities") }.count
  }

  var contactListReads: Int {
    all.filter { $0.method == .get && $0.url.path.hasSuffix("/contacts") }.count
  }

  private static func json(_ object: Any, status: Int = 200) -> HTTPResponse {
    HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
  }

  private static func list(_ items: [[String: Any]], next: String? = nil) -> HTTPResponse {
    json(["items": items, "next_cursor": next as Any? ?? NSNull(), "as_of": "2030-01-15T10:00:00Z"])
  }

  private static func error(_ status: Int, _ code: String) -> HTTPResponse {
    json(["code": code, "message": "synthetic", "request_id": "req_1", "retryable": false], status: status)
  }

  private static func deviceWrite(id: String, kind: String, identity: String, targetKind: String, target: String, status: String) -> [String: Any] {
    [
      "id": id, "kind": kind, "identity_id": identity, "target": ["kind": targetKind, "id": target], "status": status,
      "detail": status == "failed" ? "no_free_slot: Social (synthetic)" : NSNull(), "slot": NSNull(),
      "created_at": "2030-01-15T10:00:00Z", "updated_at": "2030-01-15T10:00:00Z",
    ]
  }

  private func bob() -> [String: Any] {
    [
      "id": "contact_bob", "display_name": "Bob (synthetic)", "public_key_prefix": "b0b0b0", "kind": "companion",
      "favourite": bobFavourite, "label": bobLabel ?? NSNull(), "revision": bobRevision, "last_heard_at": NSNull(),
    ]
  }

  private func channels() -> [[String: Any]] {
    var items: [[String: Any]] = [
      ["id": "chan_ops", "name": "Ops (synthetic)", "visibility": "private", "hash": "a1", "can_share": true],
      ["id": "chan_public", "name": "Public", "visibility": "public", "hash": "11", "can_share": false],
    ]
    if socialJoined { items.append(["id": "chan_social", "name": "Social (synthetic)", "visibility": "private", "hash": "b2"]) }
    return items
  }

  private func nextAnswer() -> Answer {
    lock.withLock { answers.isEmpty ? .accept("queued") : answers.removeFirst() }
  }

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    let valid = lock.withLock {
      requests.append(request)
      return sessionValid
    }
    let path = request.url.path
    if path.hasSuffix("/logout") { return HTTPResponse(status: 204) }
    guard valid else { return Self.error(401, "unauthenticated") }
    let body = request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let identity = body?["identity_id"] as? String ?? query.first { $0.name == "identity_id" }?.value ?? ""
    let key = request.headers["Idempotency-Key"] ?? ""
    let writeID = "dw_" + String(key.suffix(12))

    switch (request.method, path) {
    case (.post, _) where path.hasSuffix("/contacts"):
      let source = body?["source"] as? [String: Any]
      let target = source?["contact_id"] as? String ?? "contact_new"
      return answer(nextAnswer(), writeID: writeID, kind: "contact_add", identity: identity, targetKind: "contact", target: target)
    case (.delete, _) where path.contains("/contacts/"):
      return answer(nextAnswer(), writeID: writeID, kind: "contact_remove", identity: identity, targetKind: "contact",
                    target: request.url.lastPathComponent)
    case (.post, _) where path.hasSuffix("/channels"):
      let source = body?["source"] as? [String: Any]
      let target = source?["channel_id"] as? String ?? "chan_social"
      return answer(nextAnswer(), writeID: writeID, kind: "channel_add", identity: identity, targetKind: "channel", target: target)
    case (.delete, _) where path.contains("/channels/"):
      return answer(nextAnswer(), writeID: writeID, kind: "channel_leave", identity: identity, targetKind: "channel",
                    target: request.url.lastPathComponent)
    case (.post, _) where path.hasSuffix("/invites"):
      switch nextAnswer() {
      case .accept:
        return Self.json([
          "channel_id": "chan_ops", "invite": "mecon-channel:v1?invite=synthetic-invite-token-0001",
          "expires_at": "2030-01-16T10:00:00Z", "max_uses": 5,
        ], status: 201)
      case .lose: return HTTPResponse(status: 503)
      case let .refuse(status, code): return Self.error(status, code)
      }
    case (.patch, _):
      return patchBob(body)
    default:
      break
    }

    if path.contains("/device-writes/") {
      let id = request.url.lastPathComponent
      let (status, last) = lock.withLock { (polledStatus, lastWrite) }
      guard let last, last["id"] as? String == id else { return Self.error(404, "not_found") }
      var read = last
      read["status"] = status
      read["detail"] = status == "failed" ? "no_free_slot: Social (synthetic)" : NSNull()
      if status == "applied", read["kind"] as? String == "channel_add" { lock.withLock { socialJoined = true } }
      return Self.json(read)
    }
    if path.hasSuffix("/session") {
      return Self.json([
        "user": ["id": userID, "display_name": "Alice (synthetic)"],
        "capabilities": [
          "devices": "available", "messaging": "available", "send": "available", "events": "available", "observations": "unavailable",
          "contact_channel_writes": writesCapability,
        ],
        "contract_version": "1.0", "csrf_token": "synthetic-csrf-not-a-secret", "expires_at": "2030-01-31T00:00:00Z",
      ])
    }
    if path.hasSuffix("/channel-catalogue") {
      let joined = lock.withLock { socialJoined }
      return Self.list([
        ["id": "chan_ops", "name": "Ops (synthetic)", "visibility": "private", "joined": true],
        ["id": "chan_social", "name": "Social (synthetic)", "visibility": "private", "joined": joined],
      ])
    }
    if path.hasSuffix("/contacts") {
      if request.url.query()?.contains("cursor=") == true {
        let read = contactsReadsToTheEnd
        while lock.withLock({ holdingMoreContacts || heldContactsRead == read }) {
          try await Task.sleep(for: .milliseconds(5))
        }
        return Self.list([["id": "contact_later", "display_name": "Later (synthetic)", "public_key_prefix": "ef56", "last_heard_at": NSNull()]])
      }
      return Self.list(lock.withLock { bobRemoved ? [] : [bob()] }, next: hasMoreContacts ? "page_2" : nil)
    }
    if path.hasSuffix("/channels") { return Self.list(lock.withLock { channels() }) }
    if path.hasSuffix("/devices") || path.hasSuffix("/conversations") { return Self.list([]) }
    if path.hasSuffix("/identities") {
      return Self.list([
        ["id": "ident_1", "display_name": "Alice primary", "public_key_prefix": "ab12", "device_id": "dev_1", "can_send": true, "primary": true],
        ["id": "ident_2", "display_name": "Alice listener", "public_key_prefix": "cd34", "device_id": NSNull(), "can_send": false],
      ])
    }
    return HTTPResponse(status: 500)
  }

  private var lastWrite: [String: Any]?
  private var streams: [AsyncThrowingStream<Data, Error>.Continuation] = []

  private func answer(_ answer: Answer, writeID: String, kind: String, identity: String, targetKind: String, target: String) -> HTTPResponse {
    switch answer {
    case let .accept(status):
      let write = Self.deviceWrite(id: writeID, kind: kind, identity: identity, targetKind: targetKind, target: target, status: status)
      lock.withLock { lastWrite = write }
      if status == "applied", kind == "channel_add" { lock.withLock { socialJoined = true } }
      if status == "applied", kind == "contact_remove" { lock.withLock { bobRemoved = true } }
      if status == "applied", kind == "channel_leave" { lock.withLock { socialJoined = false } }
      let member = targetKind == "contact" ? "contact" : "channel"
      return Self.json([member: NSNull(), "device_write": write], status: 201)
    case .lose:
      return HTTPResponse(status: 503)
    case let .refuse(status, code):
      return Self.error(status, code)
    }
  }

  private func patchBob(_ body: [String: Any]?) -> HTTPResponse {
    lock.withLock {
      if let expected = body?["expected_revision"] as? Int, expected != bobRevision {
        return Self.error(409, "revision_conflict")
      }
      if let label = body?["label"] {
        bobLabel = label as? String
      }
      if let favourite = body?["favourite"] as? Bool { bobFavourite = favourite }
      bobRevision += 1
      return Self.json(bob())
    }
  }

  func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    lock.withLock { requests.append(request) }
    // Held open until the reader goes away.
    let stream = AsyncThrowingStream<Data, Error> { continuation in
      self.lock.withLock { self.streams.append(continuation) }
    }
    return HTTPStreamResponse(status: 200, headers: ["Content-Type": "text/event-stream"], bytes: stream)
  }
}

@Suite("MECON Backend contact and channel writes", .serialized)
@MainActor
struct MeconBackendWritesTests {
  private func model(_ backend: WriteBackend) async throws -> MeconBackendModel {
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    let model = MeconBackendModel(account: account)
    model.writePollInterval = .milliseconds(10)
    await model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { model.snapshot != nil }
    return model
  }

  private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  private func write(_ model: MeconBackendModel, _ id: String) -> BackendWrite? {
    model.writes.first { $0.id == id }
  }

  // MARK: Capability gating

  @Test
  func `without the capability nothing is posted and the lists are read-only`() async throws {
    let backend = WriteBackend(writes: "unavailable")
    let model = try await model(backend)
    #expect(!model.offersWrites)
    #expect(!model.canWrite(as: "ident_1"))
    #expect(model.addContact(.contact(id: "contact_bob"), title: "Bob", as: "ident_1") == nil)
    #expect(model.removeContact("contact_bob", title: "Bob", as: "ident_1") == nil)
    #expect(model.joinChannel(.catalogue(channelID: "chan_social"), title: "Social", as: "ident_1") == nil)
    #expect(model.leaveChannel("chan_ops", title: "Ops", as: "ident_1") == nil)
    await model.editContact("contact_bob", label: .set("x"), favourite: nil)
    await model.createInvite(channelID: "chan_ops")
    await model.loadCatalogue()
    #expect(model.writes.isEmpty)
    #expect(model.contactEdits.isEmpty)
    #expect(model.invites.isEmpty)
    #expect(model.catalogue == nil)
    #expect(backend.writeRequests.isEmpty)
    #expect(!backend.all.contains { $0.url.path.hasSuffix("/channel-catalogue") })
    await model.signOut()
  }

  @Test
  func `an identity that may not use its Companion gets no write controls and posts nothing`() async throws {
    let backend = WriteBackend()
    let model = try await model(backend)
    #expect(model.offersWrites)
    #expect(model.canWrite(as: "ident_1"))
    #expect(!model.canWrite(as: "ident_2"))
    #expect(!model.canWrite(as: "ident_unknown"))
    #expect(model.joinChannel(.catalogue(channelID: "chan_social"), title: "Social", as: "ident_2") == nil)
    #expect(backend.writeRequests.isEmpty)
    await model.signOut()
  }

  // MARK: Outcomes

  @Test
  func `an accepted write is queued until the Backend says applied, then the lists are read again`() async throws {
    let backend = WriteBackend(answers: [.accept("queued")], polledStatus: "queued")
    let model = try await model(backend)
    let readsBefore = backend.contactListReads
    let id = try #require(model.joinChannel(.catalogue(channelID: "chan_social"), title: "Social", as: "ident_1"))
    try await waitUntil("accepted") { write(model, id)?.outcome == .queued }
    #expect(write(model, id)?.isDone == false)
    #expect(write(model, id)?.statusText == L10n.Settings.MeconBackend.Writes.Status.queued)
    #expect(model.snapshot?.channels.contains { $0.id == "chan_social" } == false)

    backend.setPolledStatus("applied")
    try await waitUntil("applied") { write(model, id)?.isDone == true }
    #expect(write(model, id)?.statusText == L10n.Settings.MeconBackend.Writes.Status.applied)
    try await waitUntil("lists read again") { model.snapshot?.channels.contains { $0.id == "chan_social" } == true }
    #expect(backend.contactListReads > readsBefore)
    #expect(backend.deviceWriteRequests.count == 1)
    await model.signOut()
  }

  @Test
  func `only applied reads as done; failed and unknown are told apart`() throws {
    func accepted(_ status: DeviceWriteStatus, detail: String? = nil) throws -> BackendWrite {
      var item = BackendWrite(id: "idem_1", identityID: "ident_1", request: .leaveChannel(channelID: "chan_ops"), title: "Ops")
      let json = """
      {"id":"dw_1","kind":"channel_leave","identity_id":"ident_1","target":{"kind":"channel","id":"chan_ops"},
      "status":"\(status.rawValue)","detail":\(detail.map { "\"\($0)\"" } ?? "null"),"slot":null,
      "created_at":"2030-01-15T10:00:00Z","updated_at":"2030-01-15T10:00:00Z"}
      """
      try item.move(to: .accepted(JSONDecoder().decode(DeviceWrite.self, from: Data(json.utf8))))
      return item
    }
    let pending = BackendWrite(id: "idem_1", identityID: "ident_1", request: .leaveChannel(channelID: "chan_ops"), title: "Ops")
    #expect(pending.outcome == .sending)
    #expect(!pending.isDone)
    #expect(try accepted(.applied).isDone)
    #expect(try !accepted(.queued).isDone)
    #expect(try accepted(.queued).canCheckAgain)
    let failed = try accepted(.failed, detail: "no_free_slot: Ops")
    #expect(!failed.isDone)
    #expect(failed.outcome == .failed("no_free_slot"))
    #expect(!failed.canCheckAgain)
    #expect(failed.statusText == L10n.Settings.MeconBackend.Writes.Status.failedReason(L10n.Settings.MeconBackend.Writes.Reason.noFreeSlot))
    let unknown = try accepted(.unknown)
    #expect(unknown.outcome == .unknown)
    #expect(!unknown.isDone)
    #expect(unknown.canCheckAgain)
    #expect(unknown.statusText == L10n.Settings.MeconBackend.Writes.Status.unknown)
    #expect(unknown.statusText != L10n.Settings.MeconBackend.Writes.Status.failed)
  }

  @Test
  func `a failed write is final and not read again`() async throws {
    let backend = WriteBackend(answers: [.accept("failed")])
    let model = try await model(backend)
    let id = try #require(model.joinChannel(.catalogue(channelID: "chan_social"), title: "Social", as: "ident_1"))
    try await waitUntil("failed") { write(model, id)?.outcome == .failed("no_free_slot") }
    try await Task.sleep(for: .milliseconds(100))
    #expect(backend.deviceWriteReads == 0)
    #expect(write(model, id)?.canCheckAgain == false)
    #expect(write(model, id)?.canTryAgain == false)
    await model.signOut()
  }

  // MARK: Retry

  @Test
  func `an unanswered write is never posted again by itself; Try Again reuses its key`() async throws {
    let backend = WriteBackend(answers: [.lose, .accept("applied")])
    let model = try await model(backend)
    let id = try #require(model.addContact(.contact(id: "contact_bob"), title: "Bob", as: "ident_1"))
    try await waitUntil("not confirmed") { write(model, id)?.outcome == .notConfirmed }
    #expect(write(model, id)?.canTryAgain == true)
    // Nothing more is posted while the user does nothing.
    try await Task.sleep(for: .milliseconds(150))
    #expect(backend.deviceWriteRequests.count == 1)

    model.checkWriteAgain(id)
    try await waitUntil("applied") { write(model, id)?.isDone == true }
    let posts = backend.deviceWriteRequests
    #expect(posts.count == 2)
    #expect(posts.map { $0.headers["Idempotency-Key"] } == [id, id])
    #expect(posts[0].body == posts[1].body)
    #expect(model.writes.count == 1)
    await model.signOut()
  }

  @Test
  func `a definite refusal is final, drops the request and is not posted again`() async throws {
    let backend = WriteBackend(answers: [.refuse(403, "identity_device_absent")])
    let model = try await model(backend)
    let id = try #require(model.joinChannel(.catalogue(channelID: "chan_social"), title: "Social", as: "ident_1"))
    try await waitUntil("refused") { write(model, id)?.outcome == .refused(.identityDeviceAbsent) }
    #expect(write(model, id)?.request == nil)
    #expect(write(model, id)?.statusText == L10n.Settings.MeconBackend.Writes.Refused.identityDeviceAbsent)
    #expect(write(model, id)?.canTryAgain == false)
    #expect(write(model, id)?.canCheckAgain == false)
    model.checkWriteAgain(id)
    try await Task.sleep(for: .milliseconds(100))
    #expect(backend.deviceWriteRequests.count == 1)
    await model.signOut()
  }

  @Test
  func `refusal codes map to their own messages`() {
    func refusal(_ error: ReaderAPIError) -> BackendWriteRefusal {
      BackendWriteRefusal(error)
    }
    func body(_ code: String) -> APIErrorBody {
      APIErrorBody(code: code, message: "synthetic", requestID: "req_1", retryable: false)
    }
    #expect(refusal(.forbidden(body("identity_device_absent"))) == .identityDeviceAbsent)
    #expect(refusal(.forbidden(body("channel_not_shareable"))) == .notShareable)
    #expect(refusal(.forbidden(body("public_channel_fixed"))) == .publicChannelFixed)
    #expect(refusal(.forbidden(body("forbidden"))) == .notAllowed)
    #expect(refusal(.conflict(body("revision_conflict"))) == .revisionConflict)
    #expect(refusal(.conflict(body("already_member"))) == .alreadyMember)
    #expect(refusal(.conflict(body("not_held"))) == .notHeld)
    #expect(refusal(.conflict(body("conflict"))) == .keyReused)
    #expect(refusal(.notFound(nil)) == .notFound)
    #expect(refusal(.unsupportedOperation("addContact")) == .notOffered)
    #expect(refusal(.unauthenticated(nil)) == .signedOut)
    #expect(BackendWriteRefusal.notShareable.text != BackendWriteRefusal.notAllowed.text)
    #expect(BackendWriteRefusal.identityDeviceAbsent.text != BackendWriteRefusal.notAllowed.text)
  }

  // MARK: A changed identity

  @Test
  func `a write the Backend does not find reads the snapshot again and is not sent again`() async throws {
    let backend = WriteBackend(answers: [.refuse(404, "not_found"), .refuse(404, "not_found")])
    let model = try await model(backend)
    #expect(backend.identityReads == 1)

    let id = try #require(model.leaveChannel("chan_ops", title: "Ops", as: "ident_1"))
    try await waitUntil("refused") { write(model, id)?.outcome == .refused(.identityChanged) }
    try await waitUntil("reloaded") { backend.identityReads == 2 }
    #expect(write(model, id)?.request == nil)
    model.checkWriteAgain(id)
    try await Task.sleep(for: .milliseconds(100))
    #expect(backend.deviceWriteRequests.count == 1)

    // A second one is reported, without another reload so soon.
    let second = try #require(model.removeContact("contact_bob", title: "Bob", as: "ident_1"))
    try await waitUntil("refused again") { write(model, second)?.outcome == .refused(.identityChanged) }
    try await Task.sleep(for: .milliseconds(100))
    #expect(backend.identityReads == 2)
    #expect(backend.deviceWriteRequests.count == 2)
    await model.signOut()
  }

  @Test
  func `an invite that is not found keeps its own text and reads the snapshot again`() async throws {
    let backend = WriteBackend(answers: [.refuse(404, "not_found")])
    let model = try await model(backend)
    let id = try #require(model.joinChannel(.invite("mecon-channel:v1?invite=synthetic-invite-token-0002"),
                                            title: "Invite", as: "ident_1"))
    try await waitUntil("refused") { write(model, id)?.outcome == .refused(.notFound) }
    try await waitUntil("reloaded") { backend.identityReads == 2 }
    #expect(backend.deviceWriteRequests.count == 1)
    await model.signOut()
  }

  // MARK: Keys and invites stay secret

  @Test
  func `a channel key never appears in a write's description, mirror or state`() async throws {
    let key = "0123456789abcdef0123456789abcdef"
    let backend = WriteBackend(answers: [.lose, .refuse(409, "already_member")])
    let model = try await model(backend)
    let id = try #require(model.joinChannel(.key(name: "Quiet", key: key), title: "Quiet", as: "ident_1"))
    try await waitUntil("not confirmed") { write(model, id)?.outcome == .notConfirmed }
    let held = try #require(write(model, id))
    var dumped = ""
    dump(held, to: &dumped)
    for text in [String(describing: held), String(reflecting: held), "\(held)", dumped, held.titleText, held.statusText,
                 String(describing: model.writes)] {
      #expect(!text.contains(key), "printed: \(text)")
    }
    // The key went to the Backend once, in the body only.
    #expect(backend.deviceWriteRequests.first?.body.map { String(decoding: $0, as: UTF8.self).contains(key) } == true)
    #expect(!backend.deviceWriteRequests.contains { $0.url.absoluteString.contains(key) })

    // Once the Backend has answered, the request with its key is no longer held.
    model.checkWriteAgain(id)
    try await waitUntil("refused") { write(model, id)?.outcome == .refused(.alreadyMember) }
    #expect(write(model, id)?.request == nil)
    #expect(write(model, id)?.statusText.contains(key) == false)
    await model.signOut()
  }

  @Test
  func `an invite is created on request only and each request mints another`() async throws {
    let backend = WriteBackend(answers: [.accept(""), .lose])
    let model = try await model(backend)
    await model.createInvite(channelID: "chan_ops")
    guard case let .created(invite)? = model.invites["chan_ops"] else {
      Issue.record("no invite: \(String(describing: model.invites))")
      return
    }
    #expect(invite.maxUses == 5)
    await model.createInvite(channelID: "chan_ops")
    #expect(model.invites["chan_ops"] == .notConfirmed)
    try await Task.sleep(for: .milliseconds(50))
    #expect(backend.writeRequests.filter { $0.url.path.hasSuffix("/invites") }.count == 2)
    await model.signOut()
  }

  // MARK: Label and favourite

  @Test
  func `a label change sends the held revision and a change made elsewhere is a conflict to reload`() async throws {
    let backend = WriteBackend()
    let model = try await model(backend)
    await model.editContact("contact_bob", label: .set("Neighbour"), favourite: true)
    #expect(model.contactEdits["contact_bob"] == .saved)
    let bob = try #require(model.snapshot?.contacts.first { $0.id == "contact_bob" })
    #expect(bob.label == "Neighbour")
    #expect(bob.favourite == true)
    #expect(bob.revision == 4)
    let patch = try #require(backend.writeRequests.last { $0.method == .patch })
    let body = try #require(patch.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
    #expect(body["expected_revision"] as? Int == 3)

    backend.changeBobElsewhere()
    await model.editContact("contact_bob", label: .clear, favourite: nil)
    #expect(model.contactEdits["contact_bob"] == .refused(.revisionConflict))
    #expect(model.snapshot?.contacts.first { $0.id == "contact_bob" }?.label == "Neighbour")

    await model.reloadContact("contact_bob")
    #expect(model.contactEdits["contact_bob"] == nil)
    #expect(model.snapshot?.contacts.first { $0.id == "contact_bob" }?.revision == 5)
    await model.editContact("contact_bob", label: .clear, favourite: false)
    #expect(model.contactEdits["contact_bob"] == .saved)
    #expect(model.snapshot?.contacts.first { $0.id == "contact_bob" }?.label == nil)
    await model.signOut()
  }

  @Test
  func `a label changed while the rest of the contacts is read stays, and the rest still arrives`() async throws {
    let backend = WriteBackend(holdingMoreContacts: true)
    let model = try await model(backend)
    #expect(model.snapshot?.contactsState == .loading)
    await model.editContact("contact_bob", label: .set("Neighbour"), favourite: nil)
    #expect(model.contactEdits["contact_bob"] == .saved)
    #expect(model.snapshot?.contactsState == .loading)

    backend.releaseMoreContacts()
    try await waitUntil("all contacts read") { model.snapshot?.contactsState == .loaded }
    #expect(model.snapshot?.contacts.map(\.id) == ["contact_bob", "contact_later"])
    #expect(model.snapshot?.contacts.first?.label == "Neighbour")
    await model.signOut()
  }

  /// A read of all contacts got its first page, then a contact is edited or removed here, and the
  /// read ends last of all.
  private func modelWithHeldRead(_ backend: WriteBackend) async throws -> (model: MeconBackendModel, read: Task<Void, Never>, reads: Int) {
    let model = try await model(backend)
    backend.releaseMoreContacts()
    try await waitUntil("all contacts read") { model.snapshot?.contactsState == .loaded }
    try await waitUntil("stream live") { if case .live = model.syncStatus { true } else { false } }
    let reads = backend.contactsReadsToTheEnd
    backend.holdNextContactsRead(true)
    let read = Task { await model.reloadLists() }
    try await waitUntil("the read is held") { backend.contactsReadsToTheEnd == reads + 1 }
    return (model, read, reads)
  }

  @Test
  func `a label changed while all contacts are read again is still there after the read`() async throws {
    let backend = WriteBackend(holdingMoreContacts: true)
    let (model, read, reads) = try await modelWithHeldRead(backend)
    await model.editContact("contact_bob", label: .set("Neighbour"), favourite: nil)
    #expect(model.snapshot?.contacts.first?.label == "Neighbour")
    // Seen only by a read that begins after the edit.
    backend.changeBobElsewhere()

    backend.holdNextContactsRead(false)
    await read.value
    #expect(backend.contactsReadsToTheEnd == reads + 2, "read again, once")
    #expect(model.snapshot?.contacts.map(\.id) == ["contact_bob", "contact_later"])
    #expect(model.snapshot?.contacts.first?.label == "set elsewhere (synthetic)")
    #expect(model.snapshot?.contacts.first?.revision == 5)
    await model.signOut()
  }

  @Test
  func `a contact removed by an applied write does not come back with a read that began before it`() async throws {
    let backend = WriteBackend(answers: [.accept("applied")], holdingMoreContacts: true)
    let (model, read, reads) = try await modelWithHeldRead(backend)
    let id = try #require(model.removeContact("contact_bob", title: "Bob", as: "ident_1"))
    try await waitUntil("applied") { write(model, id)?.isDone == true }
    try await waitUntil("lists read again") { model.snapshot?.contacts.map(\.id) == ["contact_later"] }
    #expect(backend.contactsReadsToTheEnd == reads + 2)

    backend.holdNextContactsRead(false)
    await read.value
    #expect(model.snapshot?.contacts.map(\.id) == ["contact_later"])
    await model.signOut()
  }

  // MARK: Account isolation

  @Test
  func `signing out drops every write, edit, invite and the catalogue`() async throws {
    let backend = WriteBackend(answers: [.lose, .accept("")])
    let model = try await model(backend)
    let id = try #require(model.joinChannel(.key(name: "Quiet", key: "0123456789abcdef0123456789abcdef"), title: "Quiet", as: "ident_1"))
    try await waitUntil("not confirmed") { write(model, id)?.outcome == .notConfirmed }
    await model.createInvite(channelID: "chan_ops")
    await model.loadCatalogue()
    await model.editContact("contact_bob", label: .set("Neighbour"), favourite: nil)
    #expect(!model.writes.isEmpty)
    #expect(!model.invites.isEmpty)
    #expect(model.catalogue != nil)
    #expect(!model.contactEdits.isEmpty)

    await model.signOut()
    #expect(model.writes.isEmpty)
    #expect(model.invites.isEmpty)
    #expect(model.catalogue == nil)
    #expect(model.contactEdits.isEmpty)
    // Nothing of the old account can be posted again.
    let before = backend.deviceWriteRequests.count
    model.checkWriteAgain(id)
    try await Task.sleep(for: .milliseconds(50))
    #expect(backend.deviceWriteRequests.count == before)
  }
}
