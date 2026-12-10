import Foundation
@testable import MECONReaderAPI
import Testing
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Sign-in with the typed confirmation code (Reader API draft 19).
@Suite(.timeLimit(.minutes(1))) struct ConfirmLoginTests {
  static let requestID = "lr_synthetic_0001_aaaaaaaaaaaa"
  static let goodCode = "ABCD2345"
  static let hostA = URL(string: "https://reader-a.example.invalid/api/reader/v1")!
  static let hostB = URL(string: "https://reader-b.example.invalid/api/reader/v1")!

  private func codeBody(_ left: Int?, code: String = "code_rejected") -> Data {
    var object: [String: Any] = ["code": code, "message": "synthetic", "request_id": "req_synthetic_1", "retryable": false]
    if let left { object["attempts_left"] = left }
    return jsonData(object)
  }

  private func confirmTransport(_ answer: @escaping @Sendable (HTTPRequest) -> HTTPResponse) -> MockTransport {
    MockTransport { request in answer(request) }
  }

  // MARK: Request shape

  @Test func `confirm posts the normalised code pre-session with Origin and no CSRF token`() async throws {
    let transport = confirmTransport { _ in HTTPResponse(status: 204) }
    try await makeClient(transport).confirmLogin(requestID: Self.requestID, code: " abcd-2345\n")
    let request = try unwrap(transport.requests.first)
    expectEqual(transport.requests.count, 1)
    expectEqual(request.method, .post)
    expectEqual(request.url.absoluteString, "https://reader.example.invalid/api/reader/v1/login/\(Self.requestID)/confirm")
    expectEqual(request.header("Origin"), "https://reader.example.invalid")
    expectNil(request.header("X-CSRF-Token"))
    expectEqual(request.header("Content-Type"), "application/json")
    try expectEqual(String(decoding: unwrap(request.body), as: UTF8.self), #"{"code":"ABCD2345"}"#)
  }

  @Test(arguments: [
    ("abcd2345", "ABCD2345"), ("ab cd 23 45", "ABCD2345"), ("AB-CD-23-45", "ABCD2345"),
    ("\tabcd\u{00A0}2345 ", "ABCD2345"), ("jkmn pqrs", "JKMNPQRS"), ("tuvwxyz2", "TUVWXYZ2"),
  ])
  func `a typed code is normalised`(typed: String, expected: String) {
    expectEqual(ReaderAPIClient.normalizedConfirmationCode(typed), expected)
  }

  @Test(arguments: [
    "", "ABCD234", "ABCD23456", "ABCD2340", "ABCD2341", "ABCDI345", "ABCDL345", "ABCDO345",
    "ABCD234!", "ABCD2345Z9", "ÄBCD2345", "ABCD_345", "--------",
  ])
  func `a code outside the alphabet or length is refused without a request`(typed: String) async throws {
    expectNil(ReaderAPIClient.normalizedConfirmationCode(typed))
    let transport = confirmTransport { _ in HTTPResponse(status: 204) }
    do { try await makeClient(transport).confirmLogin(requestID: Self.requestID, code: typed); failTest("accepted") } catch {
      guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    expectTrue(transport.requests.isEmpty)
  }

  @Test func `every character of the alphabet is accepted and nothing else`() {
    let alphabet = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"
    expectEqual(ReaderAPIClient.confirmationCodeAlphabet, alphabet)
    expectEqual(alphabet.count, 31)
    for scalar in "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ" {
      let code = String(repeating: scalar, count: 8)
      expectEqual(ReaderAPIClient.normalizedConfirmationCode(code) != nil, alphabet.contains(scalar), "\(scalar)")
    }
  }

  @Test func `a request id outside the contract bounds is refused without a request`() async throws {
    let transport = confirmTransport { _ in HTTPResponse(status: 204) }
    for id in [String(repeating: "r", count: 15), String(repeating: "r", count: 129)] {
      do { try await makeClient(transport).confirmLogin(requestID: id, code: Self.goodCode); failTest() } catch {
        expectEqual(error as? ReaderAPIError, .invalidArgument("request_id must be 16...128 characters"))
      }
    }
    expectTrue(transport.requests.isEmpty)
  }

  @Test func `request ids of 16 and 128 characters are sent`() async throws {
    let transport = confirmTransport { _ in HTTPResponse(status: 204) }
    for count in [16, 128] {
      try await makeClient(transport).confirmLogin(requestID: String(repeating: "r", count: count), code: Self.goodCode)
    }
    expectEqual(transport.requests.count, 2)
  }

  @Test func `a request id is percent encoded into one path segment`() async throws {
    let transport = confirmTransport { _ in HTTPResponse(status: 204) }
    try await makeClient(transport).confirmLogin(requestID: "lr_synthetic/..%2f_0001 x", code: Self.goodCode)
    let url = try unwrap(transport.requests.first).url.absoluteString
    expectTrue(url.hasSuffix("/confirm"))
    expectFalse(url.contains("/../"))
    expectEqual(url.components(separatedBy: "/login/").count, 2)
    expectFalse(url.dropFirst("https://".count).contains("//"))
  }

  // MARK: Answers

  @Test func `204 signs in and returns`() async throws {
    let transport = confirmTransport { _ in HTTPResponse(status: 204) }
    try await makeClient(transport).confirmLogin(requestID: Self.requestID, code: Self.goodCode)
  }

  @Test func `a 200 where 204 is promised is not a sign-in`() async throws {
    let transport = confirmTransport { _ in HTTPResponse(status: 200, body: Data("{}".utf8)) }
    do { try await makeClient(transport).confirmLogin(requestID: Self.requestID, code: Self.goodCode); failTest() } catch {
      guard case .unexpectedStatus(200, _)? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
  }

  @Test func `409 not_approved is a conflict and is not retried`() async throws {
    let transport = confirmTransport { _ in jsonResponse(409, errorBody("not_approved")) }
    do { try await makeClient(transport).confirmLogin(requestID: Self.requestID, code: Self.goodCode); failTest() } catch let ReaderAPIError.conflict(body) {
      expectEqual(body?.code, "not_approved")
    }
    expectEqual(transport.requests.count, 1)
  }

  @Test(arguments: [4, 3, 2, 1, 0])
  func `422 code_rejected carries the attempts left`(left: Int) async throws {
    let transport = confirmTransport { [self] _ in jsonResponse(422, codeBody(left)) }
    do { try await makeClient(transport).confirmLogin(requestID: Self.requestID, code: Self.goodCode); failTest() } catch let ReaderAPIError.invalidRequest(body) {
      expectEqual(body?.code, "code_rejected")
      expectEqual(body?.attemptsLeft, left)
    }
    expectEqual(transport.requests.count, 1)
  }

  @Test func `422 invalid has no attempts left`() async throws {
    let transport = confirmTransport { [self] _ in jsonResponse(422, codeBody(nil, code: "invalid")) }
    do { try await makeClient(transport).confirmLogin(requestID: Self.requestID, code: Self.goodCode); failTest() } catch let ReaderAPIError.invalidRequest(body) {
      expectEqual(body?.code, "invalid")
      expectNil(body?.attemptsLeft)
    }
  }

  @Test func `404 is not found`() async throws {
    let transport = confirmTransport { _ in jsonResponse(404, errorBody("not_found")) }
    do { try await makeClient(transport).confirmLogin(requestID: Self.requestID, code: Self.goodCode); failTest() } catch {
      guard case .notFound? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
  }

  @Test func `429 is rate limited with Retry-After`() async throws {
    let transport = confirmTransport { _ in jsonResponse(429, errorBody("throttled", retryable: true), headers: ["retry-after": "17"]) }
    do { try await makeClient(transport).confirmLogin(requestID: Self.requestID, code: Self.goodCode); failTest() } catch let ReaderAPIError.rateLimited(after, body) {
      expectEqual(after, 17)
      expectEqual(body?.code, "throttled")
    }
    expectEqual(transport.requests.count, 1)
  }

  @Test func `403 origin and 503 map to their errors`() async throws {
    let forbidden = confirmTransport { _ in jsonResponse(403, errorBody("origin_rejected")) }
    do { try await makeClient(forbidden).confirmLogin(requestID: Self.requestID, code: Self.goodCode); failTest() } catch {
      guard case .forbidden? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    let down = confirmTransport { _ in jsonResponse(503, errorBody("unavailable", retryable: true)) }
    do { try await makeClient(down).confirmLogin(requestID: Self.requestID, code: Self.goodCode); failTest() } catch {
      guard case .server(503, _)? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
  }

  @Test func `the attempts left of an error body round-trips and is optional`() throws {
    let with = try JSONDecoder().decode(APIErrorBody.self, from: codeBody(2))
    expectEqual(with.attemptsLeft, 2)
    let without = try JSONDecoder().decode(APIErrorBody.self, from: errorBody("x"))
    expectNil(without.attemptsLeft)
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(with)) as? [String: Any]
    expectEqual(encoded?["attempts_left"] as? Int, 2)
  }

  // MARK: waitForLogin

  private func waitTransport(poll: String, sessionAnswer: @escaping @Sendable () -> HTTPResponse) -> MockTransport {
    MockTransport { request in
      if request.url.path.hasSuffix("/session") { return sessionAnswer() }
      return try jsonResponse(Contract.fixture(poll))
    }
  }

  private var started: LoginStarted {
    LoginStarted(requestID: Self.requestID, pollAfterMs: 2000, expiresAt: Timestamp(Date()))
  }

  @Test func `an approved poll without a session asks for the code`() async throws {
    let transport = waitTransport(poll: "login-approved") { jsonResponse(401, errorBody("unauthenticated")) }
    let outcome = try await makeClient(transport).waitForLogin(started)
    expectEqual(outcome, .codeRequired)
    expectFalse(transport.requests.contains { $0.url.path.hasSuffix("/confirm") }, "the client never invents a code")
  }

  @Test func `an approved poll that did sign in (draft 17 Backend) is still a sign-in`() async throws {
    let transport = waitTransport(poll: "login-approved") { jsonResponse(sessionData()) }
    guard case .signedIn = try await makeClient(transport).waitForLogin(started) else { return failTest("expected signedIn") }
  }

  @Test func `another failure reading the session after approval propagates`() async throws {
    let transport = waitTransport(poll: "login-approved") { jsonResponse(503, errorBody("unavailable", retryable: true)) }
    do { _ = try await makeClient(transport).waitForLogin(started); failTest() } catch {
      guard case .server(503, _)? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    let forbidden = waitTransport(poll: "login-approved") { jsonResponse(403, errorBody("forbidden")) }
    do { _ = try await makeClient(forbidden).waitForLogin(started); failTest() } catch {
      guard case .forbidden? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
  }

  // MARK: Account

  /// A Backend at draft 19: the poll approves without a cookie; the session exists only
  /// after the right code. `codes` counts the answers given to confirm.
  private final class World: @unchecked Sendable {
    struct State {
      var signedIn = false
      var wrong = 0
      var approved = true
      var confirms = 0
      var ended = false
    }

    let lock = Lock(State())
    let startFails = Lock(false)
    func handler() -> MockTransport.Handler {
      { [self] request in
        let path = request.url.path
        if path.hasSuffix("/session") {
          return lock.with { $0.signedIn } ? jsonResponse(sessionData()) : jsonResponse(401, errorBody("unauthenticated"))
        }
        if request.method == .post, path.hasSuffix("/login") {
          if startFails.with({ $0 }) { return jsonResponse(500, errorBody("boom")) }
          return try jsonResponse(202, Contract.fixture("login-started"))
        }
        if path.hasSuffix("/confirm") {
          let body = try JSONSerialization.jsonObject(with: unwrap(request.body)) as? [String: String]
          let code = body?["code"]
          return lock.with { state in
            state.confirms += 1
            if state.ended { return jsonResponse(404, errorBody("not_found")) }
            if !state.approved { return jsonResponse(409, errorBody("not_approved")) }
            if code == ConfirmLoginTests.goodCode { state.signedIn = true; return HTTPResponse(status: 204) }
            state.wrong += 1
            let left = 5 - state.wrong
            if left <= 0 { state.ended = true }
            return jsonResponse(422, jsonData([
              "code": "code_rejected", "message": "synthetic", "request_id": "req_synthetic_1",
              "retryable": false, "attempts_left": max(left, 0),
            ]))
          }
        }
        if path.contains("/login/") { return try jsonResponse(Contract.fixture("login-approved")) }
        return HTTPResponse(status: 500)
      }
    }
  }

  private func account(_ world: World) -> (ReaderAccount, InMemorySessionCookieStore, MockTransport) {
    let cookies = InMemorySessionCookieStore()
    let transport = MockTransport(handler: world.handler())
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: Self.hostA), cookieStores: { _ in cookies },
      makeClient: { url, _ in
        ReaderAPIClient(baseURL: url, transport: transport, eventTransport: transport,
                        sleeper: SystemSleeper(), backoffSleeper: InstantSleeper())
      }
    )
    return (account, cookies, transport)
  }

  private func awaiting() async throws -> (ReaderAccount, World, MockTransport) {
    let world = World()
    let (account, _, transport) = account(world)
    try await account.configure(baseURL: Self.hostA)
    try await account.signIn(email: "someone@example.invalid")
    guard case .awaitingCode(_, nil) = await account.state else {
      await failTest("expected awaitingCode, got \(account.state)")
      throw ReaderAPIError.invalidArgument("setup")
    }
    return (account, world, transport)
  }

  @Test func `sign in stops at awaiting the code and sends none`() async throws {
    let (account, world, transport) = try await awaiting()
    expectEqual(world.lock.with { $0.confirms }, 0)
    expectFalse(transport.requests.contains { $0.url.path.hasSuffix("/confirm") })
    guard case let .awaitingCode(expires, left) = await account.state else { return failTest() }
    expectNil(left)
    try expectEqual(expires, Timestamp.parse(Contract.fixtureObject("login-started")["expires_at"] as? String ?? ""))
  }

  @Test func `a code is never sent to another endpoint than the one the sign-in started on`() async throws {
    let (account, world, transport) = try await awaiting()
    try await account.configure(baseURL: Self.hostB)
    let before = transport.requests.count
    do { try await account.confirm(code: Self.goodCode); failTest("a pending request must not follow the endpoint") } catch {
      guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    expectEqual(transport.requests.count, before, "nothing is sent")
    expectEqual(world.lock.with { $0.confirms }, 0)
    expectFalse(transport.requests.contains { $0.url.path.hasSuffix("/confirm") })
    let state = await account.state
    expectEqual(state, .signedOut)
  }

  @Test func `the right code signs in`() async throws {
    let (account, _, transport) = try await awaiting()
    try await account.confirm(code: "abcd 2345")
    guard case .signedIn = await account.state else { return await failTest("expected signedIn, got \(account.state)") }
    let paths = transport.requests.map(\.url.path)
    let confirmAt = try unwrap(paths.lastIndex { $0.hasSuffix("/confirm") })
    expectTrue(paths[(confirmAt + 1)...].contains { $0.hasSuffix("/session") }, "the session is read after the 204")
    // Signed in: a second confirm has nothing to do and sends nothing.
    let before = transport.requests.count
    do { try await account.confirm(code: Self.goodCode); failTest() } catch {
      guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    expectEqual(transport.requests.count, before)
  }

  @Test func `the state is signed in only once the session was read after the 204`() async throws {
    let world = World()
    let cookies = InMemorySessionCookieStore()
    let inner = world.handler()
    let sessionDown = Lock(false)
    let transport = MockTransport { request in
      if request.url.path.hasSuffix("/session"), sessionDown.with({ $0 }) { return jsonResponse(503, errorBody("unavailable", retryable: true)) }
      return try await inner(request)
    }
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: Self.hostA), cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: transport, eventTransport: transport, backoffSleeper: InstantSleeper()) }
    )
    try await account.configure(baseURL: Self.hostA)
    try await account.signIn(email: "someone@example.invalid")
    sessionDown.with { $0 = true }
    try await account.confirm(code: Self.goodCode)
    let state = await account.state
    expectEqual(state, .signedOut, "the 204 alone is not a session")
  }

  @Test func `a wrong code keeps waiting and shows the attempts left`() async throws {
    let (account, _, _) = try await awaiting()
    for expected in [4, 3, 2, 1] {
      do { try await account.confirm(code: "ZZZZ2222"); failTest() } catch let ReaderAPIError.invalidRequest(body) {
        expectEqual(body?.code, "code_rejected")
      }
      guard case let .awaitingCode(_, left) = await account.state else { return failTest("left the code step") }
      expectEqual(left, expected)
    }
    // The right code still works after wrong ones.
    try await account.confirm(code: Self.goodCode)
    guard case .signedIn = await account.state else { return failTest("expected signedIn") }
  }

  @Test func `the fifth wrong code ends the sign-in and forgets the request`() async throws {
    let (account, world, transport) = try await awaiting()
    for _ in 0..<5 {
      do { try await account.confirm(code: "ZZZZ2222"); failTest() } catch ReaderAPIError.invalidRequest {}
    }
    let ended = await account.state
    expectEqual(ended, .ended(.codeAttemptsExhausted))
    // Nothing more is sent, not even the right code.
    let before = transport.requests.count
    do { try await account.confirm(code: Self.goodCode); failTest() } catch {
      guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    expectEqual(transport.requests.count, before)
    expectEqual(world.lock.with { $0.confirms }, 5)
    expectFalse(world.lock.with { $0.signedIn })
  }

  @Test func `a request that ended answers 404 and ends the sign-in as expired`() async throws {
    let (account, world, _) = try await awaiting()
    world.lock.with { $0.ended = true }
    do { try await account.confirm(code: Self.goodCode); failTest() } catch {
      guard case .notFound? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    let expired = await account.state
    expectEqual(expired, .ended(.linkExpired))
    do { try await account.confirm(code: Self.goodCode); failTest() } catch {
      guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
  }

  @Test func `only a rejected code counts: a 422 invalid leaves the state even with attempts_left`() async throws {
    let world = World()
    let cookies = InMemorySessionCookieStore()
    let inner = world.handler()
    let transport = MockTransport { [self] request in
      if request.url.path.hasSuffix("/confirm") { return jsonResponse(422, codeBody(0, code: "invalid")) }
      return try await inner(request)
    }
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: Self.hostA), cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: transport, eventTransport: transport, backoffSleeper: InstantSleeper()) }
    )
    try await account.configure(baseURL: Self.hostA)
    try await account.signIn(email: "someone@example.invalid")
    do { try await account.confirm(code: Self.goodCode); failTest() } catch ReaderAPIError.invalidRequest {}
    guard case .awaitingCode(_, nil) = await account.state else { return failTest("state changed") }
  }

  @Test func `not approved yet leaves the state and the request`() async throws {
    let (account, world, _) = try await awaiting()
    world.lock.with { $0.approved = false }
    do { try await account.confirm(code: Self.goodCode); failTest() } catch {
      guard case .conflict? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    guard case .awaitingCode(_, nil) = await account.state else { return failTest("state changed") }
    world.lock.with { $0.approved = true }
    try await account.confirm(code: Self.goodCode)
    guard case .signedIn = await account.state else { return failTest("expected signedIn") }
  }

  @Test func `throttling leaves the state and the attempts as they were`() async throws {
    let world = World()
    let cookies = InMemorySessionCookieStore()
    let throttle = Lock(false)
    let inner = world.handler()
    let transport = MockTransport { request in
      if request.url.path.hasSuffix("/confirm"), throttle.with({ $0 }) {
        return jsonResponse(429, errorBody("throttled", retryable: true), headers: ["retry-after": "5"])
      }
      return try await inner(request)
    }
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: Self.hostA), cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: transport, eventTransport: transport, backoffSleeper: InstantSleeper()) }
    )
    try await account.configure(baseURL: Self.hostA)
    try await account.signIn(email: "someone@example.invalid")
    do { try await account.confirm(code: "ZZZZ2222"); failTest() } catch ReaderAPIError.invalidRequest {}
    throttle.with { $0 = true }
    do { try await account.confirm(code: Self.goodCode); failTest() } catch let ReaderAPIError.rateLimited(after, _) {
      expectEqual(after, 5)
    }
    guard case let .awaitingCode(_, left) = await account.state else { return failTest("left the code step") }
    expectEqual(left, 4)
    throttle.with { $0 = false }
    try await account.confirm(code: Self.goodCode)
    guard case .signedIn = await account.state else { return failTest("expected signedIn") }
  }

  @Test func `a malformed code is refused locally and counts nothing`() async throws {
    let (account, world, transport) = try await awaiting()
    let before = transport.requests.count
    for bad in ["", "short", "ABCD2340", "ABCD23456"] {
      do { try await account.confirm(code: bad); failTest() } catch {
        guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
      }
    }
    expectEqual(transport.requests.count, before)
    expectEqual(world.lock.with { $0.wrong }, 0)
    guard case .awaitingCode(_, nil) = await account.state else { return failTest("state changed") }
  }

  @Test func `confirm outside the code step throws and sends nothing`() async throws {
    let world = World()
    let (account, _, transport) = account(world)
    do { try await account.confirm(code: Self.goodCode); failTest() } catch {
      guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    try await account.configure(baseURL: Self.hostA)
    do { try await account.confirm(code: Self.goodCode); failTest() } catch {
      guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    expectTrue(transport.requests.isEmpty)
  }

  @Test func `sign out, a new sign-in and removing the endpoint forget the pending request`() async throws {
    // Sign out.
    var (account, _, transport) = try await awaiting()
    await account.signOut()
    var before = transport.requests.count
    do { try await account.confirm(code: Self.goodCode); failTest() } catch {
      guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    expectEqual(transport.requests.count, before)

    // A new sign-in that fails to start: the earlier request is gone as well.
    let world = World()
    let made = self.account(world)
    (account, transport) = (made.0, made.2)
    try await account.configure(baseURL: Self.hostA)
    try await account.signIn(email: "someone@example.invalid")
    world.startFails.with { $0 = true }
    _ = try? await account.signIn(email: "someone@example.invalid")
    before = transport.requests.count
    do { try await account.confirm(code: Self.goodCode); failTest() } catch {
      guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    expectEqual(transport.requests.count, before)

    // Removing the endpoint.
    world.startFails.with { $0 = false }
    try await account.signIn(email: "someone@example.invalid")
    try await account.removeEndpoint()
    before = transport.requests.count
    try await account.configure(baseURL: Self.hostA)
    do { try await account.confirm(code: Self.goodCode); failTest() } catch {
      guard case .invalidArgument? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    expectEqual(transport.requests.count, before)
  }

  @Test func `a second sign-in replaces the pending request`() async throws {
    let world = World()
    let (account, _, transport) = account(world)
    try await account.configure(baseURL: Self.hostA)
    try await account.signIn(email: "someone@example.invalid")
    try await account.signIn(email: "someone@example.invalid")
    let ids = transport.requests.filter { $0.method == .get && $0.url.path.contains("/login/") }.count
    expectEqual(ids, 2)
    try await account.confirm(code: Self.goodCode)
    guard case .signedIn = await account.state else { return failTest("expected signedIn") }
  }

  @Test func `an older Backend that signs in on the poll needs no code`() async throws {
    let harnessWorld = World()
    harnessWorld.lock.with { $0.signedIn = true }
    let (account, _, _) = account(harnessWorld)
    try await account.configure(baseURL: Self.hostA)
    try await account.signIn(email: "someone@example.invalid")
    guard case .signedIn = await account.state else { return await failTest("expected signedIn, got \(account.state)") }
  }
}

/// Answers the sign-in endpoints itself and plays the loading system's part against the
/// session's own cookie jar, so the cookie can be seen arriving only on the 204.
final class LoginCookieProtocol: URLProtocol, @unchecked Sendable {
  static let jar = Lock<HTTPCookieStorage?>(nil)
  static let value = "synthetic-login-cookie"
  static let code = "ABCD2345"

  override static func canInit(with request: URLRequest) -> Bool {
    true
  }

  override static func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func stopLoading() {}

  override func startLoading() {
    let url = request.url!
    var status = 200
    var headers = ["Content-Type": "application/json"]
    var body = Data()
    if url.path.hasSuffix("/confirm") {
      let sent = (request.httpBodyStream.map { stream -> Data in
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        while stream.hasBytesAvailable {
          let count = stream.read(&buffer, maxLength: buffer.count)
          if count <= 0 { break }
          data.append(buffer, count: count)
        }
        return data
      }) ?? request.httpBody ?? Data()
      let object = (try? JSONSerialization.jsonObject(with: sent)) as? [String: String]
      if object?["code"] == Self.code {
        status = 204
        headers["Set-Cookie"] = "\(SessionCookie.name)=\(Self.value); Path=/; Secure; HttpOnly; SameSite=Strict"
        Self.jar.with { $0 }?.setCookies(
          HTTPCookie.cookies(withResponseHeaderFields: headers, for: url), for: url, mainDocumentURL: nil
        )
      } else {
        status = 422
        body = jsonData(["code": "code_rejected", "message": "synthetic", "request_id": "r", "retryable": false, "attempts_left": 4])
      }
    } else if url.path.contains("/login/") {
      body = (try? Contract.fixture("login-approved")) ?? Data()
    }
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
    client?.urlProtocolDidFinishLoading(self)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct LoginCookieCaptureTests {
  @Test func `the session cookie is stored from the 204 only`() async throws {
    let configuration = URLSessionTransport.makeConfiguration()
    configuration.protocolClasses = [LoginCookieProtocol.self]
    LoginCookieProtocol.jar.with { $0 = configuration.httpCookieStorage }
    let store = InMemorySessionCookieStore()
    let transport = URLSessionTransport(cookieStore: store, session: URLSession(configuration: configuration))
    let api = ReaderAPIClient(baseURL: baseURL, transport: transport)
    let id = "lr_synthetic_0001_aaaaaaaaaaaa"

    // An approved poll carries no cookie (draft 19).
    let polled = try await api.pollLogin(requestID: id)
    expectEqual(polled.state, .approved)
    try expectNil(store.load())

    // A wrong code carries none either.
    do { try await api.confirmLogin(requestID: id, code: "ZZZZ2222"); failTest() } catch ReaderAPIError.invalidRequest {}
    try expectNil(store.load())

    // The right code does.
    try await api.confirmLogin(requestID: id, code: "abcd-2345")
    try expectEqual(store.load()?.value, LoginCookieProtocol.value)
    expectFalse((HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == SessionCookie.name })
  }
}
