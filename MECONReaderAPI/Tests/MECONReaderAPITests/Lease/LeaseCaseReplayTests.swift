import Foundation
@testable import MECONReaderAPI
import Testing

/// Replays the vendored `cases/leases.json` from the client's side: each case's server answer
/// is played to the client, and the case's lease assertions are checked with `LeaseVerifier`.
/// Server-only steps (switches, key rotation and revocation) become the key sets and answers
/// they produce.
@Suite(.timeLimit(.minutes(1))) struct LeaseCaseReplayTests {
  typealias W = LeaseWorld

  /// Every case id in the vendored file, and the test that replays it.
  static let replayed: [String: String] = [
    "leases-01": "leases-01 a lease is the caller's own, at most 7 days, and verifies under a served key",
    "leases-02": "leases-02 with sending switched off the lease permits receive only",
    "leases-03": "leases-03 503 lease_signing_unavailable is its own outcome, not retryable",
    "leases-04": "leases-04 404 means the Backend does not offer leases",
    "leases-05": "leases-05 the lease request carries CSRF and Origin; csrf_failed retries once, origin_rejected never",
    "leases-06": "leases-06 a lease signed by a key now retired still verifies",
    "leases-07": "leases-07 a revoked key is dropped from the set and its leases stop verifying",
    "leases-08": "leases-08 without a session both calls are unauthenticated",
    "leases-09": "leases-09 the lease request has no body"
  ]

  private static func cases() throws -> [String: [String: Any]] {
    let url = Contract.v1.appendingPathComponent("cases/leases.json")
    let root = try unwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let list = try unwrap(root["cases"] as? [[String: Any]])
    var byID = [String: [String: Any]]()
    for item in list {
      try byID[unwrap(item["id"] as? String)] = item
    }
    return byID
  }

  /// The `lease` assertion of a case's last `listLeaseKeys` step.
  private static func leaseAssertion(_ id: String) throws -> [String: Any] {
    let steps = try unwrap(cases()[id]?["steps"] as? [[String: Any]])
    let expectations = steps.compactMap { $0["expect"] as? [String: Any] }
    return try unwrap(expectations.compactMap { $0["lease"] as? [String: Any] }.last)
  }

  private func router(_ routes: [String: @Sendable (HTTPRequest) -> HTTPResponse]) -> MockTransport.Handler {
    { request in
      for (suffix, handler) in routes where request.url.path.hasSuffix(suffix) {
        return handler(request)
      }
      return HTTPResponse(status: 500)
    }
  }

  private func leaseRoutes(lease: @escaping @Sendable (HTTPRequest) -> HTTPResponse,
                           keys: @escaping @Sendable (HTTPRequest) -> HTTPResponse = { _ in HTTPResponse(status: 500) }) -> MockTransport.Handler {
    router(["/session": { _ in jsonResponse(sessionData()) }, "/leases": lease, "/leases/keys": keys])
  }

  // MARK: The file itself

  @Test func `the vendored file is the pinned draft and every case is replayed`() throws {
    let url = Contract.v1.appendingPathComponent("cases/leases.json")
    let root = try unwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    expectEqual(root["contract"] as? String, "mecon-reader-api/1.0.0-draft.19")
    expectEqual(root["synthetic"] as? Bool, true)
    expectEqual(try Set(Self.cases().keys), Set(Self.replayed.keys))
  }

  // MARK: Cases

  @Test func `leases-01 a lease is the caller's own, at most 7 days, and verifies under a served key`() async throws {
    let assertion = try Self.leaseAssertion("leases-01")
    expectEqual(assertion["max_lifetime_s"] as? Int, Int(LeaseVerifier.maximumLifetime))
    expectEqual(assertion["user_id"] as? String, "${uid}")
    let included = try unwrap(assertion["operations_include"] as? [String])

    let issuedFixture = try Contract.fixture("lease-issued")
    let keysFixture = try Contract.fixture("lease-keys")
    let transport = MockTransport(handler: leaseRoutes(lease: { _ in jsonResponse(issuedFixture) }, keys: { _ in jsonResponse(keysFixture) }))
    let client = makeClient(transport)
    let uid = try await client.session().user.id
    guard case let .issued(issued) = try await client.createLease() else { return failTest("not issued") }
    guard case let .keys(list) = try await client.leaseKeys() else { return failTest("no keys") }
    // match: exactly one active key.
    expectEqual(list.keys.filter { $0.status == "active" }.count, 1)
    expectEqual(transport.requests.map(\.method), [.get, .post, .get])
    expectEqual(transport.requests.last?.url.path, "/api/reader/v1/leases/keys")

    // The signed fixture verifies with real Ed25519 where CryptoKit exists.
    #if canImport(CryptoKit)
      let lease = try LeaseVerifier().verify(issued.lease, keys: list.keys, userID: uid, clock: W.clock()).get()
      expectTrue(lease.payload.expiresAt.date.timeIntervalSince(lease.payload.issuedAt.date) <= LeaseVerifier.maximumLifetime)
      for name in included {
        expectTrue(lease.payload.identities.contains { $0.operations.contains(name) }, name)
      }
    #endif
    // Everywhere: the same assertions on a synthetic lease the fake scheme signs.
    let synthetic = try W.verifier.verify(W.token(W.payload()), keys: [W.key()], userID: uid, clock: W.clock()).get()
    for name in included {
      expectTrue(synthetic.permits(operationNamed: name, identity: W.identity), name)
    }
    expectEqual(W.failure(W.token(W.payload()), user: "usr_synthetic_bob"), .wrongUser)
  }

  @Test func `leases-02 with sending switched off the lease permits receive only`() throws {
    let excluded = try unwrap(Self.leaseAssertion("leases-02")["operations_exclude"] as? [String])
    expectEqual(Set(excluded), ["send.direct", "send.channel"])
    let token = W.token(W.payload(operations: ["receive"]))
    let lease = try W.verifier.verify(token, keys: [W.key()], userID: W.alice, clock: W.clock()).get()
    for name in excluded {
      expectFalse(lease.permits(operationNamed: name, identity: W.identity), name)
    }
    expectFalse(lease.permitsAnySend)
    func decide(_ operation: LeaseOperation, channel: String? = nil) -> LeaseAuthorization {
      W.verifier.authorize(LeaseAction(operation: operation, identityID: W.identity, deviceID: W.device, channelID: channel),
                           token: token, keys: [W.key()], userID: W.alice, clock: W.clock())
    }
    expectTrue(decide(.receive).isPermitted)
    expectEqual(decide(.sendDirect), .refused(.operationNotGranted))
    expectEqual(decide(.sendChannel, channel: W.channel), .refused(.operationNotGranted))
    // A lease with no identities at all permits nothing.
    let empty = W.token(W.payload(extra: ["identities": [[String: Any]]()]))
    expectEqual(W.verifier.authorize(LeaseAction(operation: .receive, identityID: W.identity, deviceID: W.device),
                                     token: empty, keys: [W.key()], userID: W.alice, clock: W.clock()), .refused(.identityNotCovered))
  }

  @Test func `leases-03 503 lease_signing_unavailable is its own outcome, not retryable`() async throws {
    let transport = MockTransport(handler: leaseRoutes(lease: { _ in jsonResponse(503, errorBody("lease_signing_unavailable", retryable: false)) }))
    let outcome = try await makeClient(transport).createLease()
    guard case let .signingUnavailable(body) = outcome else { return failTest("\(outcome)") }
    expectEqual(body?.code, "lease_signing_unavailable")
    expectEqual(body?.retryable, false)
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/leases") }.count, 1)
    // Another 503 is a server error, not this outcome.
    let other = MockTransport(handler: leaseRoutes(lease: { _ in jsonResponse(503, errorBody("unavailable", retryable: true)) }))
    do { _ = try await makeClient(other).createLease(); failTest() } catch let ReaderAPIError.server(status, body) {
      expectEqual(status, 503); expectEqual(body?.code, "unavailable")
    }
    // The code on another status is not the contract's refusal either.
    let wrongStatus = MockTransport(handler: leaseRoutes(lease: { _ in jsonResponse(500, errorBody("lease_signing_unavailable")) }))
    do { _ = try await makeClient(wrongStatus).createLease(); failTest() } catch let ReaderAPIError.server(status, _) { expectEqual(status, 500) }
  }

  @Test func `leases-04 404 means the Backend does not offer leases`() async throws {
    let transport = MockTransport(handler: leaseRoutes(lease: { _ in jsonResponse(404, errorBody("not_found")) },
                                                       keys: { _ in jsonResponse(404, errorBody("not_found")) }))
    let client = makeClient(transport)
    let issue = try await client.createLease()
    guard case let .notOffered(body) = issue else { return failTest("\(issue)") }
    expectEqual(body?.code, "not_found")
    let keys = try await client.leaseKeys()
    guard case .notOffered = keys else { return failTest("\(keys)") }
    expectFalse(issue == .signingUnavailable(body))
  }

  @Test func `leases-05 the lease request carries CSRF and Origin; csrf_failed retries once, origin_rejected never`() async throws {
    let issuedFixture = try Contract.fixture("lease-issued")
    let ok = MockTransport(handler: leaseRoutes(lease: { request in
      request.header("X-CSRF-Token") == "csrf_synthetic_0123456789abcdef" && request.header("Origin") == "https://reader.example.invalid"
        ? jsonResponse(issuedFixture) : jsonResponse(403, errorBody("csrf_failed"))
    }))
    guard case .issued = try await makeClient(ok).createLease() else { return failTest("not issued") }

    let csrf = MockTransport(handler: leaseRoutes(lease: { _ in jsonResponse(403, errorBody("csrf_failed")) }))
    do { _ = try await makeClient(csrf).createLease(); failTest() } catch let ReaderAPIError.forbidden(body) { expectEqual(body?.code, "csrf_failed") }
    expectEqual(csrf.requests.filter { $0.url.path.hasSuffix("/leases") }.count, 2)

    let origin = MockTransport(handler: leaseRoutes(lease: { _ in jsonResponse(403, errorBody("origin_rejected")) }))
    do { _ = try await makeClient(origin).createLease(); failTest() } catch let ReaderAPIError.forbidden(body) { expectEqual(body?.code, "origin_rejected") }
    expectEqual(origin.requests.filter { $0.url.path.hasSuffix("/leases") }.count, 1)
  }

  @Test func `leases-06 a lease signed by a key now retired still verifies`() throws {
    let steps = try unwrap(Self.cases()["leases-06"]?["steps"] as? [[String: Any]])
    expectTrue(steps.contains { $0["action"] as? String == "rotate-lease-key" })
    // After rotation: B active, A retired (not_after set) and still served.
    let rotated = [W.key(W.keyB, pub: W.pubB, notBefore: W.midway), W.key(status: "retired", notAfter: W.midway)]
    expectEqual(rotated.filter { $0.status == "active" }.count, 1)
    expectNil(W.failure(W.token(W.payload()), keys: rotated))
    // A new lease is signed by B.
    expectNil(W.failure(W.token(W.payload(keyID: W.keyB, issuedAt: W.midway, expiresAt: W.expires), publicKey: W.pubB), keys: rotated,
                        clock: W.clock(W.midway)))
  }

  @Test func `leases-07 a revoked key is dropped from the set and its leases stop verifying`() async throws {
    let before = LeaseKeyList(keys: [W.key()], asOf: Timestamp(W.issued))
    let after = LeaseKeyList(keys: [W.key(W.keyB, pub: W.pubB, notBefore: W.midway)], asOf: Timestamp(W.midway))
    let served = Lock([before, after])
    let transport = MockTransport(handler: leaseRoutes(lease: { _ in HTTPResponse(status: 500) }, keys: { _ in
      let list = served.with { $0.removeFirst() }
      return jsonResponse((try? JSONEncoder().encode(list)) ?? Data())
    }))
    let client = makeClient(transport)
    let token = W.token(W.payload())
    guard case let .keys(first) = try await client.leaseKeys() else { return failTest("no keys") }
    expectNil(W.failure(token, keys: first.keys))
    guard case let .keys(second) = try await client.leaseKeys() else { return failTest("no keys") }
    expectFalse(second.keys.contains { $0.keyID == W.keyA })
    expectEqual(second.keys.filter { $0.status == "active" }.count, 1)
    expectEqual(W.failure(token, keys: second.keys), .noVerifyingKey)
  }

  @Test func `leases-08 without a session both calls are unauthenticated`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(401, errorBody("unauthenticated")) },
      "/leases": { _ in jsonResponse(401, errorBody("unauthenticated")) },
      "/leases/keys": { _ in jsonResponse(401, errorBody("unauthenticated")) }
    ]))
    let client = makeClient(transport)
    do { _ = try await client.createLease(); failTest() } catch let ReaderAPIError.unauthenticated(body) { expectEqual(body?.code, "unauthenticated") }
    do { _ = try await client.leaseKeys(); failTest() } catch let ReaderAPIError.unauthenticated(body) { expectEqual(body?.code, "unauthenticated") }
    // The write needed a CSRF token, so it read the session and sent no lease request.
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/leases") }.count, 0)
  }

  @Test func `leases-09 the lease request has no body`() async throws {
    let issuedFixture = try Contract.fixture("lease-issued")
    let transport = MockTransport(handler: leaseRoutes(lease: { _ in jsonResponse(issuedFixture) }))
    _ = try await makeClient(transport).createLease()
    let request = try unwrap(transport.requests.first { $0.url.path.hasSuffix("/leases") })
    expectEqual(request.method, .post)
    expectNil(request.body)
    expectNil(request.header("Content-Type"))
    // A 422 `invalid` (what a body would earn) is an error, never an outcome.
    let refused = MockTransport(handler: leaseRoutes(lease: { _ in jsonResponse(422, errorBody("invalid")) }))
    do { _ = try await makeClient(refused).createLease(); failTest() } catch let ReaderAPIError.invalidRequest(body) { expectEqual(body?.code, "invalid") }
  }
}
