import Foundation
@testable import MECONReaderAPI
import Testing

// Native push tokens (Reader API draft 28): `PUT` and `DELETE /push/native`, the
// `push_native` capability, the token's hex form and the push payload's conversation id.
// TODO(#75): read from the vendored contract once draft.28 is pinned
// (cases `nativepush-01`...`nativepush-19`; these fixtures are written by hand from them).
@Suite(.timeLimit(.minutes(1))) struct NativePushTests {
  private static let csrf = "csrf_synthetic_0123456789abcdef"
  private static let token = String(repeating: "a1b2c3d4", count: 8)
  private static let appID = "com.example.reader"
  private static let registration: [String: String] = [
    "platform": "apns", "app_id": appID, "environment": "production", "registered_at": "2030-01-01T00:00:00Z",
  ]

  private func request(token: String = NativePushTests.token, environment: NativePushEnvironment = .production)
    -> NativePushRequest {
    NativePushRequest(token: token, appID: Self.appID, environment: environment)
  }

  /// `GET /session` with the given `push_native` state (nil leaves the member out), and the
  /// push route answering `answer`.
  private func transport(push: String? = "available", answer: @escaping @Sendable (HTTPRequest) -> HTTPResponse)
    -> MockTransport {
    MockTransport(handler: { req in
      if req.url.path.hasSuffix("/session") {
        return jsonResponse(sessionData(extra: push.map { ["push_native": $0] } ?? [:]))
      }
      return answer(req)
    })
  }

  private func pushRequests(_ t: MockTransport) -> [HTTPRequest] {
    t.requests.filter { $0.url.path.hasSuffix("/push/native") }
  }

  private func bodyObject(_ req: HTTPRequest) throws -> [String: Any] {
    try unwrap(JSONSerialization.jsonObject(with: unwrap(req.body)) as? [String: Any])
  }

  // MARK: register

  @Test func `registering sends PUT with the exact body, CSRF and Origin`() async throws {
    let t = transport { _ in jsonResponse(201, jsonData(Self.registration)) }
    let result = try await makeClient(t).registerNativePush(request())
    expectTrue(result.created)
    expectEqual(result.registration.appID, Self.appID)
    expectEqual(result.registration.environment, .production)
    let put = try unwrap(pushRequests(t).first)
    expectEqual(put.method, .put)
    expectEqual(put.url.path, "/api/reader/v1/push/native")
    expectEqual(put.header("X-CSRF-Token"), Self.csrf)
    expectNotNil(put.header("Origin"))
    expectEqual(put.header("Content-Type"), "application/json")
    try expectEqual(String(decoding: unwrap(put.body), as: UTF8.self),
                    "{\"app_id\":\"com.example.reader\",\"environment\":\"production\",\"platform\":\"apns\",\"token\":\"\(Self.token)\"}")
  }

  @Test func `a repeat answers 200 and is not created`() async throws {
    let t = transport { _ in jsonResponse(200, jsonData(Self.registration)) }
    let result = try await makeClient(t).registerNativePush(request())
    expectFalse(result.created)
  }

  @Test func `the sandbox environment is sent as sandbox`() async throws {
    let t = transport { _ in jsonResponse(201, jsonData(Self.registration.merging(["environment": "sandbox"]) { $1 })) }
    _ = try await makeClient(t).registerNativePush(request(environment: .sandbox))
    try expectEqual(bodyObject(unwrap(pushRequests(t).first))["environment"] as? String, "sandbox")
  }

  @Test func `a token held by another user is a conflict`() async throws {
    let t = transport { _ in jsonResponse(409, errorBody("conflict")) }
    do {
      _ = try await makeClient(t).registerNativePush(request())
      Issue.record("expected a conflict")
    } catch let ReaderAPIError.conflict(body) {
      expectEqual(body?.code, "conflict")
    }
  }

  @Test func `the closed list of 422 codes maps to refusals`() async throws {
    for (code, refusal) in [("invalid_token_shape", NativePushRefusal.invalidTokenShape),
                            ("unsupported_platform", .unsupportedPlatform), ("invalid", .invalid)] {
      let t = transport { _ in jsonResponse(422, errorBody(code)) }
      do {
        _ = try await makeClient(t).registerNativePush(request(token: "not-a-token"))
        Issue.record("expected a 422 for \(code)")
      } catch let error as ReaderAPIError {
        guard case .invalidRequest = error else { Issue.record("wrong error \(error)"); continue }
        expectEqual(error.nativePushRefusal, refusal)
        expectFalse(error.isRetryable)
      }
    }
    expectNil(ReaderAPIError.invalidRequest(nil).nativePushRefusal)
    expectNil(ReaderAPIError.conflict(nil).nativePushRefusal)
  }

  @Test func `a 403 csrf failure re-reads the session and retries once`() async throws {
    let calls = Lock(0)
    let t = transport { _ in
      let n = calls.with { $0 += 1; return $0 }
      return n == 1 ? jsonResponse(403, errorBody("csrf_failed")) : jsonResponse(201, jsonData(Self.registration))
    }
    let result = try await makeClient(t).registerNativePush(request())
    expectTrue(result.created)
    expectEqual(pushRequests(t).count, 2)
  }

  @Test func `an unexpected success status is not read as a registration`() async throws {
    let t = transport { _ in jsonResponse(202, jsonData(Self.registration)) }
    await #expect(throws: ReaderAPIError.unexpectedStatus(202, nil)) {
      _ = try await makeClient(t).registerNativePush(request())
    }
  }

  // MARK: deregister

  @Test func `deregistering sends DELETE with the same body, CSRF and Origin, and 204 returns`() async throws {
    let t = transport { _ in HTTPResponse(status: 204) }
    try await makeClient(t).deregisterNativePush(request())
    let delete = try unwrap(pushRequests(t).first)
    expectEqual(delete.method, .delete)
    expectEqual(delete.url.path, "/api/reader/v1/push/native")
    expectEqual(delete.header("X-CSRF-Token"), Self.csrf)
    expectNotNil(delete.header("Origin"))
    expectEqual(delete.header("Content-Type"), "application/json")
    try expectEqual(bodyObject(delete)["token"] as? String, Self.token)
    try expectEqual(bodyObject(delete).count, 4)
  }

  @Test func `deregistering maps the 422 and 401 answers`() async throws {
    let bad = transport { _ in jsonResponse(422, errorBody("invalid_token_shape")) }
    do {
      try await makeClient(bad).deregisterNativePush(request(token: "xyz"))
      Issue.record("expected a 422")
    } catch let error as ReaderAPIError {
      expectEqual(error.nativePushRefusal, .invalidTokenShape)
    }
    let out = transport { _ in jsonResponse(401, errorBody("unauthenticated")) }
    await #expect(throws: ReaderAPIError.unauthenticated(APIErrorBody(
      code: "unauthenticated", message: "synthetic", requestID: "req_synthetic_1", retryable: false
    ))) {
      try await makeClient(out).deregisterNativePush(request())
    }
  }

  // MARK: capability

  @Test func `the capability available allows the call`() async throws {
    let t = transport(push: "available") { _ in HTTPResponse(status: 204) }
    let client = makeClient(t)
    let available = try await client.capabilities().isAvailable(.pushNative)
    expectTrue(available)
    try await client.deregisterNativePush(request())
    expectEqual(pushRequests(t).count, 1)
  }

  @Test func `an absent capability reads as unavailable and no request is made`() async throws {
    let t = transport(push: nil) { _ in HTTPResponse(status: 204) }
    let client = makeClient(t)
    let state = try await client.capabilities().state(.pushNative)
    expectEqual(state, .unavailable)
    await #expect(throws: (any Error).self) { _ = try await client.registerNativePush(request()) }
    await #expect(throws: (any Error).self) { try await client.deregisterNativePush(request()) }
    expectEqual(pushRequests(t).count, 0)
  }

  @Test func `unavailable and forbidden make no request`() async throws {
    for state in ["unavailable", "forbidden"] {
      let t = transport(push: state) { _ in HTTPResponse(status: 204) }
      do {
        _ = try await makeClient(t).registerNativePush(request())
        Issue.record("expected a refusal for \(state)")
      } catch let ReaderAPIError.unsupportedOperation(message) {
        expectTrue(message.contains("push_native"))
      }
      expectEqual(pushRequests(t).count, 0)
    }
  }

  @Test func `an agent token session cannot write`() async throws {
    let t = MockTransport(handler: { req in
      if req.url.path.hasSuffix("/session") {
        return jsonResponse(jsonData([
          "user": ["id": "usr_synthetic_alice", "display_name": "Alice"],
          "capabilities": ["devices": "available", "messaging": "available", "send": "unavailable",
                           "events": "available", "observations": "unavailable", "push_native": "available"],
          "contract_version": "1.28", "credential": "agent_token", "expires_at": "2030-01-31T00:00:00Z",
        ] as [String: Any]))
      }
      return HTTPResponse(status: 204)
    })
    await #expect(throws: (any Error).self) { try await makeClient(t).deregisterNativePush(request()) }
    expectEqual(pushRequests(t).count, 0)
  }

  // MARK: token hex

  @Test func `a device token becomes lowercase hex`() {
    expectEqual(NativePush.hex(Data([0x00, 0x0A, 0xFF, 0x1B, 0xCD])), "000aff1bcd")
    expectEqual(NativePush.hex(Data()), "")
    let thirtyTwo = NativePush.hex(Data(repeating: 0xAB, count: 32))
    expectEqual(thirtyTwo.count, 64)
    expectEqual(thirtyTwo, String(repeating: "ab", count: 32))
    expectEqual(thirtyTwo, thirtyTwo.lowercased())
  }

  // MARK: payload

  @Test func `a payload with a conversation id yields it`() {
    expectEqual(NativePush.conversationID(fromPushPayload: ["conversation_id": "conv_synthetic_1"]), "conv_synthetic_1")
    expectEqual(NativePush.conversationID(fromPushPayload: ["aps": ["content-available": 1], "conversation_id": "c1"]), "c1")
    let exact = String(repeating: "x", count: 128)
    expectEqual(NativePush.conversationID(fromPushPayload: ["conversation_id": exact]), exact)
  }

  @Test func `a malformed payload yields nil`() {
    let long = String(repeating: "x", count: 129)
    let malformed: [[AnyHashable: Any]] = [
      [:], ["aps": ["alert": "hi"]], ["conversation_id": ""], ["conversation_id": 42],
      ["conversation_id": NSNull()], ["conversation_id": ["nested": "x"]], ["conversation_id": long],
      ["data": ["conversation_id": "c2"]], ["mecon": ["conversation_id": "c3"]],
      ["aps": ["conversation_id": "c4"]], ["data": "conv"], ["other": "conv_1"],
    ]
    for payload in malformed {
      expectNil(NativePush.conversationID(fromPushPayload: payload), "\(payload)")
    }
  }
}
