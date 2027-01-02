import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct EndpointDiscoveryRunnerTests {
  private func runner(archive: DiscoveryStoreArchive? = nil) throws -> (FakeDiscoveryWorld, EndpointDiscoveryRunner) {
    let world = try FakeDiscoveryWorld(spec: DiscoveryFixtures.world())
    let runner = EndpointDiscoveryRunner(user: "u1", transport: world, verifier: FakeCrypto(), archive: archive, now: 0)
    return (world, runner)
  }

  private func enrol(_ world: FakeDiscoveryWorld, _ runner: EndpointDiscoveryRunner) async throws {
    let origin = try unwrap(world.endpoints["ep-local"]?.origin)
    let r = await runner.enrol(Invitation(
      deploymentId: world.deploymentID("D1"), bootstrap: EndpointRef(id: "ep-local", origin: origin), inviteToken: "SyntheticInviteToken_0123456789"
    ))
    expectTrue(r.accepted)
    for ep in ["ep-local", "ep-cloud"] {
      let s = try unwrap(world.login(ep, user: "u1"))
      await runner.recordSession(endpoint: ep, sid: s.sid, expires: s.expires)
    }
  }

  private func advance(_ world: FakeDiscoveryWorld, _ runner: EndpointDiscoveryRunner, _ seconds: Int) async -> DiscoveredEndpoint? {
    var last: DiscoveredEndpoint?
    for _ in 0..<seconds {
      world.tick()
      last = await runner.step(now: world.now)
    }
    return last
  }

  @Test func `the chosen endpoint carries its origin, instance, Reader API base and live session`() async throws {
    let (world, runner) = try runner()
    let before = await runner.state()
    expectFalse(before.isEnrolled)
    let none = await advance(world, runner, 2)
    expectNil(none, "not enrolled: nothing is chosen")
    try await enrol(world, runner)
    let maybeChosen = await advance(world, runner, 2)
    let chosen = try unwrap(maybeChosen)
    expectEqual(chosen.endpointId, "ep-local")
    expectEqual(chosen.instanceId, "L1")
    expectEqual(chosen.deploymentId, world.deploymentID("D1"))
    expectEqual(chosen.kind, .local)
    expectEqual(chosen.idScope, "deployment")
    expectEqual(chosen.readerBaseURL?.absoluteString, "https://local.example.org/api/reader/v1")
    expectNotNil(chosen.sessionId)
    let state = await runner.state()
    expectEqual(state.deploymentId, world.deploymentID("D1"))
    expectTrue(state.isEnrolled)
  }

  @Test func `a lost endpoint fails over to another instance and the store is saved after each step`() async throws {
    let file = InMemoryDiscoveryBlobStorage()
    let secrets = InMemoryDiscoverySecretItem()
    let (world, runner) = try runner(archive: DiscoveryStoreArchive(file: file, secrets: secrets))
    try await enrol(world, runner)
    let maybeFirst = await advance(world, runner, 2)
    let first = try unwrap(maybeFirst)
    expectEqual(first.endpointId, "ep-local")
    world.instances["L1"]?.up = false
    var now: DiscoveredEndpoint?
    for _ in 0..<120 {
      now = await advance(world, runner, 1)
      if now?.instanceId == "C1" { break }
    }
    let after = try unwrap(now)
    expectEqual(after.endpointId, "ep-cloud")
    expectFalse(after.sharesIDs(with: DiscoveredEndpoint(deploymentId: "other", endpointId: "x", instanceId: "C1", origin: "", kind: nil, idScope: "deployment")))
    expectTrue(after.sharesIDs(with: first), "both instances say their ids are the Deployment's")
    var instanceScoped = first
    instanceScoped.idScope = "instance"
    expectFalse(after.sharesIDs(with: instanceScoped))
    expectTrue(first.sharesIDs(with: instanceScoped), "the same instance always shares its ids")

    let loaded = try DiscoveryStoreArchive(file: file, secrets: secrets).load()
    expectEqual(loaded.status, .restored)
    expectEqual(loaded.store.catalogue?.version, 1)
    expectTrue(Set(["ep-local", "ep-cloud"]).isSubset(of: loaded.store.sessions.keys), "the sessions signed in, and any exchanged, are kept")
    let state = await runner.state()
    expectNil(state.saveError)
  }

  @Test func `an endpoint with no live session is chosen without one, and a recorded session is read back`() async throws {
    let (world, runner) = try runner()
    let origin = try unwrap(world.endpoints["ep-local"]?.origin)
    _ = await runner.enrol(Invitation(deploymentId: world.deploymentID("D1"), bootstrap: EndpointRef(id: "ep-local", origin: origin)))
    let maybeChosen = await advance(world, runner, 2)
    let chosen = try unwrap(maybeChosen)
    expectNil(chosen.sessionId)
    let snapshot = await runner.snapshot()
    expectEqual(snapshot.state, .needsSignin)
    let s = try unwrap(world.login(chosen.endpointId, user: "u1"))
    let after = await runner.recordSession(endpoint: chosen.endpointId, sid: s.sid, expires: s.expires)
    expectEqual(after?.sessionId, s.sid)
    expectEqual(after?.sessionExpires, s.expires)
  }

  @Test func `the state lists the pins of every pinned endpoint of the catalogue, chosen or not`() async throws {
    // cat-v2 lists a pinned LAN endpoint.
    let world = try FakeDiscoveryWorld(spec: DiscoveryFixtures.world(), defaultCatalogue: "cat-v2")
    let runner = EndpointDiscoveryRunner(user: "u1", transport: world, verifier: FakeCrypto(), archive: nil, now: 0)
    let before = await runner.state()
    expectEqual(before.pinsByOrigin, [:])
    try await enrol(world, runner)
    let state = await runner.state()
    var expected: [String: [String]] = [:]
    for e in world.serveCatalogue("ep-local", sid: nil, invitation: true)?.endpoints ?? [] where e.tls.isPinned {
      expected[e.origin, default: []].append(contentsOf: e.tls.pins)
    }
    expectFalse(expected.isEmpty, "the fixture world has a pinned endpoint")
    expectEqual(state.pinsByOrigin, expected)
  }

  @Test func `a revoked session a probe finds is in the state and the saved store until cleared`() async throws {
    let archive = DiscoveryStoreArchive(file: InMemoryDiscoveryBlobStorage(), secrets: InMemoryDiscoverySecretItem())
    let (world, runner) = try runner(archive: archive)
    try await enrol(world, runner)
    _ = await advance(world, runner, 2)
    world.unknownSessionCode = "session_revoked"
    world.instances["C1"]?.sessions = [:]
    _ = await advance(world, runner, 40)
    let seen = await runner.state()
    expectTrue(seen.revocationSeen)
    try expectEqual(archive.load().store.revocationSeen, true)
    await runner.clearRevocationSeen()
    let after = await runner.state()
    expectFalse(after.revocationSeen)
    try expectNil(archive.load().store.revocationSeen)
  }

  @Test func `a non-https origin has no Reader API base`() {
    let e = DiscoveredEndpoint(deploymentId: "d", endpointId: "e", instanceId: "i", origin: "http://example.invalid", kind: .cloud, idScope: "deployment")
    expectNil(e.readerBaseURL)
  }
}
