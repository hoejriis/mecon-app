import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct ReaderAccountTests {
  private static let hostA = URL(string: "https://reader-a.example.invalid/api/reader/v1")!
  private static let hostB = URL(string: "https://reader-b.example.invalid/api/reader/v1")!

  /// Builds accounts whose clients use one mock transport per host and one in-memory
  /// cookie store per host, both visible to the test.
  private final class Harness: @unchecked Sendable {
    let endpoints: InMemoryEndpointStore
    let cookies: [String: InMemorySessionCookieStore]
    let transports: [String: MockTransport]
    let factoryHosts = Lock<[String]>([])
    var backoff: any Sleeper = InstantSleeper()

    init(endpoint: URL? = nil, cookieA: SessionCookie? = nil, handlerA: @escaping MockTransport.Handler, handlerB: @escaping MockTransport.Handler = { _ in HTTPResponse(status: 500) }) {
      endpoints = InMemoryEndpointStore(initial: endpoint)
      cookies = [
        "reader-a.example.invalid": InMemorySessionCookieStore(initial: cookieA),
        "reader-b.example.invalid": InMemorySessionCookieStore(),
      ]
      transports = [
        "reader-a.example.invalid": MockTransport(handler: handlerA),
        "reader-b.example.invalid": MockTransport(handler: handlerB),
      ]
    }

    func account() -> ReaderAccount {
      let cookies = cookies
      let transports = transports
      let hosts = factoryHosts
      let backoff = backoff
      return ReaderAccount(
        endpointStore: endpoints,
        cookieStores: { host in cookies[host] ?? InMemorySessionCookieStore() },
        makeClient: { url, store in
          let host = url.host ?? ""
          hosts.with { $0.append(host) }
          // The store handed to the client must be the one for this host.
          expectTrue(store as AnyObject === cookies[host], "cookie store of another host")
          let transport = transports[host] ?? MockTransport()
          return ReaderAPIClient(
            baseURL: url, transport: transport, eventTransport: transport,
            sleeper: SystemSleeper(), backoffSleeper: backoff
          )
        }
      )
    }

    func requests(_ host: String) -> [HTTPRequest] {
      transports[host]?.requests ?? []
    }
  }

  private static let sessionOK: MockTransport.Handler = { request in
    request.url.path.hasSuffix("/session") ? jsonResponse(sessionData()) : HTTPResponse(status: 204)
  }

  private static func login(poll: String) -> MockTransport.Handler {
    { request in
      let path = request.url.path
      if path.hasSuffix("/session") { return jsonResponse(sessionData()) }
      if request.method == .post, path.hasSuffix("/login") { return try jsonResponse(202, Contract.fixture("login-started")) }
      if path.contains("/login/") { return try jsonResponse(Contract.fixture(poll)) }
      return HTTPResponse(status: 500)
    }
  }

  @Test func `no stored endpoint means standalone`() async {
    let account = Harness(handlerA: Self.sessionOK).account()
    await account.restore()
    let state1 = await account.state
    expectEqual(state1, .noEndpoint)
    let client2 = await account.client
    expectNil(client2)
  }

  @Test func `only https endpoints are accepted and the endpoint is stored`() async throws {
    let harness = Harness(handlerA: Self.sessionOK)
    let account = harness.account()
    do {
      try await account.configure(baseURL: unwrap(URL(string: "http://reader-a.example.invalid/api/reader/v1")))
      failTest("accepted http")
    } catch {
      guard case .insecureBaseURL? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    try expectNil(harness.endpoints.load())
    try await account.configure(baseURL: Self.hostA)
    try expectEqual(harness.endpoints.load(), Self.hostA)
    let state3 = await account.state
    expectEqual(state3, .signedOut)
  }

  @Test func `a stored session that still holds signs in on restore`() async {
    let harness = Harness(endpoint: Self.hostA, cookieA: SessionCookie(value: "synthetic"), handlerA: Self.sessionOK)
    let account = harness.account()
    await account.restore()
    guard case .signedIn = await account.state else { return failTest("expected signedIn") }
  }

  @Test func `a stored session the Backend rejects ends as expired and is forgotten`() async throws {
    let harness = Harness(endpoint: Self.hostA, cookieA: SessionCookie(value: "synthetic")) { _ in
      jsonResponse(401, errorBody("unauthenticated"))
    }
    let account = harness.account()
    await account.restore()
    let state4 = await account.state
    expectEqual(state4, .ended(.sessionExpired))
    try expectNil(harness.cookies["reader-a.example.invalid"]?.load())
  }

  @Test(arguments: ["session_revoked", "credential_revoked"])
  func `a stored session the Backend answers revoked ends as revoked and is forgotten`(code: String) async throws {
    let harness = Harness(endpoint: Self.hostA, cookieA: SessionCookie(value: "synthetic")) { _ in
      jsonResponse(401, errorBody(code))
    }
    let account = harness.account()
    await account.restore()
    let state = await account.state
    expectEqual(state, .ended(.revoked))
    let unreachable = await account.sessionUnreachable
    expectEqual(unreachable, false)
    try expectNil(harness.cookies["reader-a.example.invalid"]?.load())
  }

  @Test func `a revocation outlives a second session read, and is recorded before the cookie goes`() async throws {
    let code = Lock("session_revoked")
    let harness = Harness(endpoint: Self.hostA, cookieA: SessionCookie(value: "synthetic")) { _ in
      jsonResponse(401, errorBody(code.with { $0 }))
    }
    let account = harness.account()
    let recorded = Lock<[String]>([])
    let cookies = harness.cookies["reader-a.example.invalid"]
    await account.onRevocation { url in
      let held = (try? cookies?.load()) != nil
      recorded.with { $0.append("\(url.host ?? "") cookie=\(held)") }
    }
    await account.restore()
    expectEqual(recorded.with { $0 }, ["reader-a.example.invalid cookie=true"])
    try expectNil(cookies?.load())
    // The next read carries no cookie, so it is a plain 401.
    code.with { $0 = "unauthenticated" }
    await account.restore()
    let state = await account.state
    expectEqual(state, .signedOut)
    let taken = await account.takeRevocation()
    expectTrue(taken)
    let again = await account.takeRevocation()
    expectFalse(again, "taken once")
  }

  @Test func `a revocation at one host is not another's`() async throws {
    let harness = Harness(endpoint: Self.hostA, cookieA: SessionCookie(value: "synthetic")) { _ in
      jsonResponse(401, errorBody("session_revoked"))
    }
    let account = harness.account()
    await account.restore()
    try await account.configure(baseURL: Self.hostB)
    let taken = await account.takeRevocation()
    expectFalse(taken)
  }

  @Test func `a plain 401 records no revocation`() async {
    let harness = Harness(endpoint: Self.hostA, cookieA: SessionCookie(value: "synthetic")) { _ in
      jsonResponse(401, errorBody("unauthenticated"))
    }
    let account = harness.account()
    let recorded = Lock(0)
    await account.onRevocation { _ in recorded.with { $0 += 1 } }
    await account.restore()
    expectEqual(recorded.with { $0 }, 0)
    let taken = await account.takeRevocation()
    expectFalse(taken)
  }

  @Test func `no stored session reads as signed out, not expired`() async {
    let harness = Harness(endpoint: Self.hostA) { _ in jsonResponse(401, errorBody("unauthenticated")) }
    let account = harness.account()
    await account.restore()
    let state5 = await account.state
    expectEqual(state5, .signedOut)
  }

  @Test func `an unreachable Backend keeps the stored session for later`() async throws {
    let harness = Harness(endpoint: Self.hostA, cookieA: SessionCookie(value: "synthetic")) { _ in
      throw URLError(.notConnectedToInternet)
    }
    let account = harness.account()
    await account.restore()
    let state6 = await account.state
    expectEqual(state6, .signedOut)
    try expectEqual(harness.cookies["reader-a.example.invalid"]?.load(), SessionCookie(value: "synthetic"))
  }

  @Test func `sign in by link on an older Backend that signs in on the poll ends signed in`() async throws {
    let harness = Harness(endpoint: Self.hostA, handlerA: Self.login(poll: "login-approved"))
    let account = harness.account()
    await account.restore()
    try await account.signIn(email: "someone@example.invalid")
    guard case .signedIn = await account.state else { return failTest("expected signedIn") }
  }

  @Test(arguments: [("login-delivered", ReaderAccount.EndReason.approvalLost), ("login-expired", .linkExpired)])
  func `a link that does not sign in says why`(poll: String, reason: ReaderAccount.EndReason) async throws {
    let harness = Harness(endpoint: Self.hostA, handlerA: Self.login(poll: poll))
    let account = harness.account()
    await account.restore()
    try await account.signIn(email: "someone@example.invalid")
    let state7 = await account.state
    expectEqual(state7, .ended(reason))
  }

  @Test func `a refused origin is reported as denied access`() async throws {
    let harness = Harness(endpoint: Self.hostA) { request in
      request.url.path.hasSuffix("/login") ? jsonResponse(403, errorBody("origin_rejected")) : jsonResponse(401, errorBody("unauthenticated"))
    }
    let account = harness.account()
    await account.restore()
    try await account.signIn(email: "someone@example.invalid")
    let state8 = await account.state
    expectEqual(state8, .ended(.accessDenied("origin_rejected")))
  }

  @Test func `switching endpoint never sends the previous session to the new host`() async throws {
    let harness = Harness(
      endpoint: Self.hostA, cookieA: SessionCookie(value: "synthetic-a"),
      handlerA: Self.sessionOK, handlerB: { _ in jsonResponse(401, errorBody("unauthenticated")) }
    )
    let account = harness.account()
    await account.restore()
    try await account.configure(baseURL: Self.hostB)
    await account.refreshSession()
    expectEqual(harness.factoryHosts.with { $0 }, ["reader-a.example.invalid", "reader-b.example.invalid"])
    let state9 = await account.state
    expectEqual(state9, .signedOut)
    try expectNil(harness.cookies["reader-b.example.invalid"]?.load())
    try expectEqual(harness.cookies["reader-a.example.invalid"]?.load(), SessionCookie(value: "synthetic-a"))
    expectTrue(harness.requests("reader-b.example.invalid").allSatisfy { $0.url.host == "reader-b.example.invalid" })
  }

  @Test func `sign out tells the Backend and forgets the session`() async throws {
    let harness = Harness(endpoint: Self.hostA, cookieA: SessionCookie(value: "synthetic"), handlerA: Self.sessionOK)
    let account = harness.account()
    await account.restore()
    await account.signOut()
    let state10 = await account.state
    expectEqual(state10, .signedOut)
    try expectNil(harness.cookies["reader-a.example.invalid"]?.load())
    expectTrue(harness.requests("reader-a.example.invalid").contains { $0.method == .post && $0.url.path.hasSuffix("/logout") })
  }

  @Test func `removing the endpoint returns to standalone`() async throws {
    let harness = Harness(endpoint: Self.hostA, cookieA: SessionCookie(value: "synthetic"), handlerA: Self.sessionOK)
    let account = harness.account()
    await account.restore()
    try await account.removeEndpoint()
    let state11 = await account.state
    expectEqual(state11, .noEndpoint)
    try expectNil(harness.endpoints.load())
    try expectNil(harness.cookies["reader-a.example.invalid"]?.load())
    let client12 = await account.client
    expectNil(client12)
  }

  @Test func `cancelling the wait returns to signed out`() async {
    let harness = Harness(endpoint: Self.hostA, handlerA: Self.login(poll: "login-pending"))
    harness.backoff = SystemSleeper()
    let account = harness.account()
    await account.restore()
    let signIn = Task { try await account.signIn(email: "someone@example.invalid") }
    for _ in 0..<200 {
      if case .awaitingApproval = await account.state { break }
      await Task.yield()
    }
    signIn.cancel()
    _ = await signIn.result
    let state13 = await account.state
    expectEqual(state13, .signedOut)
  }
}
