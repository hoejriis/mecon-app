import Foundation
@testable import MECONReaderAPI
import Testing

/// The invitation parser beyond the contract's 20 invitation cases, and the handling of the invite token. Every id and token is synthetic.
@Suite(.timeLimit(.minutes(1))) struct InvitationParserTests {
  private static let dep = "dep_00112233445566778899aabbccddeeff"
  private static let token = "SyntheticInviteToken_0123456789"
  private static let link = "https://mecon.cloud/join#v=1&d=\(dep)&o=https%3A%2F%2Fcloud.example.org&i=\(token)"

  private func refusal(_ text: String) -> InvitationRefusal? {
    if case let .failure(why) = InvitationParser.parse(text) { return why }
    return nil
  }

  @Test func `a link on the app's domain is read like any other`() throws {
    let p = try InvitationParser.parse(Self.link).get()
    expectEqual(p, ParsedInvitation(deploymentId: Self.dep, bootstrapOrigin: "https://cloud.example.org", inviteToken: Self.token))
    expectEqual(p.invitation.deploymentId, Self.dep)
    expectEqual(p.invitation.bootstrap.origin, "https://cloud.example.org")
    expectEqual(p.invitation.inviteToken, Self.token)
  }

  @Test func `each refusal of the closed list is reachable`() {
    let base = "https://mecon.cloud/join#"
    let o = "o=https%3A%2F%2Fcloud.example.org"
    expectEqual(refusal("http://mecon.cloud/join#v=1&d=\(Self.dep)&\(o)"), .notHttps)
    expectEqual(refusal("HTTPS://mecon.cloud/join#v=1&d=\(Self.dep)&\(o)"), .notHttps, "the scheme is matched as written, like the reference")
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&\(o)&x=" + String(repeating: "a", count: 2048)), .tooLong)
    expectEqual(refusal(base + "d=\(Self.dep)&\(o)"), .missingField)
    expectEqual(refusal(base + "v=1&\(o)"), .missingField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)"), .missingField)
    expectEqual(refusal(base + "v=1&v=1&d=\(Self.dep)&\(o)"), .repeatedField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&d=\(Self.dep)&\(o)"), .repeatedField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&\(o)&\(o)"), .repeatedField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&\(o)&i=\(Self.token)&i=\(Self.token)"), .repeatedField)
    expectEqual(refusal(base + "v=2&d=\(Self.dep)&\(o)"), .unsupportedVersion)
    expectEqual(refusal(base + "v=%ZZ&d=\(Self.dep)&\(o)"), .unsupportedVersion, "an undecodable version is not version 1")
    expectEqual(refusal(base + "v=1&d=dep_00112233&\(o)"), .badField)
    expectEqual(refusal(base + "v=1&d=%ZZ&\(o)"), .badField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&o=https%3A%2F%2Fcloud.example.org%2"), .badField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&\(o)&i=short"), .badField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&\(o)&i=" + String(repeating: "A", count: 87)), .badField)
    // A character that only compares equal to a base64url one (the Kelvin sign, U+212A, "is" K) is refused, in g and in i.
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&\(o)&g=" + String(repeating: "A", count: 40) + "%E2%84%AA"), .badField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&\(o)&i=" + String(repeating: "A", count: 21) + "%E2%84%AA"), .badField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&\(o)&i=\(Self.token)%"), .badField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&o=http%3A%2F%2Fcloud.example.org"), .badOrigin)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&o=https%3A%2F%2F"), .badOrigin)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&o=https%3A%2F%2Fcloud.example.org%3A"), .badOrigin)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&o=https%3A%2F%2Fcloud.example.org%3Ax1"), .badOrigin)
    expectEqual(Set(InvitationRefusal.allCases.map(\.rawValue)), [
      "not_https", "missing_field", "bad_field", "repeated_field", "unsupported_version", "too_long", "bad_origin",
    ])
  }

  @Test func `the checks run in the contract's order`() {
    let base = "https://mecon.cloud/join#"
    // length before version, version before repeats, repeats before d, d before o, o before i
    expectEqual(refusal("http://x#" + String(repeating: "a", count: 3000)), .notHttps)
    expectEqual(refusal(base + "v=2&" + String(repeating: "a", count: 3000)), .tooLong)
    expectEqual(refusal(base + "v=2&d=x&d=x"), .unsupportedVersion)
    expectEqual(refusal(base + "v=1&d=x&o=y&o=y"), .repeatedField)
    expectEqual(refusal(base + "v=1&d=x&o=http%3A%2F%2Fy"), .badField)
    expectEqual(refusal(base + "v=1&d=\(Self.dep)&o=http%3A%2F%2Fy&i=x"), .badOrigin)
  }

  @Test func `exactly 2048 characters, counted as the reference counts them, is read`() {
    let head = "https://mecon.cloud/join#v=1&d=\(Self.dep)&o=https%3A%2F%2Fcloud.example.org&x="
    let fill = String(repeating: "a", count: 2048 - head.utf16.count)
    expectNil(refusal(head + fill))
    expectEqual(refusal(head + fill + "a"), .tooLong)
  }

  @Test func `typed URLs: one self-hosted endpoint, an invitation, or refused`() throws {
    try expectEqual(InvitationParser.parseTyped("https://Self.Example.org:443/app").get(), .singleEndpoint(origin: "https://self.example.org"))
    try expectEqual(InvitationParser.parseTyped("https://self.example.org:8443").get(), .singleEndpoint(origin: "https://self.example.org:8443"))
    let parsed = try InvitationParser.parse(Self.link).get()
    try expectEqual(InvitationParser.parseTyped(Self.link).get(), .invitation(parsed))
    expectEqual(typedRefusal("http://self.example.org"), .notHttps)
    expectEqual(typedRefusal("https://user:pw@self.example.org"), .badOrigin)
    expectEqual(typedRefusal("https://self.example.org:70000"), .badOrigin)
    expectEqual(typedRefusal("https://self_example.org"), .badOrigin)
    expectEqual(typedRefusal("https://"), .badOrigin)
    expectEqual(typedRefusal("https://self.example.org#d=\(Self.dep)"), .missingField, "a d field makes it an invitation")
  }

  private func typedRefusal(_ text: String) -> InvitationRefusal? {
    if case let .failure(why) = InvitationParser.parseTyped(text) { return why }
    return nil
  }

  // MARK: The invite token

  @Test func `no description, debug description or dump of an invitation shows its token`() throws {
    let p = try InvitationParser.parse(Self.link).get()
    var dumped = ""
    dump(p, to: &dumped)
    dump(p.invitation, to: &dumped)
    dump(CatalogueEntitlement.invitation(token: Self.token), to: &dumped)
    let texts = [
      "\(p)", String(reflecting: p), "\(p.invitation)", String(reflecting: p.invitation), dumped,
      "\(CatalogueEntitlement.invitation(token: Self.token))", String(reflecting: CatalogueEntitlement.invitation(token: Self.token)),
      "\(CatalogueEntitlement.session(Self.token))",
    ]
    for text in texts {
      expectFalse(text.contains(Self.token), "a description shows the token: \(text.prefix(80))")
    }
    expectTrue("\(p)".contains(Self.dep), "the rest stays readable")
  }

  @Test func `the token is presented once, on the bootstrap catalogue fetch, and is never stored`() async throws {
    let world = try FakeDiscoveryWorld(spec: DiscoveryFixtures.world())
    let origin = try unwrap(world.endpoints["ep-local"]?.origin)
    let encoded = try unwrap(origin.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    let link = "https://mecon.cloud/join#v=1&d=\(world.deploymentID("D1"))&o=\(encoded)&i=\(Self.token)"
    let parsed = try InvitationParser.parse(link).get()
    expectEqual(parsed.bootstrapOrigin, origin)
    let blob = InMemoryDiscoveryBlobStorage()
    let secrets = InMemoryDiscoverySecretItem()
    let runner = EndpointDiscoveryRunner(
      user: "u1", transport: world, verifier: FakeCrypto(), archive: DiscoveryStoreArchive(file: blob, secrets: secrets), now: 0
    )
    // The fake world knows its endpoints by id; the origin is the one the invitation named.
    let invitation = Invitation(deploymentId: parsed.deploymentId, bootstrap: EndpointRef(id: "ep-local", origin: parsed.bootstrapOrigin),
                                inviteToken: parsed.inviteToken)
    let r = await runner.enrol(invitation)
    expectTrue(r.accepted)
    for _ in 0..<40 {
      world.tick()
      _ = await runner.step(now: world.now)
    }
    let s = try unwrap(world.login("ep-local", user: "u1"))
    await runner.recordSession(endpoint: "ep-local", sid: s.sid, expires: s.expires)
    expectEqual(world.inviteTokensSeen, ["ep-local \(Self.token)"], "one fetch, at the bootstrap endpoint")
    let file = try String(decoding: unwrap(blob.contents), as: UTF8.self)
    let secret = try String(decoding: secrets.read() ?? Data(), as: UTF8.self)
    expectFalse(file.contains(Self.token))
    expectFalse(secret.contains(Self.token))
    let snapshot = await runner.snapshot()
    expectFalse("\(snapshot)".contains(Self.token))
  }

  @Test func `an invitation without a token sends none and gets the public form`() async throws {
    let world = try FakeDiscoveryWorld(spec: DiscoveryFixtures.world())
    let client = EndpointDiscoveryClient(kind: .native, user: "u1", transport: world, verifier: FakeCrypto(), now: 0)
    let origin = try unwrap(world.endpoints["ep-local"]?.origin)
    let r = await client.enrol(Invitation(deploymentId: world.deploymentID("D1"), bootstrap: EndpointRef(id: "ep-local", origin: origin)))
    expectTrue(r.accepted)
    expectEqual(world.inviteTokensSeen, [])
    expectEqual(client.store.catalogue?.form, world.serveCatalogue("ep-local", sid: nil, invitation: false)?.form)
  }

  private static let genesis = "wO9B46OLiT1MB2yJmgu_j4zBXAyJjZCkVZZ672XLOj4"
  private static let withG = link + "&g=" + genesis

  @Test func `the genesis key is carried through to the invitation and is nil when absent`() throws {
    let p = try InvitationParser.parse(Self.withG).get()
    expectEqual(p.genesisKey, Self.genesis)
    expectEqual(p.invitation.genesisKey, Self.genesis)
    expectTrue("\(p)".contains("genesis: \(Self.genesis)"))
    let none = try InvitationParser.parse(Self.link).get()
    expectNil(none.genesisKey)
    expectNil(none.invitation.genesisKey)
    guard case let .success(.invitation(typed)) = InvitationParser.parseTyped(Self.withG) else { return expectTrue(false, "typed URL is an invitation") }
    expectEqual(typed.genesisKey, Self.genesis)
  }

  @Test func `a repeated g is refused, whatever its values`() {
    expectEqual(refusal(Self.withG + "&g=" + Self.genesis), .repeatedField)
    expectEqual(refusal(Self.withG + "&g=bad"), .repeatedField)
  }

  @Test func `a g that is not 43 base64url characters is a bad field`() {
    expectEqual(refusal(Self.link + "&g=" + String(Self.genesis.dropLast())), .badField)
    expectEqual(refusal(Self.link + "&g=" + Self.genesis + "A"), .badField)
    expectEqual(refusal(Self.link + "&g=" + String(Self.genesis.dropLast()) + "%2B"), .badField)
    expectEqual(refusal(Self.link + "&g=" + String(Self.genesis.dropLast()) + "="), .badField)
    expectEqual(refusal(Self.link + "&g=%zz"), .badField)
    expectEqual(refusal(Self.link + "&g="), .badField)
  }

  @Test func `a bad g is judged after d, o and i`() {
    expectEqual(refusal("https://mecon.cloud/join#v=1&d=bad&o=https%3A%2F%2Fcloud.example.org&g=x"), .badField)
    expectEqual(refusal("https://mecon.cloud/join#v=1&d=\(Self.dep)&o=http%3A%2F%2Fcloud.example.org&g=x"), .badOrigin)
    expectEqual(refusal(Self.link + "&g=x"), .badField)
  }
}
