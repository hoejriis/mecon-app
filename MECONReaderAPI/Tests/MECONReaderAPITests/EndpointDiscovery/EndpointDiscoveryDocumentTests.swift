import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct EndpointDiscoveryDocumentTests {
  private let crypto = FakeCrypto()

  private func example(_ path: String...) throws -> JSONValue {
    var v = try DiscoveryFixtures.examples()
    for k in path {
      v = try unwrap(v[k])
    }
    return v
  }

  @Test func `golden documents pass their schemas' constraints`() throws {
    try expectEqual(DiscoveryDocumentValidator.catalogueIssues(example("catalogue")), [])
    try expectEqual(DiscoveryDocumentValidator.identityIssues(example("identity")), [])
    try expectEqual(DiscoveryDocumentValidator.grantBundleIssues(example("grant_documents")), [])
    try expectEqual(DiscoveryDocumentValidator.handoffIssues(example("handoff")), [])
  }

  @Test func `every refused example is refused`() throws {
    let catalogues = ["catalogue_http_origin", "catalogue_origin_with_path", "catalogue_unknown_kind", "catalogue_pinned_without_pins", "catalogue_nine_endpoints"]
    for name in catalogues {
      try expectFalse(DiscoveryDocumentValidator.catalogueIssues(example("invalid", name)).isEmpty, name)
    }
    for name in ["identity_without_nonce", "identity_bad_scope"] {
      try expectFalse(DiscoveryDocumentValidator.identityIssues(example("invalid", name)).isEmpty, name)
    }
    let grant = try JSONValue.object([
      "grant": example("invalid", "grant_without_audience"), "grant_request": .object(["audience_instance_id": .string("C1")]),
      "exchange_request": .object(["grant": example("invalid", "grant_without_audience")]),
      "exchange_answer": .object(["expires": .int(43200)])
    ])
    expectFalse(DiscoveryDocumentValidator.grantBundleIssues(grant).isEmpty, "a grant without an audience")
    for name in ["handoff_with_a_credential", "handoff_bad_attempt_state"] {
      try expectFalse(DiscoveryDocumentValidator.handoffIssues(example("invalid", name)).isEmpty, name)
    }
  }

  @Test func `the golden catalogue is what the fake world builds for the first catalogue, apart from the signature`() throws {
    let spec = try DiscoveryFixtures.world()
    let built = try FakeDiscoveryWorld.signCatalogue(unwrap(spec["catalogues"]?["cat-v1"]))
    func unsigned(_ v: JSONValue) -> JSONValue {
      guard case var .object(o) = v else { return v }
      o["signature"] = nil
      return .object(o)
    }
    try expectEqual(unsigned(built.json), unsigned(example("catalogue")))
  }

  @Test func `a golden catalogue decodes, is accepted at enrolment and its Deployment id is the hash of the genesis key`() throws {
    // The example's signature is shaped like Ed25519 but is not verifiable (the contract's cases use a stand-in signature); the fake
    // world signs the same body, and the real signatures are checked against wire.json in EndpointDiscoveryWireVectorTests.
    let spec = try DiscoveryFixtures.world()
    let fakeSigned = try FakeDiscoveryWorld.signCatalogue(unwrap(spec["catalogues"]?["cat-v1"]))
    guard case var .object(o) = try example("catalogue") else { return failTest("not an object") }
    o["signature"] = fakeSigned.json["signature"]
    let data = try JSONEncoder().encode(JSONValue.object(o))
    let doc = try JSONDecoder().decode(EndpointCatalogue.self, from: data)
    expectEqual(doc.endpoints.map(\.id), ["ep-local", "ep-cloud", "ep-proxy"])
    expectEqual(doc.version, 1)
    expectEqual(crypto.deploymentID(genesisKey: doc.genesisKey), doc.deploymentId)
    let checker = CatalogueChecker(verifier: crypto)
    expectNil(checker.refusal(doc, trust: .invitation(deploymentId: doc.deploymentId), now: 100))
  }

  @Test func `a Deployment id is the hash of the raw key bytes, not of the text`() {
    let raw = FakeCrypto.base64URL([UInt8](repeating: 1, count: 32))
    expectEqual(crypto.deploymentID(genesisKey: raw), "dep_72cd6e8422c407fb6d098690f1130b7d")
    expectNil(crypto.deploymentID(genesisKey: "not base64url!"))
  }

  @Test func `canonical form sorts members by UTF-16 units, escapes strings and has no whitespace`() {
    let v = JSONValue.object(["b": .array([.int(2), .null, .bool(true)]), "a": .string("x\"y\\z\n\u{01}é"), "\u{1F600}": .int(1), "\u{FF5E}": .int(2)])
    expectEqual(v.canonicalString, "{\"a\":\"x\\\"y\\\\z\\n\\u0001é\",\"b\":[2,null,true],\"\u{1F600}\":1,\"\u{FF5E}\":2}")
    let reordered = JSONValue.object(["a": .int(1), "b": .int(2)])
    expectEqual(reordered.canonicalString, JSONValue.object(["b": .int(2), "a": .int(1)]).canonicalString)
  }

  @Test func `JSON values decode integers only`() throws {
    let ok = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"a":[1,"x",true,null],"b":{}}"#.utf8))
    expectEqual(ok["a"]?.arrayValue?.count, 4)
    try expectThrows(JSONDecoder().decode(JSONValue.self, from: Data("1.5".utf8)))
  }

  @Test func `the digest ignores the signature and the order of members`() throws {
    let doc = try EndpointCatalogue(json: example("catalogue"))
    guard case var .object(o) = doc.json else { return failTest("not an object") }
    o["signature"] = .string("sig:other")
    let other = try EndpointCatalogue(json: .object(o))
    expectEqual(crypto.digest(of: doc), crypto.digest(of: other))
    o["version"] = .int(2)
    try expectTrue(crypto.digest(of: doc) != crypto.digest(of: EndpointCatalogue(json: .object(o))))
  }

  @Test func `a document with a missing member is malformed`() throws {
    try expectThrows(EndpointCatalogue(json: .object(["endpoints": .string("x")])))
    try expectThrows(IdentityAnswer(json: .object([:])))
    try expectThrows(GrantDocument(json: .object(["iss": .string("L1")])))
  }

  @Test func `a handoff carries drafts and attempt states but no credential`() {
    let h = Handoff(
      contract: "mecon-endpoint-discovery/1.0.0-draft.3",
      deploymentId: "dep_" + String(repeating: "0", count: 32),
      from: "ep-a",
      to: "ep-b",
      drafts: [.init(id: "d1", text: "t")],
      attempts: ["a1": .init(state: .ambiguous, instance: "L1")]
    )
    expectEqual(DiscoveryDocumentValidator.handoffIssues(h.json), [])
    expectEqual(Set(h.json.objectValue?.keys ?? [:].keys), ["contract", "deployment_id", "from", "to", "drafts", "attempts"])
  }

  // MARK: The catalogue check

  private func checker() -> CatalogueChecker {
    CatalogueChecker(verifier: crypto)
  }

  private func cat(_ name: String, edit: ((inout [String: JSONValue]) -> Void)? = nil) throws -> EndpointCatalogue {
    var spec = try unwrap(DiscoveryFixtures.world()["catalogues"]?[name])
    if let edit, case var .object(s) = spec, case var .object(b)? = s["body"] {
      edit(&b)
      s["body"] = .object(b)
      spec = .object(s)
    }
    return try FakeDiscoveryWorld.signCatalogue(spec)
  }

  private func deployment() -> String {
    FakeDiscoveryWorld.deploymentID(of: "key-d1-root")
  }

  @Test func `eight endpoints and thirty days exactly are allowed, nine and one second more are not`() throws {
    let nine = try cat("cat-nine")
    expectEqual(checker().refusal(nine, trust: .invitation(deploymentId: deployment()), now: 100), .tooManyEndpoints)
    let eight = try cat("cat-nine") { b in b["endpoints"] = .array(Array((b["endpoints"]?.arrayValue ?? []).prefix(8))) }
    expectNil(checker().refusal(eight, trust: .invitation(deploymentId: deployment()), now: 100))
    let edge = try cat("cat-v1") { $0["expires_at"] = .int(DiscoveryParameters.reference.catalogueMaxValidity) }
    expectNil(checker().refusal(edge, trust: .invitation(deploymentId: deployment()), now: 100))
    let over = try cat("cat-v1") { $0["expires_at"] = .int(DiscoveryParameters.reference.catalogueMaxValidity + 1) }
    expectEqual(checker().refusal(over, trust: .invitation(deploymentId: deployment()), now: 100), .validityTooLong)
  }

  @Test func `expiry is exact to the second`() throws {
    let doc = try cat("cat-v2")
    let pin = PinnedRoot(deploymentId: deployment(), rootKey: FakeCrypto.pub("key-d1-root"), version: 2, digests: [:])
    expectNil(checker().refusal(doc, trust: .pinned(pin), now: doc.expiresAt - 1))
    expectEqual(checker().refusal(doc, trust: .pinned(pin), now: doc.expiresAt), .expired)
  }

  @Test func `a chain must start where the last link ended and end at the signing key`() throws {
    let base = try unwrap(DiscoveryFixtures.world()["catalogues"]?["cat-rot-new"])
    func chained(_ chain: [[String]], root: String) throws -> EndpointCatalogue {
      guard case var .object(s) = base, case var .object(b)? = s["body"] else { throw DiscoveryDocumentError("shape") }
      b["root_label"] = .string(root)
      s["body"] = .object(b)
      s["signed_by"] = .string(root)
      s["chain"] = .array(chain.map { .array($0.map { .string($0) }) })
      return try FakeDiscoveryWorld.signCatalogue(.object(s))
    }
    let trust = CatalogueTrust.invitation(deploymentId: deployment())
    let pin = CatalogueTrust.pinned(PinnedRoot(deploymentId: deployment(), rootKey: FakeCrypto.pub("key-d1-root"), version: 2, digests: [:]))
    try expectNil(checker().refusal(chained([["key-d1-root", "key-a"], ["key-a", "key-d1-n1"]], root: "key-d1-n1"), trust: trust, now: 100))
    try expectNil(checker().refusal(chained([["key-d1-root", "key-a"], ["key-a", "key-d1-n1"]], root: "key-d1-n1"), trust: pin, now: 100))
    for bad in [[["key-d1-other", "key-d1-n1"]], [["key-d1-root", "key-d1-other"]], [["key-d1-root", "key-a"], ["key-b", "key-d1-n1"]]] {
      try expectEqual(checker().refusal(chained(bad, root: "key-d1-n1"), trust: trust, now: 100), .badChain, "\(bad)")
    }
    try expectEqual(checker().refusal(chained([["key-d1-root", "key-a"], ["key-b", "key-d1-n1"]], root: "key-d1-n1"), trust: pin, now: 100), .badChain)
  }

  @Test func `the same version is accepted only as the same document, per form`() throws {
    let held = try cat("cat-v1")
    let pin = PinnedRoot(deploymentId: deployment(), rootKey: FakeCrypto.pub("key-d1-root"), version: 1, digests: [held.form: crypto.digest(of: held)])
    expectNil(checker().refusal(held, trust: .pinned(pin), now: 100))
    try expectEqual(checker().refusal(cat("cat-v1-alt"), trust: .pinned(pin), now: 100), .versionConflict)
    try expectNil(checker().refusal(cat("cat-v2"), trust: .pinned(pin), now: 100))
    var noDigest = pin
    noDigest.digests = [:]
    try expectNil(checker().refusal(cat("cat-v1-alt"), trust: .pinned(noDigest), now: 100), "with no digest held there is nothing to compare")
  }

  @Test func `a private entry is a pinned key or an address literal`() {
    func entry(_ origin: String, _ mode: String) -> Bool {
      CatalogueEndpoint.isPrivateEntry(origin: origin, tls: EndpointTLS(mode: mode, pins: []))
    }
    expectTrue(entry("https://192.168.1.20:8443", "public_ca"))
    expectTrue(entry("https://10.0.0.1", "public_ca"))
    expectTrue(entry("https://local.example.org", "pinned_spki"))
    expectFalse(entry("https://local.example.org", "public_ca"))
    expectFalse(entry("https://1.2.3.example.org", "public_ca"))
  }

  // MARK: Routes

  @Test func `only the four prefixes are routes, never a dot segment, an encoded one or a doubled slash`() {
    for p in ["/api/reader/v1/session", "/api/observations/v1/authorized/snapshot", "/api/endpoints/v1/grants", "/.well-known/mecon/endpoints/v1/catalogue", "/api/reader/v1/a.b/c..d"] {
      expectNil(RouteGuard.refusal(forPath: p), p)
    }
    for p in ["/api/session-lookup/v1/x", "/api/reader-core/v1/x", "/internal/health", "/api/reader/v10/x", "/", "/api/reader/v1"] {
      expectEqual(RouteGuard.refusal(forPath: p), .routeNotAllowed, p)
    }
    let dotted = ["/api/reader/v1/../x", "/api/reader/v1/./x", "/api/reader/v1/..", "//host/api/reader/v1/x", "api/reader/v1/x"]
    let encoded = ["/api/reader/v1/%2e%2e/x", "/api/reader/v1/%2E%2E/x", "/api/reader/v1/a%2fb", "/api/reader/v1/a%5cb", "/api/reader/v1/a\\b"]
    for p in dotted + encoded {
      expectEqual(RouteGuard.refusal(forPath: p), .pathNotNormal, p)
    }
  }
}
