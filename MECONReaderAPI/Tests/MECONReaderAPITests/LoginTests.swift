import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct LoginTests {
  private static let requestID = "lr_synthetic_0001_aaaaaaaaaaaa"

  /// Answers `POST /login` with the started fixture, each `GET /login/{id}` with the next
  /// scripted body in turn, and `GET /session` with a session.
  private func loginTransport(polls: [Data]) -> MockTransport {
    let remaining = Lock(polls)
    return MockTransport { request in
      let path = request.url.path
      if path.hasSuffix("/session") { return jsonResponse(sessionData()) }
      if request.method == .post, path.hasSuffix("/login") {
        return try jsonResponse(202, Contract.fixture("login-started"))
      }
      if path.contains("/login/") {
        let next = remaining.with { $0.isEmpty ? nil : $0.removeFirst() }
        guard let next else { return HTTPResponse(status: 500) }
        return jsonResponse(next)
      }
      return HTTPResponse(status: 500)
    }
  }

  @Test func `start login posts the address with Origin and no CSRF token`() async throws {
    let transport = loginTransport(polls: [])
    let started = try await makeClient(transport).startLogin(email: "  someone@example.invalid ")
    expectEqual(started.requestID, Self.requestID)
    expectEqual(started.pollAfterMs, 2000)
    let request = try unwrap(transport.requests.first)
    expectEqual(request.method, .post)
    expectEqual(request.url.absoluteString, "https://reader.example.invalid/api/reader/v1/login")
    expectEqual(request.header("Origin"), "https://reader.example.invalid")
    expectNil(request.header("X-CSRF-Token"))
    expectEqual(request.header("Content-Type"), "application/json")
    let body = try JSONSerialization.jsonObject(with: unwrap(request.body)) as? [String: String]
    expectEqual(body, ["email": "someone@example.invalid"])
  }

  @Test func `start login refuses an unusable address without a request`() async throws {
    let transport = loginTransport(polls: [])
    let client = makeClient(transport)
    for email in ["", "   ", "no-at-sign", String(repeating: "a", count: 250) + "@x.io"] {
      do { _ = try await client.startLogin(email: email); failTest("accepted \(email.prefix(20))") } catch {
        expectEqual(error as? ReaderAPIError, .invalidArgument("email must be an address of at most 254 characters"))
      }
    }
    expectTrue(transport.requests.isEmpty)
  }

  @Test func `an origin outside the allowlist surfaces as forbidden`() async throws {
    let transport = MockTransport { _ in jsonResponse(403, errorBody("origin_rejected")) }
    do { _ = try await makeClient(transport).startLogin(email: "someone@example.invalid"); failTest() } catch let ReaderAPIError.forbidden(body) {
      expectEqual(body?.code, "origin_rejected")
    }
  }

  @Test func `each poll fixture decodes`() async throws {
    let names = ["login-pending", "login-approved", "login-delivered", "login-expired"]
    let transport = try loginTransport(polls: names.map { try Contract.fixture($0) })
    let client = makeClient(transport)
    var states: [LoginState] = []
    for _ in names {
      try await states.append(client.pollLogin(requestID: Self.requestID))
    }
    expectEqual(states, [
      LoginState(state: .pending, pollAfterMs: 2000), LoginState(state: .approved),
      LoginState(state: .delivered), LoginState(state: .expired),
    ])
    let request = try unwrap(transport.requests.first)
    expectEqual(request.method, .get)
    expectEqual(request.url.absoluteString, "https://reader.example.invalid/api/reader/v1/login/\(Self.requestID)")
    expectNil(request.header("X-CSRF-Token"))
  }

  @Test func `a request id outside the contract bounds is refused without a request`() async throws {
    let transport = loginTransport(polls: [])
    let client = makeClient(transport)
    for id in [String(repeating: "r", count: 15), String(repeating: "r", count: 129)] {
      do { _ = try await client.pollLogin(requestID: id); failTest() } catch {
        expectEqual(error as? ReaderAPIError, .invalidArgument("request_id must be 16...128 characters"))
      }
    }
    expectTrue(transport.requests.isEmpty)
  }

  @Test func `waiting follows the asked intervals and reads the session on approval (draft 17 Backend)`() async throws {
    let transport = try loginTransport(polls: [
      Contract.fixture("login-pending"),
      jsonData(["state": "pending", "poll_after_ms": 3000]),
      Contract.fixture("login-approved"),
    ])
    let backoff = RecordingSleeper()
    let client = makeClient(transport, backoff: backoff)
    let started = try await client.startLogin(email: "someone@example.invalid")
    let outcome = try await client.waitForLogin(started)
    guard case .signedIn = outcome else { return failTest("expected signedIn, got \(outcome)") }
    expectEqual(backoff.durations, [.milliseconds(2000), .milliseconds(2000), .milliseconds(3000)])
    try expectTrue(unwrap(transport.requests.last).url.path.hasSuffix("/session"))
  }

  @Test func `an approval handed to an earlier poll is reported as lost`() async throws {
    let transport = try loginTransport(polls: [Contract.fixture("login-delivered")])
    let client = makeClient(transport, backoff: RecordingSleeper())
    let outcome = try await client.waitForLogin(LoginStarted(
      requestID: Self.requestID, pollAfterMs: 2000, expiresAt: Timestamp(Date())
    ))
    expectEqual(outcome, .approvalLost)
    expectFalse(transport.requests.contains { $0.url.path.hasSuffix("/session") })
  }

  @Test func `an expired request ends the wait`() async throws {
    let transport = try loginTransport(polls: [Contract.fixture("login-expired")])
    let outcome = try await makeClient(transport, backoff: RecordingSleeper()).waitForLogin(LoginStarted(
      requestID: Self.requestID, pollAfterMs: 2000, expiresAt: Timestamp(Date())
    ))
    expectEqual(outcome, .expired)
  }

  @Test func `intervals below the contract minimum are raised to 500 ms`() async throws {
    let transport = try loginTransport(polls: [
      jsonData(["state": "pending", "poll_after_ms": 10]),
      Contract.fixture("login-expired"),
    ])
    let backoff = RecordingSleeper()
    _ = try await makeClient(transport, backoff: backoff).waitForLogin(LoginStarted(
      requestID: Self.requestID, pollAfterMs: 100, expiresAt: Timestamp(Date())
    ))
    expectEqual(backoff.durations, [.milliseconds(500), .milliseconds(500)])
  }

  @Test func `an unknown login state fails decoding`() async throws {
    let transport = loginTransport(polls: [jsonData(["state": "granted"])])
    do { _ = try await makeClient(transport).pollLogin(requestID: Self.requestID); failTest() } catch {
      guard case .decoding? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
  }

  @Test func `an insecure base URL blocks login before any request`() async throws {
    let transport = loginTransport(polls: [])
    let client = try ReaderAPIClient(
      baseURL: unwrap(URL(string: "http://reader.example.invalid/api/reader/v1")), transport: transport
    )
    do { _ = try await client.startLogin(email: "someone@example.invalid"); failTest() } catch {
      guard case .insecureBaseURL? = error as? ReaderAPIError else { return failTest("wrong error \(error)") }
    }
    expectTrue(transport.requests.isEmpty)
  }
}
