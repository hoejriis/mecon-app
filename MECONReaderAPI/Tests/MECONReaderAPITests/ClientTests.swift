import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct ClientTests {
  /// Routes by path suffix; unmatched paths answer 500.
  private func router(_ routes: [String: @Sendable (HTTPRequest) -> HTTPResponse]) -> MockTransport.Handler {
    { request in
      let path = request.url.path
      for (suffix, handler) in routes where path.hasSuffix(suffix) {
        return handler(request)
      }
      return HTTPResponse(status: 500)
    }
  }

  // MARK: Requests

  @Test func `health is public and builds the URL under the base`() async throws {
    let transport = MockTransport { _ in try jsonResponse(Contract.fixture("health")) }
    let health = try await makeClient(transport).health()
    expectEqual(health.status, .ok)
    let request = try unwrap(transport.requests.first)
    expectEqual(request.url.absoluteString, "https://reader.example.invalid/api/reader/v1/health")
    expectEqual(request.method, .get)
    expectNil(request.header("X-CSRF-Token"))
    expectEqual(request.header("Accept"), "application/json")
  }

  @Test func `paging query and path encoding`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData()) },
      "/messages": { _ in jsonResponse(jsonData(["items": [], "next_cursor": NSNull(), "as_of": "2030-01-01T00:00:00Z"] as [String: Any])) },
    ]))
    let client = makeClient(transport)
    _ = try await client.messages(conversationID: "conv/with space+plus", cursor: "a+b/c=", limit: 25)
    let url = try unwrap(transport.requests.last).url.absoluteString
    expectEqual(url, "https://reader.example.invalid/api/reader/v1/conversations/conv%2Fwith%20space%2Bplus/messages?cursor=a%2Bb%2Fc%3D&limit=25")
  }

  @Test func `arguments outside the contract bounds are refused without A request`() async throws {
    let transport = MockTransport { _ in HTTPResponse(status: 500) }
    let client = makeClient(transport)
    for limit in [0, 201, -1] {
      do { _ = try await client.conversations(limit: limit); failTest() } catch { expectEqual(error as? ReaderAPIError, .invalidArgument("limit must be 1...200")) }
    }
    do { _ = try await client.devices(cursor: String(repeating: "c", count: 513)); failTest() } catch { expectEqual(error as? ReaderAPIError, .invalidArgument("cursor longer than 512")) }
    expectTrue(transport.requests.isEmpty)
  }

  @Test func `reads decode typed values`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData()) },
      "/devices": { _ in jsonResponse((try? Contract.fixture("devices-one")) ?? Data()) },
      "/conversations": { _ in jsonResponse((try? Contract.fixture("conversations-merged-pair")) ?? Data()) },
      "/conv_demo_0001": { _ in jsonResponse((try? Contract.fixture("conversation-one")) ?? Data()) },
    ]))
    let client = makeClient(transport)
    let devices = try await client.devices()
    expectEqual(devices.items.count, 1)
    let list = try await client.conversations(limit: 10)
    expectEqual(list.items.first?.unreadCount, 2)
    let one = try await client.conversation(id: "conv_demo_0001")
    expectEqual(one.id, "conv_demo_0001")
    // The session is read once and reused for every capability check.
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/session") }.count, 1)
  }

  // MARK: Response validation

  @Test func `invalid bodies are decoding errors not crashes`() async throws {
    for body in [Data("not json".utf8), Data("{}".utf8), Data("[]".utf8), Data()] {
      let transport = MockTransport { _ in jsonResponse(body) }
      do { _ = try await makeClient(transport).health(); failTest("accepted \(body)") } catch let ReaderAPIError.decoding(message) { expectFalse(message.isEmpty) }
    }
  }

  @Test func `a fixture with A required field removed fails through the client`() async throws {
    var object = try Contract.fixtureObject("session-device-user"); object["csrf_token"] = nil
    let body = jsonData(object)
    let transport = MockTransport { _ in jsonResponse(body) }
    do { _ = try await makeClient(transport).session(); failTest() } catch let ReaderAPIError.decoding(message) { expectTrue(message.contains("csrf_token"), message) }
  }

  // MARK: Errors

  @Test func `status mapping`() async throws {
    let body = errorBody("synthetic_code", retryable: true)
    let cases: [(Int, ReaderAPIError)] = try [
      (401, .unauthenticated(JSONDecoder().decode(APIErrorBody.self, from: body))),
      (403, .forbidden(JSONDecoder().decode(APIErrorBody.self, from: body))),
      (404, .notFound(JSONDecoder().decode(APIErrorBody.self, from: body))),
      (410, .gone(JSONDecoder().decode(APIErrorBody.self, from: body))),
      (422, .invalidRequest(JSONDecoder().decode(APIErrorBody.self, from: body))),
      (500, .server(status: 500, JSONDecoder().decode(APIErrorBody.self, from: body))),
      (503, .server(status: 503, JSONDecoder().decode(APIErrorBody.self, from: body))),
      (418, .unexpectedStatus(418, JSONDecoder().decode(APIErrorBody.self, from: body))),
      (301, .unexpectedStatus(301, JSONDecoder().decode(APIErrorBody.self, from: body))),
    ]
    for (status, expected) in cases {
      let transport = MockTransport { _ in jsonResponse(status, body) }
      do { _ = try await makeClient(transport).health(); failTest("status \(status)") } catch { expectEqual(error as? ReaderAPIError, expected, "status \(status)") }
    }
  }

  @Test func `error status with an unreadable body still maps`() async throws {
    let transport = MockTransport { _ in jsonResponse(502, Data("<html>bad gateway</html>".utf8)) }
    do { _ = try await makeClient(transport).health(); failTest() } catch { expectEqual(error as? ReaderAPIError, .server(status: 502, nil)) }
  }

  @Test func `rate limit carries retry after`() async throws {
    let transport = MockTransport { _ in jsonResponse(429, errorBody("throttled", retryable: true), headers: ["Retry-After": "7"]) }
    do { _ = try await makeClient(transport).health(); failTest() } catch let ReaderAPIError.rateLimited(retryAfter, body) {
      expectEqual(retryAfter, 7); expectEqual(body?.code, "throttled")
    }
    // An HTTP-date is not the contract's integer form: no delay is read from it.
    let dated = MockTransport { _ in jsonResponse(429, errorBody("throttled"), headers: ["Retry-After": "Wed, 21 Oct 2030 07:28:00 GMT"]) }
    do { _ = try await makeClient(dated).health(); failTest() } catch let ReaderAPIError.rateLimited(retryAfter, _) { expectNil(retryAfter) }
  }

  @Test func retryability() {
    expectTrue(ReaderAPIError.timeout.isRetryable)
    expectTrue(ReaderAPIError.server(status: 503, nil).isRetryable)
    expectFalse(ReaderAPIError.server(status: 503, APIErrorBody(code: "lease_signing_unavailable", message: "", requestID: "", retryable: false)).isRetryable)
    expectFalse(ReaderAPIError.unauthenticated(nil).isRetryable)
  }

  @Test func `transport failures are typed`() async throws {
    let offline = MockTransport { _ in throw URLError(.notConnectedToInternet) }
    do { _ = try await makeClient(offline).health(); failTest() } catch { guard case .transport = error as? ReaderAPIError else { return failTest("\(error)") } }
    let urlTimeout = MockTransport { _ in throw URLError(.timedOut) }
    do { _ = try await makeClient(urlTimeout).health(); failTest() } catch { expectEqual(error as? ReaderAPIError, .timeout) }
    let other = MockTransport { _ in throw NSError(domain: "synthetic", code: 1) }
    do { _ = try await makeClient(other).health(); failTest() } catch { guard case .transport = error as? ReaderAPIError else { return failTest("\(error)") } }
  }

  // MARK: Timeout and cancellation

  @Test func `request timeout is bounded and typed`() async throws {
    let hanging = MockTransport { _ in try await Task.sleep(for: .seconds(3600)); return HTTPResponse(status: 200) }
    let client = makeClient(hanging, timeout: .seconds(5), sleeper: InstantSleeper())
    do { _ = try await client.health(); failTest() } catch { expectEqual(error as? ReaderAPIError, .timeout) }
    expectEqual(hanging.requests.first?.timeout, .seconds(5))
  }

  @Test func `timeout does not fire when the transport answers`() async throws {
    let transport = MockTransport { _ in try jsonResponse(Contract.fixture("health")) }
    let health = try await makeClient(transport, timeout: .seconds(5)).health()
    expectEqual(health.status, .ok)
  }

  @Test func `cancellation throws promptly`() async {
    let started = Lock(false)
    let hanging = MockTransport { _ in
      started.with { $0 = true }
      try await Task.sleep(for: .seconds(3600))
      return HTTPResponse(status: 200)
    }
    let client = makeClient(hanging)
    let task = Task { try await client.health() }
    await waitUntil { started.with { $0 } }
    task.cancel()
    switch await task.result {
    case let .failure(error): expectTrue(error is CancellationError, "\(error)")
    case .success: failTest("completed")
    }
  }

  @Test func `already cancelled task makes no request`() async {
    let transport = MockTransport { _ in try jsonResponse(Contract.fixture("health")) }
    let client = makeClient(transport)
    let task = Task { () -> Health in
      withUnsafeCurrentTask { $0?.cancel() }
      return try await client.health()
    }
    switch await task.result {
    case let .failure(error): expectTrue(error is CancellationError)
    case .success: failTest()
    }
    expectTrue(transport.requests.isEmpty)
  }

  // MARK: Capabilities and unsupported operations

  @Test func `unsupported operation makes no network call beyond the session read`() async throws {
    let transport = MockTransport(handler: router(["/session": { _ in jsonResponse((try? Contract.fixture("session-device-user")) ?? Data()) }]))
    let client = makeClient(transport) // fixture: messaging, events unavailable
    for call in [
      { _ = try await client.conversations() }, { _ = try await client.identities() },
      { _ = try await client.conversation(id: "c") }, { _ = try await client.messages(conversationID: "c") },
      { try await client.markConversationRead(conversationID: "c", upTo: "m") },
    ] as [@Sendable () async throws -> Void] {
      do { try await call(); failTest() } catch let ReaderAPIError.unsupportedOperation(message) { expectTrue(message.contains("messaging"), message) }
    }
    expectEqual(transport.requests.map(\.url.path), ["/api/reader/v1/session"])
    let capabilities = try await client.capabilities()
    expectTrue(capabilities.isAvailable(.devices))
    expectFalse(capabilities.isAvailable(.messaging))
  }

  @Test func `forbidden and absent capabilities`() async throws {
    let transport = MockTransport(handler: router(["/session": { _ in jsonResponse(sessionData(messaging: "forbidden", devices: "available")) }]))
    let client = makeClient(transport)
    do { _ = try await client.identities(); failTest() } catch let ReaderAPIError.unsupportedOperation(message) { expectTrue(message.contains("forbidden"), message) }
    let capabilities = try await client.capabilities()
    expectEqual(capabilities.state(.webPush), .unavailable) // absent member reads as unavailable
    expectEqual(capabilities.state(.messaging), .forbidden)
  }

  @Test func `available capability allows the call`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData(extra: ["send_extensions": "available"])) },
      "/identities": { _ in jsonResponse(jsonData(["items": [], "next_cursor": NSNull(), "as_of": "2030-01-01T00:00:00Z"] as [String: Any])) },
    ]))
    let client = makeClient(transport)
    let page = try await client.identities()
    expectEqual(page.items.count, 0)
    let capabilities = try await client.capabilities(refresh: true)
    expectTrue(capabilities.isAvailable(.sendExtensions))
    expectEqual(capabilities.minorVersion, 0)
  }

  // MARK: Authentication failure

  @Test func `authentication failure on the session and recovery`() async throws {
    let signedIn = Lock(false)
    let transport = MockTransport(handler: router([
      "/session": { _ in signedIn.with { $0 } ? jsonResponse(sessionData()) : jsonResponse(401, errorBody("unauthenticated")) },
      "/devices": { _ in jsonResponse(401, errorBody("unauthenticated")) },
    ]))
    let client = makeClient(transport)
    do { _ = try await client.devices(); failTest() } catch let ReaderAPIError.unauthenticated(body) { expectEqual(body?.code, "unauthenticated") }
    do { _ = try await client.capabilities(); failTest() } catch { expectEqual((error as? ReaderAPIError), .unauthenticated(APIErrorBody(code: "unauthenticated", message: "synthetic", requestID: "req_synthetic_1", retryable: false))) }
    signedIn.with { $0 = true }
    let capabilities = try await client.capabilities()
    expectTrue(capabilities.isAvailable(.messaging))
  }

  @Test func `a 401 after sign in forgets the cached session`() async throws {
    let revoked = Lock(false)
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData()) },
      "/conversations": { _ in revoked.with { $0 } ? jsonResponse(401, errorBody("unauthenticated")) : jsonResponse(jsonData(["items": [], "next_cursor": NSNull(), "as_of": "2030-01-01T00:00:00Z"] as [String: Any])) },
    ]))
    let client = makeClient(transport)
    _ = try await client.conversations()
    revoked.with { $0 = true }
    do { _ = try await client.conversations(); failTest() } catch { expectTrue(error is ReaderAPIError) }
    _ = try? await client.conversations()
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/session") }.count, 2, "a fresh session read after the 401")
  }

  // MARK: Writes and CSRF

  @Test func `mark read sends CSRF token origin and body`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData(csrf: "csrf_synthetic_AAAAAAAAAAAAAAAA")) },
      "/read": { _ in HTTPResponse(status: 204) },
    ]))
    try await makeClient(transport).markConversationRead(conversationID: "conv_1", upTo: "msg_9")
    let write = try unwrap(transport.requests.last)
    expectEqual(write.method, .post)
    expectEqual(write.url.path, "/api/reader/v1/conversations/conv_1/read")
    expectEqual(write.header("X-CSRF-Token"), "csrf_synthetic_AAAAAAAAAAAAAAAA")
    expectEqual(write.header("Origin"), "https://reader.example.invalid")
    expectEqual(write.header("Content-Type"), "application/json")
    try expectEqual(JSONSerialization.jsonObject(with: unwrap(write.body)) as? [String: String], ["up_to": "msg_9"])
  }

  @Test func `reads carry no CSRF token or origin`() async throws {
    let transport = MockTransport(handler: router(["/session": { _ in jsonResponse(sessionData()) }, "/devices": { _ in jsonResponse((try? Contract.fixture("devices-empty")) ?? Data()) }]))
    _ = try await makeClient(transport).devices()
    for request in transport.requests {
      expectNil(request.header("X-CSRF-Token")); expectNil(request.header("Origin"))
    }
  }

  @Test func `CSRF failure refetches the token once and retries`() async throws {
    let tokens = Lock(["csrf_synthetic_OLD_OLD_OLD_", "csrf_synthetic_NEW_NEW_NEW_"])
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData(csrf: tokens.with { $0.removeFirst() })) },
      "/read": { request in
        request.header("X-CSRF-Token") == "csrf_synthetic_NEW_NEW_NEW_" ? HTTPResponse(status: 204) : jsonResponse(403, errorBody("csrf_failed"))
      },
    ]))
    try await makeClient(transport).markConversationRead(conversationID: "c", upTo: "m")
    expectEqual(transport.requests.compactMap { $0.header("X-CSRF-Token") }, ["csrf_synthetic_OLD_OLD_OLD_", "csrf_synthetic_NEW_NEW_NEW_"])
  }

  @Test func `repeated CSRF failure surfaces as forbidden`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData()) },
      "/read": { _ in jsonResponse(403, errorBody("csrf_failed")) },
    ]))
    do { try await makeClient(transport).markConversationRead(conversationID: "c", upTo: "m"); failTest() } catch let ReaderAPIError.forbidden(body) { expectEqual(body?.code, "csrf_failed") }
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/read") }.count, 2)
  }

  @Test func `origin rejection is not retried`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData()) },
      "/read": { _ in jsonResponse(403, errorBody("origin_rejected")) },
    ]))
    do { try await makeClient(transport).markConversationRead(conversationID: "c", upTo: "m"); failTest() } catch let ReaderAPIError.forbidden(body) { expectEqual(body?.code, "origin_rejected") }
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/read") }.count, 1)
  }

  @Test func `logout clears the session`() async throws {
    let transport = MockTransport(handler: router(["/session": { _ in jsonResponse(sessionData()) }, "/logout": { _ in HTTPResponse(status: 204) }]))
    let client = makeClient(transport)
    try await client.logout()
    expectEqual(transport.requests.last?.url.path, "/api/reader/v1/logout")
    try await client.logout() // needs a fresh token, so it reads the session again
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/session") }.count, 2)
  }

  @Test func `custom origin is used on writes`() async throws {
    let transport = MockTransport(handler: router(["/session": { _ in jsonResponse(sessionData()) }, "/logout": { _ in HTTPResponse(status: 204) }]))
    let client = ReaderAPIClient(baseURL: baseURL, transport: transport, eventTransport: transport, origin: "https://app.example.invalid")
    try await client.logout()
    expectEqual(transport.requests.last?.header("Origin"), "https://app.example.invalid")
  }
}
