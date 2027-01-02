import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct EndpointDiscoveryClientTests {
  private func harness(client kind: ClientKind = .native, login: [String] = ["ep-local", "ep-cloud", "ep-proxy"]) async throws -> DiscoveryCaseRunner.Harness {
    let world = try FakeDiscoveryWorld(spec: DiscoveryFixtures.world())
    let client = EndpointDiscoveryClient(kind: kind, user: "u1", transport: world, verifier: FakeCrypto(), now: 0)
    let h = DiscoveryCaseRunner.Harness(world: world, client: client, user: "u1")
    _ = await h.enrol(via: kind == .web ? "ep-cloud" : "ep-local", deployment: "D1")
    for ep in login {
      _ = h.signIn(ep)
    }
    return h
  }

  @Test func `a client rebuilt from the encoded store resumes with its sessions, cursors, drafts and attempts`() async throws {
    let h = try await harness()
    await h.advance(2)
    h.world.instances["L1"]?.events = ["e1", "e2"]
    await h.advance(2)
    h.client.saveDraft(id: "d1", text: "hello")
    h.world.outcomes["a1"] = ["lost_response"]
    _ = await h.client.send(attempt: "a1", draft: "d1")
    let before = h.client.snapshot()
    let data = try JSONEncoder().encode(h.client.store)
    let restored = try JSONDecoder().decode(DiscoveryStore.self, from: data)
    expectEqual(restored, h.client.store)
    let again = EndpointDiscoveryClient(kind: .native, user: "u1", transport: h.world, verifier: FakeCrypto(), store: restored, now: h.world.now)
    let after = again.snapshot()
    expectEqual(after.state, .probing)
    expectNil(after.active)
    expectEqual(after.cursors, before.cursors)
    expectEqual(after.drafts, ["d1"])
    expectEqual(after.attempts["a1"]?.state, .ambiguous)
    expectEqual(after.sessions["ep-local"] ?? nil, .login)
    expectEqual(after.catalogue.version, 1)
    h.world.tick()
    await again.tick(now: h.world.now)
    expectEqual(again.snapshot().active, "ep-local")
  }

  @Test func `a sign-out that could not reach an endpoint is kept in the store and delivered later`() async throws {
    let h = try await harness(login: ["ep-local"])
    await h.advance(2)
    h.world.endpoints["ep-cloud"]?.mode = "blackhole"
    let r = await h.client.signOut()
    expectEqual(r.pending, ["ep-cloud"])
    expectEqual(h.client.store.pendingRevocations.map(\.endpoint), ["ep-cloud"])
    expectTrue(h.client.store.sessions.isEmpty)
    let restored = try JSONDecoder().decode(DiscoveryStore.self, from: JSONEncoder().encode(h.client.store))
    expectEqual(restored.pendingRevocations.count, 1)
  }

  @Test(arguments: [("session_revoked", true), ("credential_revoked", true), ("unauthenticated", false)])
  func `a probe answered revoked is kept until the caller has acted on it; a plain 401 is not one`(
    answer: (code: String, revoked: Bool)
  ) async throws {
    let h = try await harness(login: ["ep-local", "ep-cloud"])
    await h.advance(2)
    expectEqual(h.client.snapshot().active, "ep-local")
    expectFalse(h.client.revocationSeen)
    h.world.unknownSessionCode = answer.code
    h.world.instances["C1"]?.sessions = [:]
    await h.advance(40)
    expectEqual(h.client.revocationSeen, answer.revoked)
    let restored = try JSONDecoder().decode(DiscoveryStore.self, from: JSONEncoder().encode(h.client.store))
    expectEqual(restored.revocationSeen == true, answer.revoked, "kept over a restart")
    h.client.clearRevocationSeen()
    expectFalse(h.client.revocationSeen)
  }

  @Test(arguments: [("session_revoked", true), ("unauthenticated", false)])
  func `the active endpoint's stream answered revoked is kept as a probe's is`(answer: (code: String, revoked: Bool)) async throws {
    let h = try await harness(login: ["ep-local"])
    await h.advance(2)
    let local = try unwrap(h.client.endpoints["ep-local"])
    expectNotNil(h.client.store.cursors[local.instance], "the stream is followed")
    h.world.unknownSessionCode = answer.code
    h.world.instances["L1"]?.sessions = [:]
    await h.client.pollStream(local)
    expectNil(h.client.store.sessions["ep-local"])
    expectEqual(h.client.revocationSeen, answer.revoked)
  }

  @Test func `a return needs the hold-down on the endpoint it is leaving, to the second`() async throws {
    let h = try await harness()
    await h.advance(100)
    let c = h.client
    expectEqual(c.snapshot().active, "ep-local")
    c.active = "ep-cloud"
    c.activeSince = c.now
    await c.decide()
    expectEqual(c.active, "ep-cloud", "just arrived: no return yet")
    c.activeSince = c.now - 59
    await c.decide()
    expectEqual(c.active, "ep-cloud", "one second short")
    c.activeSince = c.now - 60
    await c.decide()
    expectEqual(c.active, "ep-local")
  }

  @Test func `a loss counts as early up to the second`() async throws {
    let h = try await harness()
    await h.advance(100)
    let c = h.client
    let local = try unwrap(c.endpoints["ep-local"])
    c.activeSince = c.now - 299
    c.lose(local)
    expectEqual(c.unstable["ep-local"], 1, "299 seconds is early")
    c.unstable = [:]
    c.activeSince = c.now - 300
    c.lose(local)
    expectNil(c.unstable["ep-local"], "300 seconds is not")
  }

  @Test func `availability is judged from ten probes and exactly 80 percent is healthy`() async throws {
    let h = try await harness(login: ["ep-local"])
    await h.advance(2)
    let c = h.client
    let e = try unwrap(c.endpoints["ep-local"])
    e.window = Array(repeating: 0, count: 9)
    expectFalse(c.degraded(e), "nine probes are too few to judge")
    e.window = Array(repeating: 0, count: 10)
    expectTrue(c.degraded(e))
    e.window = [1, 1, 1, 1, 1, 1, 1, 1, 0, 0]
    expectFalse(c.degraded(e), "8 of 10 is the limit and passes")
    e.window = [1, 1, 1, 1, 1, 1, 1, 0, 0, 0]
    expectTrue(c.degraded(e))
    e.status = .down
    expectFalse(c.degraded(e), "only an endpoint that is up can be degraded")
  }

  @Test func `a send needs a draft, a check needs an ambiguous attempt it can reach, a new attempt needs the old one`() async throws {
    let h = try await harness()
    await h.advance(2)
    let c = h.client
    h.world.outcomes["a0"] = ["ok"]
    let noDraft = await c.send(attempt: "a0", draft: "none")
    expectEqual(noDraft, DiscoverySendResult(posted: false, reason: "no_draft"))
    c.saveDraft(id: "d1", text: "x")
    h.world.outcomes["a1"] = ["ok"]
    let accepted = await c.send(attempt: "a1", draft: "d1")
    expectEqual(accepted.state, .accepted)
    let notAmbiguous = await c.recheck(attempt: "a1")
    expectEqual(notAmbiguous, RecheckResult(rechecked: false, reason: "not_ambiguous"))
    let unknown = await c.recheck(attempt: "nope")
    expectEqual(unknown, RecheckResult(rechecked: false, reason: "not_ambiguous"))
    h.world.outcomes["a2"] = ["lost_response"]
    let lost = await c.send(attempt: "a2", draft: "d1")
    expectEqual(lost.state, .ambiguous)
    c.store.sessions["ep-local"] = nil
    c.store.sessions["ep-proxy"] = nil
    let unreachable = await c.recheck(attempt: "a2")
    expectEqual(unreachable, RecheckResult(rechecked: false, reason: "instance_unreachable"))
    let missing = await c.newAttempt("a3", draft: "d1", replaces: "nope")
    expectEqual(missing, DiscoverySendResult(posted: false, reason: "no_such_attempt"))
  }

  @Test func `a check answered 200 with the attempt the endpoint holds ends accepted`() async throws {
    let h = try await harness()
    await h.advance(2)
    h.client.saveDraft(id: "d1", text: "x")
    h.world.outcomes["a1"] = ["lost_response", "held"]
    let lost = await h.client.send(attempt: "a1", draft: "d1")
    expectEqual(lost.state, .ambiguous)
    let check = await h.client.recheck(attempt: "a1")
    expectTrue(check.rechecked)
    expectEqual(check.send, DiscoverySendResult(posted: true, state: .accepted))
    expectEqual(h.client.store.attempts.first { $0.id == "a1" }?.state, .accepted)
  }

  @Test func `only 400, 403, 404, 409 and 422 are definite refusals`() {
    expectEqual(definiteSendRefusals, [400, 403, 404, 409, 422])
  }

  @Test func `a web client never uses a pinned endpoint of whatever kind, and a native client does`() async throws {
    let web = try await harness(client: .web, login: ["ep-cloud"])
    let cloud = try unwrap(web.client.endpoints["ep-cloud"])
    expectFalse(web.client.unsupported(cloud))
    cloud.tls = EndpointTLS(mode: "pinned_spki", pins: ["x"])
    expectTrue(web.client.unsupported(cloud))
    let native = try await harness()
    try expectFalse(native.client.unsupported(unwrap(native.client.endpoints["ep-local"])))
  }

  @Test func `the profile's parameters are the reference values`() {
    let p = DiscoveryParameters.reference
    expectEqual([p.probeInterval, p.downAfter, p.upAfter, p.holdDown, p.holdDownMax, p.exchangedSessionMax], [15, 3, 3, 60, 900, 43200])
    expectEqual(EndpointKind.allCases.map(\.rank), [0, 1, 2])
  }
}
