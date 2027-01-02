import Foundation
@testable import MECONReaderAPI
import Testing

/// Answers each sign-out with what is set for its origin (nothing set: no answer), and records what it was asked.
private final class SignOutTransport: EndpointTransport, @unchecked Sendable {
  let asked = Lock<[String]>([])
  let replies = Lock<[String: EndpointReply<Void>]>([:])
  let pinsSeen = Lock<[String: [String]]>([:])
  let pinsFor: @Sendable (String) -> [String]

  init(pinsFor: @escaping @Sendable (String) -> [String] = { _ in [] }) {
    self.pinsFor = pinsFor
  }

  func signOut(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
    asked.with { $0.append("\(endpoint.origin) \(sessionId)") }
    pinsSeen.with { $0[endpoint.origin] = pinsFor(endpoint.origin) }
    return replies.with { $0[endpoint.origin] } ?? .failed(.timeout)
  }

  func catalogue(from endpoint: EndpointRef, entitlement: CatalogueEntitlement) async -> EndpointReply<EndpointCatalogue> {
    .failed(.refused)
  }

  func identity(from endpoint: EndpointRef, nonce: String) async -> EndpointReply<IdentityResponse> {
    .failed(.refused)
  }

  func checkSession(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
    .failed(.refused)
  }

  func requestGrant(at endpoint: EndpointRef, sessionId: String, audienceInstance: String) async -> EndpointReply<GrantDocument> {
    .failed(.refused)
  }

  func exchange(at endpoint: EndpointRef, grant: GrantDocument) async -> EndpointReply<ExchangedSession> {
    .failed(.refused)
  }

  func send(to endpoint: EndpointRef, request: DiscoverySendRequest) async -> DiscoverySendReply {
    .noAnswer
  }

  func events(at endpoint: EndpointRef, sessionId: String, cursor: String?) async -> EndpointReply<EventPage> {
    .failed(.refused)
  }

  func connectionRefused(at endpoint: EndpointRef) async -> Bool {
    true
  }
}

@Suite(.timeLimit(.minutes(1))) struct LeftRevocationQueueTests {
  private let cloud = LeftRevocation(endpoint: "ep-cloud", origin: "https://cloud.example.org", pins: [], sid: "sid-cloud")
  private let lan = LeftRevocation(endpoint: "ep-lan", origin: "https://lan.example.org:8443", pins: ["pin-1", "pin-2"], sid: "sid-lan")

  @Test func `leaving keeps the revocation of an endpoint that did not answer, and a later try sends it once it answers`() async throws {
    let world = try FakeDiscoveryWorld(spec: DiscoveryFixtures.world())
    let file = InMemoryDiscoveryBlobStorage()
    let secrets = InMemoryDiscoverySecretItem()
    let archive = DiscoveryStoreArchive(file: file, secrets: secrets)
    let runner = EndpointDiscoveryRunner(user: "u1", transport: world, verifier: FakeCrypto(), archive: archive, now: 0)
    let origin = try unwrap(world.endpoints["ep-local"]?.origin)
    _ = await runner.enrol(Invitation(deploymentId: world.deploymentID("D1"), bootstrap: EndpointRef(id: "ep-local", origin: origin)))
    var sids: [String: String] = [:]
    for ep in ["ep-local", "ep-cloud"] {
      let s = try unwrap(world.login(ep, user: "u1"))
      sids[ep] = s.sid
      await runner.recordSession(endpoint: ep, sid: s.sid, expires: s.expires)
    }
    let cloudSid = try unwrap(sids["ep-cloud"])
    world.endpoints["ep-cloud"]?.mode = "blackhole"

    let kept = InMemoryDiscoverySecretItem()
    let queue = LeftRevocationQueue(secrets: kept) { _ in world }
    let result = await runner.leave(keepingRevocationsIn: queue)
    expectEqual(result.revoked, ["ep-local"])
    expectEqual(result.pending, ["ep-cloud"])

    // Only the revocation that could not be sent is left of the Deployment.
    expectNil(file.contents)
    try expectNil(secrets.read())
    let cloudOrigin = try unwrap(world.endpoints["ep-cloud"]?.origin)
    let expected = [LeftRevocation(endpoint: "ep-cloud", origin: cloudOrigin, pins: [], sid: cloudSid)]
    let waiting = await queue.waiting
    expectEqual(waiting, expected)
    try expectEqual(JSONDecoder().decode([LeftRevocation].self, from: unwrap(kept.read())), expected)
    expectNotNil(world.instances["C1"]?.sessions[cloudSid], "the session is still valid there")

    // The next launch: no answer keeps it, an answer ends it.
    let later = LeftRevocationQueue(secrets: kept) { _ in world }
    let none = await later.retry()
    expectEqual(none, 0)
    try expectNotNil(kept.read())
    world.endpoints["ep-cloud"]?.mode = "ok"
    let one = await later.retry()
    expectEqual(one, 1)
    expectNil(world.instances["C1"]?.sessions[cloudSid], "revoked at the Backend")
    try expectNil(kept.read())
  }

  /// The app makes its queue, and the transport of it, on the main actor.
  @MainActor @Test func `a queue made on the main actor with a transport from there sends`() async {
    let transport = SignOutTransport()
    let queue = LeftRevocationQueue(secrets: InMemoryDiscoverySecretItem()) { _ in transport }
    await queue.add([cloud])
    transport.replies.with { $0[cloud.origin] = EndpointReply(status: 204) }
    await queue.retry()
    #expect(await queue.waiting.isEmpty)
  }

  @Test func `a leave keeps the pins of a pinned endpoint`() async throws {
    let world = try FakeDiscoveryWorld(spec: DiscoveryFixtures.world(), defaultCatalogue: "cat-v2")
    let client = EndpointDiscoveryClient(kind: .native, user: "u1", transport: world, verifier: FakeCrypto(), now: 0)
    let h = DiscoveryCaseRunner.Harness(world: world, client: client, user: "u1")
    _ = await h.enrol(via: "ep-local", deployment: "D1")
    let pinned = try unwrap(client.catalogue?.endpoints.first { $0.tls.isPinned })
    client.store.pendingRevocations = [PendingRevocation(endpoint: pinned.id, sid: "s1"), PendingRevocation(endpoint: "ep-gone", sid: "s2")]
    expectFalse(pinned.tls.pins.isEmpty)
    expectEqual(client.revocationsToKeep(), [LeftRevocation(endpoint: pinned.id, origin: pinned.origin, pins: pinned.tls.pins, sid: "s1")])
  }

  @Test(arguments: [(204, true), (200, true), (401, true), (403, false), (404, false), (429, false), (500, false), (503, false)])
  func `only an answer that says the session is gone forgets a revocation`(status: Int, gone: Bool) async {
    let transport = SignOutTransport()
    transport.replies.with { $0[cloud.origin] = EndpointReply(status: status) }
    let queue = LeftRevocationQueue(secrets: InMemoryDiscoverySecretItem()) { _ in transport }
    await queue.add([cloud, lan])
    let delivered = await queue.retry()
    expectEqual(delivered, gone ? 1 : 0)
    let waiting = await queue.waiting
    expectEqual(waiting, gone ? [lan] : [cloud, lan])
    expectEqual(transport.asked.with { $0 }, ["https://cloud.example.org sid-cloud", "https://lan.example.org:8443 sid-lan"], "each is tried once")
  }

  @Test func `a sign-out is held to the pins of its own endpoint`() async {
    let made = Lock<SignOutTransport?>(nil)
    let queue = LeftRevocationQueue(secrets: InMemoryDiscoverySecretItem()) { pinsFor in
      let t = SignOutTransport(pinsFor: pinsFor)
      made.with { $0 = t }
      return t
    }
    await queue.add([cloud, lan])
    await queue.retry()
    expectEqual(made.with { $0 }?.pinsSeen.with { $0 }, [cloud.origin: [], lan.origin: lan.pins])
  }

  @Test func `a second leave adds to what is kept, and the same revocation is kept once`() async {
    let secrets = InMemoryDiscoverySecretItem()
    await LeftRevocationQueue(secrets: secrets) { _ in SignOutTransport() }.add([cloud])
    let queue = LeftRevocationQueue(secrets: secrets) { _ in SignOutTransport() }
    await queue.add([lan, cloud])
    let waiting = await queue.waiting
    expectEqual(waiting, [cloud, lan])
  }

  @Test func `a store that cannot be read is not replaced, and both are kept once it can`() async throws {
    let secrets = FailingDiscoverySecretItem()
    await LeftRevocationQueue(secrets: secrets) { _ in SignOutTransport() }.add([cloud])
    let before = try secrets.inner.read()
    secrets.failRead.with { $0 = true }
    let queue = LeftRevocationQueue(secrets: secrets) { _ in SignOutTransport() }
    await queue.add([lan])
    try expectEqual(secrets.inner.read(), before)
    secrets.failRead.with { $0 = false }
    await queue.retry()
    try expectEqual(JSONDecoder().decode([LeftRevocation].self, from: unwrap(secrets.inner.read())), [cloud, lan])
  }

  @Test func `damaged bytes are no revocation, and the queue works on`() async {
    let queue = LeftRevocationQueue(secrets: InMemoryDiscoverySecretItem(data: Data("garbage".utf8))) { _ in SignOutTransport() }
    let none = await queue.waiting
    expectEqual(none, [])
    await queue.add([cloud])
    let waiting = await queue.waiting
    expectEqual(waiting, [cloud])
  }

  @Test func `a sign-out the real transport reports as 200 is not queued`() async throws {
    let world = try FakeDiscoveryWorld(spec: DiscoveryFixtures.world())
    let transport = SignOutTransport()
    let client = EndpointDiscoveryClient(kind: .native, user: "u1", transport: world, verifier: FakeCrypto(), now: 0)
    let h = DiscoveryCaseRunner.Harness(world: world, client: client, user: "u1")
    _ = await h.enrol(via: "ep-local", deployment: "D1")
    _ = h.signIn("ep-local")
    let origin = try unwrap(world.endpoints["ep-local"]?.origin)
    transport.replies.with { $0[origin] = .ok() }
    let over = EndpointDiscoveryClient(kind: .native, user: "u1", transport: transport, verifier: FakeCrypto(), store: client.store, now: 0)
    let r = await over.signOut()
    expectEqual(r.revoked, ["ep-local"])
    expectEqual(r.pending, [])
  }
}
