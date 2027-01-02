import Foundation
@testable import MECONReaderAPI
import Testing

private let sourceA = "src_0123456789abcdef"
private let sessionCaps = ["coverage_sources": "available"]

/// A Backend that answers the session and one coverage route.
private func routes(
  caps: [String: String] = sessionCaps, _ handler: @escaping @Sendable (HTTPRequest) -> HTTPResponse
) -> MockTransport.Handler {
  { request in
    request.url.path.hasSuffix("/session") ? jsonResponse(sessionData(extra: caps)) : handler(request)
  }
}

private func posts(_ transport: MockTransport) -> [HTTPRequest] {
  transport.requests.filter { $0.method != .get }
}

private func bodyObject(_ request: HTTPRequest) throws -> [String: Any] {
  try unwrap(JSONSerialization.jsonObject(with: unwrap(request.body)) as? [String: Any])
}

@Suite(.timeLimit(.minutes(1))) struct CoverageSourcesClientTests {
  // MARK: Fixtures

  @Test func `the issuing fixture decodes and its value is shown once, then never printed`() throws {
    let issued = try JSONDecoder().decode(IssuedCoverageCredential.self, from: Contract.fixture("coverage-credential-issued"))
    expectEqual(issued.sourceID, sourceA)
    expectEqual(issued.credential.id, "ccr_synthetic_1")
    expectEqual(issued.credential.kind, "native")
    expectNil(issued.credential.expiresAt)
    let value = issued.credential.value.reveal()
    expectEqual(value, "mcc_synthetic_not_a_real_secret_0123456789abcdef")
    for text in ["\(issued)", String(describing: issued), String(reflecting: issued), "\(issued.credential.value)"] {
      expectFalse(text.contains(value), "the value must not print")
      expectFalse(text.contains("not_a_real_secret"), "no part of the value must print")
    }
    var dumped = ""
    dump(issued, to: &dumped)
    expectFalse(dumped.contains("not_a_real_secret"), "dump must not show the value")
  }

  @Test func `the source list fixture decodes: newest credential first, consent in Unix seconds`() throws {
    let list = try JSONDecoder().decode(CoverageSourceList.self, from: Contract.fixture("coverage-sources"))
    let source = try unwrap(list.items.first)
    expectEqual(list.items.count, 1)
    expectEqual(source.scope, "user")
    expectEqual(source.state, .active)
    expectEqual(source.label, "My phone (synthetic)")
    expectEqual(source.credentials.map(\.state), [.active, .revoked])
    expectEqual(source.activeCredential?.id, "ccr_synthetic_2")
    expectNotNil(source.credentials.last?.revokedAt)
    expectNil(source.credentials.first?.revokedAt)
    expectEqual(source.consent?.grantedAt, 1_893_456_000)
    expectEqual(source.consent?.noticeVersion, "notice-synthetic-1")
    expectEqual(source.consent?.isWithdrawn, false)
  }

  @Test func `the consent fixture decodes`() throws {
    let consent = try JSONDecoder().decode(CoverageConsent.self, from: Contract.fixture("coverage-consent"))
    expectEqual(consent.sourceID, sourceA)
    expectEqual(consent.grantedBy, "usr_synthetic_1")
    expectEqual(consent.scope, "deployment_storage")
    expectNil(consent.withdrawnAt)
    expectNil(consent.withdrawnWithDeletion)
  }

  @Test func `a source with no consent and no label decodes with both null`() throws {
    let json = jsonData(["source_id": sourceA, "scope": "user", "label": NSNull(), "created_at": "2030-01-01T00:00:00Z", "state": "active",
                         "consent": NSNull(), "credentials": [Any]()] as [String: Any])
    let source = try JSONDecoder().decode(CoverageSource.self, from: json)
    expectNil(source.label)
    expectNil(source.consent)
    expectNil(source.activeCredential)
  }

  @Test func `models refuse what the schema refuses`() throws {
    let issued = try Contract.fixtureObject("coverage-credential-issued")
    func decodeIssued(_ change: (inout [String: Any], inout [String: Any]) -> Void) -> Bool {
      var root = issued
      var credential = (issued["credential"] as? [String: Any]) ?? [:]
      change(&root, &credential)
      root["credential"] = credential
      return (try? JSONDecoder().decode(IssuedCoverageCredential.self, from: jsonData(root))) != nil
    }
    expectTrue(decodeIssued { _, _ in })
    expectFalse(decodeIssued { _, c in c["value"] = String(repeating: "v", count: 31) }, "value under 32")
    expectFalse(decodeIssued { _, c in c["value"] = String(repeating: "v", count: 513) }, "value over 512")
    expectFalse(decodeIssued { _, c in c["kind"] = "compat" }, "kind other than native")
    expectFalse(decodeIssued { _, c in c["expires_at"] = nil }, "expires_at is required, null allowed")
    expectFalse(decodeIssued { r, _ in r["source_id"] = "src_0123" }, "source id pattern")
    expectFalse(decodeIssued { r, _ in r["source_id"] = "src_0123456789ABCDEF" }, "source id is lower case")

    let consent = try Contract.fixtureObject("coverage-consent")
    func decodeConsent(_ change: (inout [String: Any]) -> Void) -> Bool {
      var root = consent
      change(&root)
      return (try? JSONDecoder().decode(CoverageConsent.self, from: jsonData(root))) != nil
    }
    expectTrue(decodeConsent { _ in })
    expectFalse(decodeConsent { $0["scope"] = "sharing" })
    expectFalse(decodeConsent { $0["granted_at"] = 1000 })
    expectFalse(decodeConsent { $0["notice_version"] = "" })
    expectFalse(decodeConsent { $0["granted_by"] = nil })

    let sources = try Contract.fixtureObject("coverage-sources")
    var items = try unwrap(sources["items"] as? [[String: Any]])
    items[0]["scope"] = "fleet"
    var changed = sources
    changed["items"] = items
    expectNil(try? JSONDecoder().decode(CoverageSourceList.self, from: jsonData(changed)))
    items[0]["scope"] = "user"
    items[0]["state"] = "closed"
    changed["items"] = items
    expectNil(try? JSONDecoder().decode(CoverageSourceList.self, from: jsonData(changed)))
  }

  // MARK: Requests

  @Test func `creating a source sends the key, CSRF and origin, and a body that says only what may be said`() async throws {
    let issued = try Contract.fixture("coverage-credential-issued")
    let transport = MockTransport(handler: routes { _ in jsonResponse(201, issued) })
    let client = makeClient(transport)
    guard case let .issued(answer) = try await client.createCoverageSource(label: "My phone", idempotencyKey: "idk_1") else { return failTest("not issued") }
    expectEqual(answer.sourceID, sourceA)
    let request = try unwrap(posts(transport).first)
    expectEqual(request.method, .post)
    expectEqual(request.url.path, "/api/reader/v1/coverage-sources")
    expectEqual(request.header("Idempotency-Key"), "idk_1")
    expectEqual(request.header("X-CSRF-Token"), "csrf_synthetic_0123456789abcdef")
    expectEqual(request.header("Origin"), "https://reader.example.invalid")
    try expectEqual(bodyObject(request) as NSDictionary, ["label": "My phone"] as NSDictionary)

    let bare = MockTransport(handler: routes { _ in jsonResponse(201, issued) })
    _ = try await makeClient(bare).createCoverageSource(idempotencyKey: "idk_2")
    try expectEqual(bodyObject(unwrap(posts(bare).first)) as NSDictionary, [:] as NSDictionary)
  }

  @Test func `a replayed creation is 200 and carries no value`() async throws {
    let ref = try Contract.fixtureObject("coverage-sources")
    let credential = try unwrap(((ref["items"] as? [[String: Any]])?.first?["credentials"] as? [[String: Any]])?.first)
    let body = jsonData(["source_id": sourceA, "credential": credential] as [String: Any])
    let transport = MockTransport(handler: routes { _ in jsonResponse(200, body) })
    guard case let .replayed(replayed) = try await makeClient(transport).createCoverageSource(idempotencyKey: "idk_1") else { return failTest("not replayed") }
    expectEqual(replayed.credential.state, .active)
    expectEqual(replayed.sourceID, sourceA)
  }

  @Test func `a replayed credential of no possible source is refused`() {
    let credential: [String: Any] = ["id": "c", "kind": "native", "created_at": "2030-01-01T00:00:00Z", "expires_at": NSNull(), "state": "active", "revoked_at": NSNull()]
    for (source, reads) in [(sourceA, true), ("src_0123456789ABCDEF", false), ("src_0123", false)] {
      let ref = try? JSONDecoder().decode(CoverageCredentialRef.self, from: jsonData(["source_id": source, "credential": credential]))
      expectEqual(ref != nil, reads, source)
    }
  }

  @Test(arguments: [200, 201]) func `consent recorded for another source is not taken as this one's`(status: Int) async throws {
    var consent = try Contract.fixtureObject("coverage-consent")
    consent["source_id"] = "src_fedcba9876543210"
    let body = jsonData(consent)
    do {
      _ = try await makeClient(MockTransport(handler: routes { _ in jsonResponse(status, body) })).recordCoverageConsent(sourceID: sourceA, noticeVersion: "n"); failTest()
    } catch ReaderAPIError.decoding {}
  }

  @Test func `recording consent names the notice and the one scope, and tells 201 from 200`() async throws {
    let consent = try Contract.fixture("coverage-consent")
    let created = MockTransport(handler: routes { _ in jsonResponse(201, consent) })
    guard case .recorded = try await makeClient(created).recordCoverageConsent(sourceID: sourceA, noticeVersion: "notice-synthetic-1")
    else { return failTest("201 is recorded") }
    let request = try unwrap(posts(created).first)
    expectEqual(request.url.path, "/api/reader/v1/coverage-sources/\(sourceA)/consent")
    try expectEqual(bodyObject(request) as NSDictionary, ["notice_version": "notice-synthetic-1", "scope": "deployment_storage"] as NSDictionary)

    let standing = MockTransport(handler: routes { _ in jsonResponse(200, consent) })
    guard case .alreadyGranted = try await makeClient(standing).recordCoverageConsent(sourceID: sourceA, noticeVersion: "notice-synthetic-2")
    else { return failTest("200 is already granted") }
  }

  @Test func `withdrawing says whether records are deleted`() async throws {
    var consent = try Contract.fixtureObject("coverage-consent")
    consent["withdrawn_at"] = 1_893_456_100
    consent["withdrawn_with_deletion"] = true
    let body = jsonData(consent)
    for deletion in [true, false] {
      let transport = MockTransport(handler: routes { _ in jsonResponse(200, body) })
      let answer = try await makeClient(transport).withdrawCoverageConsent(sourceID: sourceA, withDeletion: deletion)
      expectEqual(answer.isWithdrawn, true)
      expectEqual(answer.withdrawnWithDeletion, true)
      let request = try unwrap(posts(transport).first)
      expectEqual(request.url.path, "/api/reader/v1/coverage-sources/\(sourceA)/consent/withdraw")
      try expectEqual(bodyObject(request) as NSDictionary, ["with_deletion": deletion] as NSDictionary)
    }
  }

  @Test func `rotation and revocation address the source, send no body and carry the key only where the contract has one`() async throws {
    let issued = try Contract.fixture("coverage-credential-issued")
    let rotating = MockTransport(handler: routes { _ in jsonResponse(201, issued) })
    guard case let .issued(answer) = try await makeClient(rotating).rotateCoverageCredential(sourceID: sourceA, idempotencyKey: "idk_r")
    else { return failTest("not issued") }
    expectEqual(answer.sourceID, sourceA)
    let rotate = try unwrap(posts(rotating).first)
    expectEqual(rotate.url.path, "/api/reader/v1/coverage-sources/\(sourceA)/credentials")
    expectEqual(rotate.header("Idempotency-Key"), "idk_r")
    expectNil(rotate.body)

    let revoked = jsonData(["id": "ccr_synthetic_1", "kind": "native", "created_at": "2030-01-01T00:00:00Z", "expires_at": NSNull(),
                            "state": "revoked", "revoked_at": "2030-01-02T00:00:00Z"] as [String: Any])
    let revoking = MockTransport(handler: routes { _ in jsonResponse(200, revoked) })
    let credential = try await makeClient(revoking).revokeCoverageCredential(sourceID: sourceA, credentialID: "ccr_synthetic_1")
    expectEqual(credential.state, .revoked)
    let revoke = try unwrap(posts(revoking).first)
    expectEqual(revoke.url.path, "/api/reader/v1/coverage-sources/\(sourceA)/credentials/ccr_synthetic_1/revoke")
    expectNil(revoke.header("Idempotency-Key"))
    expectNil(revoke.body)
    expectEqual(revoke.header("X-CSRF-Token"), "csrf_synthetic_0123456789abcdef")
  }

  @Test func `listing and reading are plain GETs`() async throws {
    let list = try Contract.fixture("coverage-sources")
    let first = try unwrap(((JSONSerialization.jsonObject(with: list) as? [String: Any])?["items"] as? [Any])?.first)
    let one = jsonData(first)
    let transport = MockTransport(handler: routes { request in
      request.url.path.hasSuffix("/coverage-sources") ? jsonResponse(list) : jsonResponse(one)
    })
    let client = makeClient(transport)
    try await check(client.coverageSources().items.count, 1)
    try await check(client.coverageSource(id: sourceA).sourceID, sourceA)
    expectEqual(transport.requests.filter { $0.url.path.contains("coverage-sources") }.map(\.method), [.get, .get])
    expectEqual(transport.requests.last?.url.path, "/api/reader/v1/coverage-sources/\(sourceA)")
  }

  // MARK: Refusals before a request

  @Test func `without the capability nothing but the session is asked`() async throws {
    for caps in [[String: String](), ["coverage_sources": "unavailable"], ["coverage_sources": "forbidden"]] {
      let transport = MockTransport(handler: routes(caps: caps) { _ in HTTPResponse(status: 500) })
      let client = makeClient(transport)
      for call in [
        { _ = try await client.coverageSources() },
        { _ = try await client.coverageSource(id: sourceA) },
        { _ = try await client.createCoverageSource(idempotencyKey: "idk_1") },
        { _ = try await client.recordCoverageConsent(sourceID: sourceA, noticeVersion: "n") },
        { _ = try await client.withdrawCoverageConsent(sourceID: sourceA, withDeletion: false) },
        { _ = try await client.rotateCoverageCredential(sourceID: sourceA, idempotencyKey: "idk_1") },
        { _ = try await client.revokeCoverageCredential(sourceID: sourceA, credentialID: "ccr_1") },
      ] as [@Sendable () async throws -> Void] {
        do { try await call(); failTest("served without the capability") } catch ReaderAPIError.unsupportedOperation {} catch { failTest("\(error)") }
      }
      expectTrue(transport.requests.allSatisfy { $0.url.path.hasSuffix("/session") }, "only the session may be read")
    }
  }

  @Test func `arguments outside the schema are refused locally, with no request`() async {
    let transport = MockTransport(handler: routes { _ in HTTPResponse(status: 500) })
    let client = makeClient(transport)
    func refused(_ call: () async throws -> Void) async -> Bool {
      do { try await call(); return false } catch ReaderAPIError.invalidArgument { return true } catch { return false }
    }
    let sixtyFive = String(repeating: "n", count: 65)
    let sixtyFour = String(repeating: "n", count: 64)
    await check(refused { _ = try await client.createCoverageSource(label: "", idempotencyKey: "idk_1") }, true)
    await check(refused { _ = try await client.createCoverageSource(label: sixtyFive, idempotencyKey: "idk_1") }, true)
    await check(refused { _ = try await client.createCoverageSource(idempotencyKey: "") }, true)
    await check(refused { _ = try await client.recordCoverageConsent(sourceID: sourceA, noticeVersion: "") }, true)
    await check(refused { _ = try await client.recordCoverageConsent(sourceID: sourceA, noticeVersion: sixtyFive) }, true)
    await check(refused { _ = try await client.recordCoverageConsent(sourceID: "", noticeVersion: "n") }, true)
    await check(refused { _ = try await client.rotateCoverageCredential(sourceID: sourceA, idempotencyKey: "") }, true)
    await check(refused { _ = try await client.revokeCoverageCredential(sourceID: sourceA, credentialID: "") }, true)
    expectEqual(transport.requests.count, 0)
    // The bounds themselves are allowed: 64 characters, counted as code points.
    await check(refused { _ = try? await client.createCoverageSource(label: sixtyFour, idempotencyKey: "idk_1") }, false)
    await check(refused { _ = try? await client.createCoverageSource(label: String(repeating: "\u{1F600}", count: 64), idempotencyKey: "idk_1") }, false)
    await check(refused { _ = try await client.createCoverageSource(label: String(repeating: "\u{1F600}", count: 65), idempotencyKey: "idk_1") }, true)
  }

  // MARK: Errors

  @Test func `the contract's refusals arrive as the typed errors`() async {
    func error(_ status: Int, _ code: String, headers: [String: String] = [:]) async -> ReaderAPIError? {
      let transport = MockTransport(handler: routes { _ in jsonResponse(status, errorBody(code), headers: headers) })
      do { _ = try await makeClient(transport).recordCoverageConsent(sourceID: sourceA, noticeVersion: "n"); return nil } catch let e as ReaderAPIError { return e } catch { return nil }
    }
    if case let .conflict(body) = await error(409, "source_retired") { expectEqual(body?.code, "source_retired") } else { failTest("409") }
    if case let .conflict(body) = await error(409, "consent_not_recorded") { expectEqual(body?.code, "consent_not_recorded") } else { failTest("409") }
    if case let .notFound(body) = await error(404, "not_found") { expectEqual(body?.code, "not_found") } else { failTest("404") }
    if case let .forbidden(body) = await error(403, "forbidden") { expectEqual(body?.code, "forbidden") } else { failTest("403") }
    if case let .invalidRequest(body) = await error(422, "invalid") { expectEqual(body?.code, "invalid") } else { failTest("422") }
    if case let .unauthenticated(body) = await error(401, "unauthenticated") { expectEqual(body?.code, "unauthenticated") } else { failTest("401") }
    if case let .rateLimited(after, body) = await error(429, "rate_limited", headers: ["Retry-After": "7"]) {
      expectEqual(after, 7)
      expectEqual(body?.code, "rate_limited")
    } else { failTest("429") }
  }

  @Test func `an answer about another source or credential is not trusted`() async throws {
    var consent = try Contract.fixtureObject("coverage-consent")
    consent["source_id"] = "src_ffffffffffffffff"
    let foreign = jsonData(consent)
    let transport = MockTransport(handler: routes { _ in jsonResponse(200, foreign) })
    do { _ = try await makeClient(transport).withdrawCoverageConsent(sourceID: sourceA, withDeletion: false); failTest("accepted") } catch ReaderAPIError.decoding {}

    let revoked = jsonData(["id": "ccr_other", "kind": "native", "created_at": "2030-01-01T00:00:00Z", "expires_at": NSNull(), "state": "revoked",
                            "revoked_at": "2030-01-02T00:00:00Z"] as [String: Any])
    let other = MockTransport(handler: routes { _ in jsonResponse(200, revoked) })
    do { _ = try await makeClient(other).revokeCoverageCredential(sourceID: sourceA, credentialID: "ccr_synthetic_1"); failTest("accepted") } catch ReaderAPIError.decoding {}

    let issued = try Contract.fixture("coverage-credential-issued")
    let rotated = MockTransport(handler: routes { _ in jsonResponse(201, issued) })
    do { _ = try await makeClient(rotated).rotateCoverageCredential(sourceID: "src_ffffffffffffffff", idempotencyKey: "idk_1"); failTest("accepted") } catch ReaderAPIError.decoding {}
  }

  @Test func `a success status the contract does not give is not guessed at`() async throws {
    let issued = try Contract.fixture("coverage-credential-issued")
    let transport = MockTransport(handler: routes { _ in jsonResponse(202, issued) })
    do { _ = try await makeClient(transport).createCoverageSource(idempotencyKey: "idk_1"); failTest("accepted") } catch let ReaderAPIError.unexpectedStatus(status, _) { expectEqual(status, 202) }
  }

  // MARK: Draft 20: the session of an agent token

  @Test func `the agent token session fixture decodes with no CSRF token`() throws {
    let session = try JSONDecoder().decode(Session.self, from: Contract.fixture("session-agent-token"))
    expectEqual(session.credential, "agent_token")
    expectNil(session.csrfToken)
  }

  @Test func `a cookie session needs its CSRF token and an agent token session must not carry one`() throws {
    var cookie = try Contract.fixtureObject("session-device-user")
    expectNotNil(try? JSONDecoder().decode(Session.self, from: jsonData(cookie)))
    expectNil(cookie["credential"])
    cookie["csrf_token"] = nil
    expectNil(try? JSONDecoder().decode(Session.self, from: jsonData(cookie)), "a cookie session without csrf_token")
    cookie["csrf_token"] = "short"
    expectNil(try? JSONDecoder().decode(Session.self, from: jsonData(cookie)), "a csrf_token under 16")
    var agent = try Contract.fixtureObject("session-agent-token")
    agent["csrf_token"] = "csrf_synthetic_0123456789abcdef"
    expectNil(try? JSONDecoder().decode(Session.self, from: jsonData(agent)), "an agent token session with a csrf_token")
    agent["csrf_token"] = nil
    agent["credential"] = "something_else"
    expectNil(try? JSONDecoder().decode(Session.self, from: jsonData(agent)), "an unknown credential")
  }

  @Test func `a client on an agent token session reads but never writes`() async throws {
    var agentObject = try Contract.fixtureObject("session-agent-token")
    var caps = try unwrap(agentObject["capabilities"] as? [String: String])
    caps["coverage_sources"] = "available"
    agentObject["capabilities"] = caps
    let agent = jsonData(agentObject)
    let transport = MockTransport(handler: { request in
      request.url.path.hasSuffix("/session") ? jsonResponse(agent) : HTTPResponse(status: 500)
    })
    let client = makeClient(transport)
    do { _ = try await client.createCoverageSource(idempotencyKey: "idk_1"); failTest("wrote") } catch ReaderAPIError.unsupportedOperation {} catch ReaderAPIError.unauthenticated {
      failTest("an agent token session is not a signed-out one")
    }
    expectTrue(posts(transport).isEmpty)
  }

  @Test func `the coverage_sources capability is named as the contract names it`() {
    expectEqual(Capability.coverageSources.rawValue, "coverage_sources")
  }
}
