import Foundation
@testable import MECONReaderAPI
import Testing

private struct Unauthorized: HTTPTransport, EventStreamTransport {
  func send(_: HTTPRequest) async throws -> HTTPResponse {
    HTTPResponse(status: 401, body: Data(
      #"{"code":"session_expired","message":"secret words","request_id":"req_42","retryable":false}"#.utf8
    ))
  }

  func openStream(_: HTTPRequest) async throws -> HTTPStreamResponse {
    throw ReaderAPIError.transport("unused")
  }
}

private final class Exchanges: @unchecked Sendable {
  private let lock = NSLock()
  private var all: [ReaderAPIExchange] = []

  func add(_ exchange: ReaderAPIExchange) {
    lock.lock(); defer { lock.unlock() }
    all.append(exchange)
  }

  func matching(_ path: String) -> [ReaderAPIExchange] {
    lock.lock(); defer { lock.unlock() }
    return all.filter { $0.path == path }
  }
}

/// Marks the tasks of one test, so that what other suites report beside it is left out.
private enum Observed {
  @TaskLocal static var here = false
}

/// What one test's client reported, exchanges and phases.
private final class Reports: Sendable {
  let exchanges = Lock<[ReaderAPIExchange]>([])
  let phases = Lock<[ReaderAPIPhase]>([])

  func install() {
    ReaderAPIExchangeLog.observer = { [exchanges] one in if Observed.here { exchanges.with { $0.append(one) } } }
    ReaderAPIPhaseLog.observer = { [phases] one in if Observed.here { phases.with { $0.append(one) } } }
  }

  static func uninstall() {
    ReaderAPIExchangeLog.observer = nil
    ReaderAPIPhaseLog.observer = nil
  }

  /// `name outcome count`, without the durations.
  var steps: [String] {
    phases.with { $0 }.map { phase in
      let outcome = switch phase.outcome {
      case .succeeded: "ok"
      case .cancelled: "cancelled"
      case let .failed(error): error?.kind ?? "error"
      }
      return "\(phase.name.rawValue) \(outcome) \(phase.count.map(String.init) ?? "-")"
    }
  }
}

@Suite("Diagnostics", .serialized)
struct DiagnosticsTests {
  private let body = APIErrorBody(code: "session_expired", message: "secret words", requestID: "req_42", retryable: false)

  @Test
  func `the NSError form carries domain, status, code and request id`() {
    let error = ReaderAPIError.server(status: 503, body) as NSError
    #expect(error.domain == "MECONReaderAPI.ReaderAPIError")
    #expect(error.code == 503)
    #expect(error.userInfo["code"] as? String == "session_expired")
    #expect(error.userInfo["request_id"] as? String == "req_42")
    #expect(!error.localizedDescription.contains("request_id="))
  }

  @Test
  func `associated text and strings not shaped like identifiers are left out`() {
    let hostile = APIErrorBody(code: "alice@example.org", message: "m", requestID: "two words", retryable: false)
    #expect(ReaderAPIError.conflict(hostile).logDescription == "kind=conflict status=409 code=none request_id=none")
    #expect(!ReaderAPIError.decoding("secret words").logDescription.contains("secret"))
    #expect(ReaderAPIError.transport("-1009: secret words").logDescription.hasSuffix("urlerror=-1009"))
    #expect(!ReaderAPIError.transport("-1009: secret words").logDescription.contains("secret"))
  }

  @Test
  func `an exchange is observed with its status, and a sign-in request id is not in its path`() async throws {
    let seen = Exchanges()
    ReaderAPIExchangeLog.observer = { seen.add($0) }
    defer { ReaderAPIExchangeLog.observer = nil }
    let base = try #require(URL(string: "https://diagnostics.example.invalid/api/reader/v1"))
    let client = ReaderAPIClient(baseURL: base, transport: Unauthorized(), eventTransport: Unauthorized())
    _ = try? await client.pollLogin(requestID: "login_capability_0123456789")

    // Other suites run beside this one and their exchanges are observed too: pick this test's by its request id.
    let exchange = try #require(seen.matching("login/:id").first { $0.error?.safeRequestID == "req_42" })
    #expect(exchange.method == .get)
    #expect(exchange.status == 401)
  }

  @Test(arguments: [
    // 30 bytes in base64url: exactly 40 characters.
    "Zm9vYmFy-c2Vzc2lvbl92YWx1ZQ_Q1NSRnRva2Vu", "zm9vymfy-c2vzc2lvbl92ywx1zq_q1nsrnrva2vu",
    // 24 bytes in base64url and 16 in hex: 32 characters.
    "Zm9vYmFy-c2Vzc2lvbl92YWx1ZQ_Q1NS", "0a1b2c3d0a1b2c3d0a1b2c3d0a1b2c3d", "0A1B2C3D0A1B2C3D0A1B2C3D0A1B2C3D",
  ])
  func `a random-looking value is redacted from 32 characters, any mixed one from 40`(value: String) {
    #expect(LogIdentifier.filter(value) == "redacted")
  }

  @Test(arguments: [
    // The Backend's ids: 16 bytes in hex after a prefix.
    "dep_0a1b2c3d0a1b2c3d0a1b2c3d0a1b2c3d", "att_0f8fad5b-d9cb-469f-a165-70867728950e",
    "0F8FAD5B-D9CB-469F-A165-70867728950E", "att_0F8FAD5B-D9CB-469F-A165-70867728950E",
    "device_write_not_available_for_this_identity", "backend-2.region-1.example.invalid", "0a1b2c3d0a1b2c3d",
  ])
  func `an id or a code that is no secret is kept`(value: String) {
    #expect(LogIdentifier.filter(value) == value)
  }

  @Test
  func `only a known path template is kept, and a secret-shaped code is redacted`() throws {
    let base = try #require(URL(string: "https://diagnostics.example.invalid/api/reader/v1"))
    let token = String(repeating: "0a1b2c3d", count: 8)
    func path(_ tail: String) throws -> String {
      try ReaderAPIExchangeLog.path(of: #require(URL(string: "\(base.absoluteString)/\(tail)")), under: base)
    }
    #expect(try path("conversations/conv_1/messages?cursor=x") == "conversations/:id/messages")
    #expect(try path("leases/keys") == "leases/keys")
    #expect(try path("login/\(token)") == "login/:id")
    #expect(try path("capability/\(token)") == "unmatched")
    #expect(try path("devices/\(token)") == "unmatched")
    let hostile = APIErrorBody(code: token, message: "m", requestID: token, retryable: false)
    #expect(ReaderAPIError.conflict(hostile).logDescription == "kind=conflict status=409 code=redacted request_id=redacted")
  }

  @Test
  func `every request carries its own id, and the exchange reports the same one`() async throws {
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    let transport = MockTransport(handler: ReadModelTests.backend(ReadModelTests.Account(
      userID: "usr_synthetic_alice", secret: "s", identities: [ReadModelTests.identity("ident_x_1")]
    )))
    let client = makeClient(transport)
    try await Observed.$here.withValue(true) {
      _ = try await ReadModelLoader(client: client).load()
      _ = try? await client.startLogin(email: "alice@example.org")
    }

    let sent = transport.requests.map { $0.header("X-Request-Id") ?? "" }
    #expect(sent.count >= 8)
    #expect(sent.allSatisfy { UUID(uuidString: $0) != nil && $0 == $0.lowercased() })
    #expect(Set(sent).count == sent.count)
    #expect(reports.exchanges.with { $0 }.map(\.requestID) == sent)
  }

  @Test
  func `the event stream request carries an id and is reported as an exchange`() async {
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    let transport = MockTransport(
      scripts: [.status(503, body: errorBody("unavailable")), .frames([], ends: false)],
      handler: { _ in jsonResponse(sessionData()) }
    )
    let client = makeClient(transport)
    await Observed.$here.withValue(true) {
      _ = await collect(client.events()) { if case .connected = $0 { true } else { false } }
    }

    let sent = transport.requests.filter { $0.url.path.hasSuffix("/events") }.map { $0.header("X-Request-Id") ?? "" }
    let seen = reports.exchanges.with { $0 }.filter { $0.path == "events" }
    #expect(sent.count == 2)
    #expect(Set(sent).count == 2)
    #expect(sent.allSatisfy { UUID(uuidString: $0) != nil })
    #expect(seen.map(\.requestID) == sent)
    #expect(seen.map(\.status) == [503, 200])
    #expect(seen.map { $0.error?.kind } == ["server", nil])
    #expect(seen.first?.error?.safeRequestID == "req_synthetic_1")
  }

  @Test
  func `a stream that cannot be opened is reported without a status`() async {
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    var script = StreamScript()
    script.openError = ReaderAPIError.invalidArgument("x")
    let client = makeClient(MockTransport(scripts: [script], handler: { _ in jsonResponse(sessionData()) }))
    await Observed.$here.withValue(true) {
      _ = await collect(client.events())
    }

    let seen = reports.exchanges.with { $0 }.filter { $0.path == "events" }
    #expect(seen.map(\.status) == [nil])
    #expect(seen.map { $0.error?.kind } == ["invalid_argument"])
    #expect(seen.allSatisfy { !$0.requestID.isEmpty })
  }

  @Test(arguments: [
    ("coverage-sources", "coverage-sources"),
    ("coverage-sources/src_1", "coverage-sources/:id"),
    ("coverage-sources/src_1/consent", "coverage-sources/:id/consent"),
    ("coverage-sources/src_1/consent/withdraw", "coverage-sources/:id/consent/withdraw"),
    ("coverage-sources/src_1/credentials", "coverage-sources/:id/credentials"),
    ("coverage-sources/src_1/credentials/cred_1/revoke", "coverage-sources/:id/credentials/:id/revoke"),
    ("assignment-offers", "assignment-offers"),
    ("assignment-offers/aoff_1/accept", "assignment-offers/:id/accept"),
    ("assignment-offers/aoff_1/decline", "assignment-offers/:id/decline"),
  ])
  func `a path has its template`(path: String, template: String) {
    #expect(ReaderAPIExchangeLog.template(of: path) == template)
  }

  @Test
  func `loading reports each step with its count, and a history read its messages`() async throws {
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    let loader = ReadModelLoader(client: makeClient(MockTransport(handler: ReadModelTests.backend(ReadModelTests.Account(
      userID: "usr_synthetic_alice", secret: "s", identities: [ReadModelTests.identity("ident_x_1")]
    )))))
    try await Observed.$here.withValue(true) {
      _ = try await loader.load()
      _ = try await loader.history(of: "conv_x_1")
    }

    #expect(reports.steps == [
      "session ok -", "devices ok 1", "identities ok 1", "conversations ok 1", "contacts ok 1", "channels ok 1",
      "confirm ok -", "history ok 1",
    ])
  }

  @Test
  func `a step that fails is reported with the kind of its error`() async {
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    let loader = ReadModelLoader(client: makeClient(MockTransport(handler: { _ in
      jsonResponse(500, errorBody("boom"))
    })))
    await Observed.$here.withValue(true) {
      _ = try? await loader.load()
    }

    #expect(reports.steps == ["session server -"])
  }

  @Test
  func `synchronizing reports when the stream connects and when it is lost`() async {
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    let server = AccountSyncTests.Server()
    let (sync, _) = AccountSyncTests.make(server, scripts: [.frames([]), .frames([], ends: false)])
    await Observed.$here.withValue(true) {
      _ = await AccountSyncTests.run(sync) { updates in
        AccountSyncTests.statuses(updates).filter { if case .live = $0 { true } else { false } }.count == 2
      }
    }

    let stream = reports.steps.filter { $0.hasPrefix("stream") }
    #expect(stream == ["stream ok -", "stream transport -", "stream ok -", "stream cancelled -"])
  }

  // MARK: Every end of the stream, and the reads outside a load

  /// The steps one sync reports over the lists already held, until `stop` holds or it ends.
  private func steps(
    _ server: AccountSyncTests.Server, _ events: [String],
    onceHeld change: (inout AccountSyncTests.Server.State) -> Void = { _ in },
    until stop: @escaping @Sendable ([SyncUpdate]) -> Bool = { _ in false }
  ) async -> [String] {
    let cache = await AccountSyncTests.held(server)
    server.set(change)
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    let (sync, _) = AccountSyncTests.make(server, scripts: [.frames(events, ends: false)], cache: cache, resumeFrom: "c0")
    await Observed.$here.withValue(true) { _ = await AccountSyncTests.run(sync, until: stop) }
    return reports.steps
  }

  @Test
  func `a cancelled stream reports one end`() async {
    let steps = await steps(AccountSyncTests.Server(), [], until: { updates in
      AccountSyncTests.statuses(updates).contains { if case .live = $0 { true } else { false } }
    })
    #expect(steps == ["stream ok -", "stream cancelled -"])
  }

  @Test
  func `a revoked session ends the stream with the kind of its error`() async {
    let steps = await steps(AccountSyncTests.Server(), [AccountSyncTests.event("e1", "session_revoked", nil)])
    #expect(steps == ["stream ok -", "stream unauthenticated -"])
  }

  @Test
  func `an event whose read ends the sync ends the stream with that error`() async {
    let steps = await steps(
      AccountSyncTests.Server(), [AccountSyncTests.event("e1", "message")], onceHeld: { $0.conversationFailures = [401] }
    )
    #expect(steps == ["stream ok -", "conversation_refresh unauthenticated -", "stream unauthenticated -"])
  }

  @Test
  func `another account found by an event's reload ends the stream with an error`() async {
    let steps = await steps(
      AccountSyncTests.Server(), [AccountSyncTests.event("e1", "authorization_changed", nil)],
      onceHeld: { $0.bobAfterSessionReads = 0 }
    )
    #expect(steps.filter { $0.hasPrefix("stream") } == ["stream ok -", "stream error -"])
  }

  @Test
  func `the reads an event asks for are reported as steps`() async {
    let steps = await steps(AccountSyncTests.Server(), [
      AccountSyncTests.event("e1", "message"), AccountSyncTests.event("e2", "device_status", "dev_x_1"),
    ], until: { AccountSyncTests.snapshots($0).count == 2 })
    #expect(steps == ["stream ok -", "conversation_refresh ok -", "devices_refresh ok 1", "stream cancelled -"])
  }

  @Test
  func `the account check after a history read is a step of its own`() async {
    let server = AccountSyncTests.Server()
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    await Observed.$here.withValue(true) { _ = await AccountSyncTests.held(server) }
    #expect(reports.steps.filter { $0.hasPrefix("history") } == ["history ok 1", "history_confirm ok -"])
  }

  @Test
  func `the account check after the rest of the contacts is a step of its own`() async {
    let contacts = ContactsLoadTests.Contacts()
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    let server = AccountSyncTests.Server()
    let (sync, _) = AccountSyncTests.make(server, scripts: [.frames([], ends: false)], handler: contacts.handler(server))
    await Observed.$here.withValue(true) {
      _ = await AccountSyncTests.run(sync) { ContactsLoadTests.states($0).last == .loaded }
    }
    #expect(reports.steps.filter { $0.hasPrefix("contacts") } == ["contacts ok 1", "contacts ok 2", "contacts_confirm ok -"])
  }

  /// The session becomes another user's after this many reads: two belong to the load, and the third is the
  /// check after a history read.
  @Test(arguments: [(1, "confirm"), (2, "history_confirm")])
  func `a check that finds another account is reported as failed`(sessionReads: Int, step: String) async {
    let server = AccountSyncTests.Server()
    server.set { $0.bobAfterSessionReads = sessionReads }
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    await Observed.$here.withValue(true) { _ = await AccountSyncTests.held(server) }
    #expect(reports.steps.filter { $0.contains("confirm") }.last == "\(step) error -")
  }

  @Test
  func `a check after the rest of the contacts that finds another account is reported as failed`() async {
    let contacts = ContactsLoadTests.Contacts()
    let reports = Reports()
    reports.install()
    defer { Reports.uninstall() }
    let server = AccountSyncTests.Server()
    server.set { $0.bobAfterSessionReads = 2 }
    let (sync, _) = AccountSyncTests.make(server, scripts: [.frames([], ends: false)], handler: contacts.handler(server))
    await Observed.$here.withValue(true) { _ = await AccountSyncTests.run(sync) { _ in false } }
    #expect(reports.steps.filter { $0.contains("confirm") } == ["confirm ok -", "contacts_confirm error -"])
  }
}
