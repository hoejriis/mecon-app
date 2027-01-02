import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// A synthetic Backend that offers one device to its signed-in user. An accept lists the device;
/// answers come as scripted, one per post, and then succeed.
private final class OfferBackend: HTTPTransport, EventStreamTransport, @unchecked Sendable {
  enum Answer {
    case take
    /// The answer is lost after the Backend took it.
    case lose
    case refuse(Int, String)
  }

  private let lock = NSLock()
  private var requests: [HTTPRequest] = []
  private var answers: [Answer]
  private var state = "pending"
  private var failsList = false
  private var streams: [AsyncThrowingStream<Data, Error>.Continuation] = []
  let capability: String

  init(capability: String = "available", answers: [Answer] = []) {
    self.capability = capability
    self.answers = answers
  }

  var posts: [HTTPRequest] {
    lock.withLock { requests.filter { $0.method == .post && $0.url.path.contains("/assignment-offers/") } }
  }

  func reads(_ path: String) -> Int {
    lock.withLock { requests.count { $0.method == .get && $0.url.path.hasSuffix(path) } }
  }

  func setFailsList(_ fails: Bool) {
    lock.withLock { failsList = fails }
  }

  private static func json(_ object: Any, status: Int = 200) -> HTTPResponse {
    HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
  }

  private static func list(_ items: [[String: Any]]) -> HTTPResponse {
    json(["items": items, "next_cursor": NSNull(), "as_of": "2030-01-15T10:00:00Z"])
  }

  private static func error(_ status: Int, _ code: String) -> HTTPResponse {
    json(["code": code, "message": "synthetic", "request_id": "req_1", "retryable": false], status: status)
  }

  private static func offer(_ state: String) -> [String: Any] {
    [
      "id": "aoff_1", "device": ["id": "dev_offered", "role": "companion", "label": "North (synthetic)"],
      "offered_by": ["display_name": "Olga (synthetic)"], "created_at": "2030-01-15T10:00:00Z",
      "expires_at": "2030-01-22T10:00:00Z", "state": state,
    ]
  }

  private func answer(_ request: HTTPRequest) -> HTTPResponse {
    lock.withLock {
      let taken = request.url.lastPathComponent == "accept" ? "accepted" : "declined"
      switch answers.isEmpty ? .take : answers.removeFirst() {
      case .take: state = taken
      case .lose:
        state = taken
        return HTTPResponse(status: 503)
      case let .refuse(status, code): return Self.error(status, code)
      }
      return Self.json(Self.offer(state))
    }
  }

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    let (state, failsList) = lock.withLock {
      requests.append(request)
      return (self.state, self.failsList)
    }
    let path = request.url.path
    if path.hasSuffix("/logout") { return HTTPResponse(status: 204) }
    if path.contains("/assignment-offers/") { return answer(request) }
    if path.hasSuffix("/assignment-offers") {
      return failsList ? HTTPResponse(status: 503) : Self.list(state == "pending" ? [Self.offer(state)] : [])
    }
    if path.hasSuffix("/session") {
      return Self.json([
        "user": ["id": "usr_synthetic_alice", "display_name": "Alice (synthetic)"],
        "capabilities": [
          "devices": "available", "messaging": "available", "send": "available", "events": "available", "observations": "unavailable",
          "assignment_offers": capability,
        ],
        "contract_version": "1.0", "csrf_token": "synthetic-csrf-not-a-secret", "expires_at": "2030-01-31T00:00:00Z",
      ])
    }
    if path.hasSuffix("/devices") {
      return Self.list(state != "accepted" ? [] : [[
        "id": "dev_offered", "role": "companion", "label": "North (synthetic)", "capability_evidence": [String: Bool](),
        "reachability": "online", "observed_at": "2030-01-15T10:00:00Z",
      ]])
    }
    return Self.list([])
  }

  func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    let stream = AsyncThrowingStream<Data, Error> { continuation in
      self.lock.withLock { self.streams.append(continuation) }
    }
    return HTTPStreamResponse(status: 200, headers: ["Content-Type": "text/event-stream"], bytes: stream)
  }
}

@Suite("MECON Backend device offers", .serialized)
@MainActor
struct MeconBackendOffersTests {
  private func model(_ backend: OfferBackend) async throws -> MeconBackendModel {
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    let model = MeconBackendModel(account: account)
    await model.loadIfNeeded()
    try await waitUntil("live") { if case .live = model.syncStatus { true } else { false } }
    await model.loadOffers()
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

  @Test
  func `without the capability no offer is read or answered`() async throws {
    let backend = OfferBackend(capability: "unavailable")
    let model = try await model(backend)
    model.answerOffer("aoff_1", .accept)
    #expect(model.offersScope == nil)
    #expect(model.offers.isEmpty)
    #expect(!model.offersFailed)
    #expect(backend.reads("/assignment-offers") == 0)
    #expect(backend.posts.isEmpty)
    await model.signOut()
  }

  @Test
  func `an accepted offer lists the device and can not be answered again`() async throws {
    let backend = OfferBackend()
    let model = try await model(backend)
    let offer = try #require(model.offers.first)
    #expect(offer.canAccept && offer.canDecline && offer.statusText == nil)
    #expect(model.snapshot?.devices.isEmpty == true)
    let conversationReads = backend.reads("/conversations")

    model.answerOffer("aoff_1", .accept)
    // A second tap while the first is on its way posts nothing.
    model.answerOffer("aoff_1", .accept)
    model.answerOffer("aoff_1", .decline)
    try await waitUntil("device listed") { model.snapshot?.devices.contains { $0.id == "dev_offered" } == true }
    #expect(backend.reads("/conversations") > conversationReads)
    #expect(backend.posts.map(\.url.lastPathComponent) == ["accept"])
    let accepted = try #require(model.offers.first)
    #expect(accepted.statusText == L10n.Settings.MeconBackend.Offers.accepted)
    #expect(!accepted.canAccept && !accepted.canDecline && !accepted.canTryAgain)

    // It is no longer listed: the next read takes it off the page.
    await model.loadOffers()
    #expect(model.offers.isEmpty)
    await model.signOut()
  }

  @Test
  func `a declined offer assigns nothing and reads nothing again`() async throws {
    let backend = OfferBackend()
    let model = try await model(backend)
    let deviceReads = backend.reads("/devices")
    model.answerOffer("aoff_1", .decline)
    try await waitUntil("declined") { model.offers.first?.answer?.phase == .done }
    try await Task.sleep(for: .milliseconds(50))
    #expect(model.offers.first?.statusText == L10n.Settings.MeconBackend.Offers.declined)
    #expect(backend.posts.map(\.url.lastPathComponent) == ["decline"])
    #expect(backend.reads("/devices") == deviceReads)
    await model.signOut()
  }

  @Test
  func `a lost answer is not repeated by itself; Try Again sends the same answer with the same key`() async throws {
    let backend = OfferBackend(answers: [.lose])
    let model = try await model(backend)
    model.answerOffer("aoff_1", .accept)
    try await waitUntil("not confirmed") { model.offers.first?.canTryAgain == true }
    // No other answer meanwhile, and a read that no longer lists the offer keeps it.
    model.answerOffer("aoff_1", .decline)
    await model.loadOffers()
    try await Task.sleep(for: .milliseconds(100))
    #expect(backend.posts.count == 1)
    #expect(model.offers.first?.canTryAgain == true)

    model.repeatOfferAnswer("aoff_1")
    try await waitUntil("device listed") { model.snapshot?.devices.isEmpty == false }
    let posts = backend.posts
    #expect(posts.map(\.url.lastPathComponent) == ["accept", "accept"])
    #expect(posts[0].headers["Idempotency-Key"] != nil)
    #expect(posts[0].headers["Idempotency-Key"] == posts[1].headers["Idempotency-Key"])
    await model.signOut()
  }

  @Test(arguments: [(429, "rate_limited"), (401, "unauthenticated"), (403, "forbidden")])
  func `a refusal of a repeated answer that says nothing of the first keeps it and its key`(status: Int, code: String) async throws {
    let backend = OfferBackend(answers: [.lose, .refuse(status, code)])
    let model = try await model(backend)
    model.answerOffer("aoff_1", .accept)
    try await waitUntil("not confirmed") { model.offers.first?.canTryAgain == true }
    model.repeatOfferAnswer("aoff_1")
    try await waitUntil("repeated") { backend.posts.count == 2 && model.offers.first?.answer?.phase != .submitting }
    #expect(model.offers.first?.canTryAgain == true)
    model.repeatOfferAnswer("aoff_1")
    try await waitUntil("accepted") { model.offers.first?.answer?.phase == .done }
    #expect(Set(backend.posts.map { $0.headers["Idempotency-Key"] }).count == 1)
    await model.signOut()
  }

  @Test
  func `after the offerer lost the authority only a decline is left, with a new key`() async throws {
    let backend = OfferBackend(answers: [.refuse(409, "offer_authority_lost")])
    let model = try await model(backend)
    model.answerOffer("aoff_1", .accept)
    try await waitUntil("refused") { model.offers.first?.answer?.phase == .refused(.offer(.authorityLost)) }
    // Also after the offers are read again.
    await model.loadOffers()
    let offer = try #require(model.offers.first)
    #expect(!offer.canAccept && offer.canDecline && !offer.canTryAgain)
    model.answerOffer("aoff_1", .accept)
    #expect(backend.posts.count == 1)
    model.answerOffer("aoff_1", .decline)
    try await waitUntil("declined") { model.offers.first?.answer?.phase == .done }
    let keys = backend.posts.map { $0.headers["Idempotency-Key"] }
    #expect(keys.count == 2 && keys[0] != keys[1])
    await model.signOut()
  }

  private nonisolated static let refusals: [(String, Int, BackendOfferRefusal, Bool)] = [
    ("offer_expired", 409, .offer(.expired), false),
    ("offer_answered", 409, .offer(.answered), false),
    ("offer_withdrawn", 409, .offer(.withdrawn), false),
    ("not_found", 404, .notFound, false),
    ("device_assigned", 409, .offer(.deviceAssigned), true),
    ("conflict", 409, .other(.keyReused), true),
    ("rate_limited", 429, .other(.rateLimited), true),
  ]

  @Test(arguments: refusals)
  func `a refusal says why, and only some leave the offer open`(code: String, status: Int, refusal: BackendOfferRefusal, open: Bool) async throws {
    let backend = OfferBackend(answers: [.refuse(status, code)])
    let model = try await model(backend)
    model.answerOffer("aoff_1", .accept)
    try await waitUntil("refused") { model.offers.first?.answer?.phase == .refused(refusal) }
    let offer = try #require(model.offers.first)
    #expect(offer.statusText == refusal.text)
    #expect(offer.canAccept == open)
    #expect(offer.canDecline == open)
    #expect(!offer.canTryAgain)
    #expect(backend.posts.count == 1)
    await model.signOut()
  }

  @Test
  func `a failed read says so, keeps what was read, and a later one recovers`() async throws {
    let backend = OfferBackend()
    let model = try await model(backend)
    backend.setFailsList(true)
    await model.loadOffers()
    #expect(model.offersFailed)
    #expect(model.offers.count == 1)
    backend.setFailsList(false)
    await model.loadOffers()
    #expect(!model.offersFailed)
    await model.signOut()
    #expect(model.offers.isEmpty)
  }
}
