import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// Endpoint discovery as the join flow sees it: it enrols, chooses and records sessions.
/// The real runner is tested in the package against its fake world; this one stands in for
/// it, with one synthetic Backend per endpoint host behind the model.
final class FakeDiscoveryDriver: DeploymentDiscoveryDriving, @unchecked Sendable {
  private let lock = NSLock()
  private var _enrolled: [Invitation] = []
  private var _recorded: [(endpoint: String, sid: String, expires: Int)] = []
  private var _left = 0
  private var _cleared = 0
  private var _revoked = false
  /// Seen once a step has run since the revocation, as a probe sees it.
  private var _revocationSeen = false
  private var chosen: DiscoveredEndpoint?
  private let onEnrol: DiscoveredEndpoint?
  private let refusal: String?
  private let previouslyEnrolled: String?

  init(choosing: DiscoveredEndpoint?, refusal: String? = nil, previouslyEnrolled: String? = nil) {
    onEnrol = choosing
    self.refusal = refusal
    self.previouslyEnrolled = previouslyEnrolled
    if previouslyEnrolled != nil { chosen = choosing }
  }

  var enrolled: [Invitation] {
    lock.withLock { _enrolled }
  }

  var recorded: [(endpoint: String, sid: String, expires: Int)] {
    lock.withLock { _recorded }
  }

  /// How many revocations were reported as acted on.
  var cleared: Int {
    lock.withLock { _cleared }
  }

  var left: Int {
    lock.withLock { _left }
  }

  func enrol(_ invitation: Invitation) async -> EnrolmentResult {
    lock.withLock {
      _enrolled.append(invitation)
      if let refusal { return EnrolmentResult(accepted: false, version: nil, reason: refusal) }
      chosen = onEnrol
      return EnrolmentResult(accepted: true, version: 1, reason: nil)
    }
  }

  func step(now _: Int) async -> DiscoveredEndpoint? {
    lock.withLock {
      if _revoked { (_revoked, _revocationSeen) = (false, true) }
      return chosen
    }
  }

  func recordSession(endpoint: String, sid: String, expires: Int) async -> DiscoveredEndpoint? {
    lock.withLock {
      _recorded.append((endpoint, sid, expires))
      if chosen?.endpointId == endpoint {
        chosen?.sessionId = sid
        chosen?.sessionExpires = expires
      }
      return chosen
    }
  }

  func enrolledDeployment() async -> String? {
    previouslyEnrolled
  }

  /// A probe was answered `session_revoked`: the session is gone from the choice, as the runner drops it.
  func revokeSession(keepingChoice: Bool = false) {
    lock.withLock {
      _revoked = true
      if !keepingChoice { chosen = nil }
    }
  }

  func revocationSeen() async -> Bool {
    lock.withLock { _revocationSeen }
  }

  func clearRevocationSeen() async {
    lock.withLock {
      _revocationSeen = false
      _cleared += 1
    }
  }

  func leave() async {
    lock.withLock {
      _left += 1
      chosen = nil
    }
  }
}

@Suite("Joining a MECON Deployment", .serialized)
@MainActor
struct DeploymentJoinTests {
  /// Synthetic.
  private static let deployment = "dep_00112233445566778899aabbccddeeff"
  /// Synthetic.
  private static let token = "SyntheticInviteToken_0123456789"
  private static let link =
    "https://mecon.cloud/join#v=1&d=\(deployment)&o=https%3A%2F%2Fcloud.example.invalid&i=\(token)"
  private let manualURL = URL(string: "https://manual.example.invalid/api/reader/v1")

  private func endpoint(host: String, session: String? = "synthetic-session") -> DiscoveredEndpoint {
    DiscoveredEndpoint(deploymentId: Self.deployment, endpointId: "ep-cloud", instanceId: "i-cloud", origin: "https://\(host)",
                       kind: .cloud, idScope: "deployment", sessionId: session, sessionExpires: session == nil ? nil : 2_000_000_000)
  }

  /// A model whose manual account talks to `manual`, and whose discovered accounts talk to
  /// the backend of the endpoint's host with `cookie` as the session the account holds.
  private func makeModel(manual: FakeBackend = FakeBackend(), endpoints: [String: FakeBackend],
                         cookie: String? = nil, offlineCache: OfflineCache? = nil) throws -> MeconBackendModel {
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = try ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: #require(manualURL)),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: manual, eventTransport: manual) }
    )
    return MeconBackendModel(account: account, discoveredAccount: { endpoint, url in
      let backend = endpoints[url.host ?? ""] ?? FakeBackend(signedIn: false)
      let held = endpoint.sessionId ?? cookie
      let store = InMemorySessionCookieStore(initial: held.map { SessionCookie(value: $0) })
      return ReaderAccount(
        endpointStore: InMemoryEndpointStore(initial: url), cookieStores: { _ in store },
        makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
      )
    }, offlineCache: offlineCache)
  }

  private func makeJoin(_ model: MeconBackendModel, _ driver: FakeDiscoveryDriver, made: JoinCounter? = nil) -> DeploymentJoin {
    let join = DeploymentJoin(model: model) {
      made?.add()
      return driver
    }
    join.stepInterval = .milliseconds(10)
    join.now = { 1000 }
    return join
  }

  private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  @Test
  func `the Deployment's offline cache is kept per Deployment and purged on leaving it`() async throws {
    let cache = OfflineCacheTestWorld()
    let model = try makeModel(endpoints: ["cloud.example.invalid": FakeBackend()], offlineCache: cache.cache)
    let join = makeJoin(model, FakeDiscoveryDriver(choosing: endpoint(host: "cloud.example.invalid")))
    #expect(await join.join(text: Self.link))
    try await waitUntil("signed in at the endpoint") { model.snapshot?.scope.host == "cloud.example.invalid" }
    let scope = OfflineCacheScope.deployment(Self.deployment, userID: "usr_synthetic_alice")
    #expect(model.offlineScope == scope, "one store for the Deployment, whichever endpoint serves it")
    try await cache.waitUntilHeld(scope, model: model)

    await join.leave()
    await model.settleOfflineCache()
    #expect(try cache.holds(scope) == false)
    #expect(model.offlineScope != scope)
  }

  @Test
  func `a session a probe finds revoked purges the Deployment's store and remembered account`() async throws {
    let cache = OfflineCacheTestWorld()
    let model = try makeModel(endpoints: ["cloud.example.invalid": FakeBackend()], offlineCache: cache.cache)
    let driver = FakeDiscoveryDriver(choosing: endpoint(host: "cloud.example.invalid"))
    let join = makeJoin(model, driver)
    #expect(await join.join(text: Self.link))
    try await waitUntil("signed in at the endpoint") { model.snapshot?.scope.host == "cloud.example.invalid" }
    let scope = OfflineCacheScope.deployment(Self.deployment, userID: "usr_synthetic_alice")
    try await cache.waitUntilHeld(scope, model: model)
    #expect(try await cache.cache.rememberedAccount(namespace: scope.namespace) == scope)

    // The endpoint is no longer chosen and its session was revoked.
    driver.revokeSession()
    try await waitUntil("acted on") { driver.cleared == 1 && model.discovery?.endpoint == nil }
    await model.settleOfflineCache()
    #expect(try cache.files.names().isEmpty)
    #expect(try cache.keys.names().isEmpty, "the account is not remembered and no purge is owed")
    #expect(model.snapshot == nil)
    #expect(model.offlineAccount == nil)
    await join.leave()
  }

  @Test
  func `a standby endpoint's revoked session empties the store while the signed-in one goes on`() async throws {
    let cache = OfflineCacheTestWorld()
    let model = try makeModel(endpoints: ["cloud.example.invalid": FakeBackend()], offlineCache: cache.cache)
    let driver = FakeDiscoveryDriver(choosing: endpoint(host: "cloud.example.invalid"))
    let join = makeJoin(model, driver)
    #expect(await join.join(text: Self.link))
    try await waitUntil("history read") { model.snapshot?.isHistoryLoaded("conv_1") == true }
    let scope = OfflineCacheScope.deployment(Self.deployment, userID: "usr_synthetic_alice")
    try await cache.waitUntilHeld(scope, model: model)
    let key = try cache.keys.read(name: cache.cache.storageName(for: scope))

    driver.revokeSession(keepingChoice: true)
    try await waitUntil("acted on") { driver.cleared == 1 }
    try await cache.waitUntilHeld(scope, model: model)
    #expect(try cache.keys.read(name: cache.cache.storageName(for: scope)) != key, "a new store, under a new key")
    #expect(model.snapshot != nil, "still signed in at the endpoint in use")
    #expect(model.offlineScope == scope)
    await join.leave()
  }

  @Test
  func `an invitation enrols through discovery and the account follows the endpoint it chooses`() async throws {
    let cloud = FakeBackend()
    let model = try makeModel(endpoints: ["cloud.example.invalid": cloud])
    let driver = FakeDiscoveryDriver(choosing: endpoint(host: "cloud.example.invalid"))
    let join = makeJoin(model, driver)

    #expect(await join.join(text: "  \(Self.link)\n"))
    #expect(join.errorText == nil)
    #expect(join.phase == .joined(deploymentID: Self.deployment))
    let invitation = try #require(driver.enrolled.first)
    #expect(driver.enrolled.count == 1)
    #expect(invitation.deploymentId == Self.deployment)
    #expect(invitation.bootstrap.origin == "https://cloud.example.invalid", "the origin of the o field, not of the link")
    #expect(invitation.inviteToken == Self.token, "the token goes to the bootstrap fetch")

    try await waitUntil("following the chosen endpoint") { model.discovery?.endpoint?.endpointId == "ep-cloud" }
    #expect(model.discovery?.deploymentID == Self.deployment)
    try await waitUntil("signed in at the endpoint") { model.snapshot?.scope.host == "cloud.example.invalid" }
    #expect(model.endpoint?.host == "cloud.example.invalid")
    #expect(!"\(join.phase)".contains(Self.token))

    // Another invitation while joined is refused: leaving is the user's own step.
    #expect(await join.join(text: Self.link) == false)
    #expect(join.errorText == L10n.Settings.MeconBackend.Join.alreadyJoined)
    #expect(driver.enrolled.count == 1)
    #expect(join.phase == .joined(deploymentID: Self.deployment))

    await join.leave()
    #expect(driver.left == 1)
    #expect(join.phase == .idle)
    #expect(model.discovery == nil)
    #expect(model.endpoint == manualURL, "back to the single-endpoint account")
  }

  @Test
  func `a refused invitation shows its reason and starts nothing`() async throws {
    let model = try makeModel(endpoints: [:])
    let driver = FakeDiscoveryDriver(choosing: nil)
    let made = JoinCounter()
    let join = makeJoin(model, driver, made: made)
    let o = "o=https%3A%2F%2Fcloud.example.invalid"
    let cases: [(String, InvitationRefusal)] = [
      ("http://mecon.cloud/join#v=1&d=\(Self.deployment)&\(o)", .notHttps),
      ("https://mecon.cloud/join#v=1&\(o)", .missingField),
      ("https://mecon.cloud/join#v=1&d=dep_x&\(o)", .badField),
      ("https://mecon.cloud/join#v=1&d=\(Self.deployment)&\(o)&\(o)", .repeatedField),
      ("https://mecon.cloud/join#v=2&d=\(Self.deployment)&\(o)", .unsupportedVersion),
      ("https://mecon.cloud/join#v=1&x=" + String(repeating: "a", count: 2100), .tooLong),
      ("https://mecon.cloud/join#v=1&d=\(Self.deployment)&o=http%3A%2F%2Fcloud.example.invalid", .badOrigin),
    ]
    var messages = Set<String>()
    for (text, refusal) in cases {
      #expect(await join.join(text: text) == false)
      #expect(join.errorText == DeploymentJoin.message(for: refusal), "\(refusal.rawValue)")
      messages.insert(join.errorText ?? "")
      #expect(join.phase == .idle)
    }
    #expect(messages.count == 7, "each refusal has its own message")
    #expect(made.value == 0, "no discovery store is opened for a refused invitation")
    #expect(driver.enrolled.isEmpty)
    #expect(model.discovery == nil)
  }

  @Test
  func `a catalogue the runner refuses shows its reason and leaves the account as it was`() async throws {
    let model = try makeModel(endpoints: [:])
    let driver = FakeDiscoveryDriver(choosing: nil, refusal: "genesis_mismatch")
    let join = makeJoin(model, driver)
    #expect(await join.join(text: Self.link) == false)
    #expect(join.errorText == L10n.Settings.MeconBackend.Join.Failed.unverified("genesis_mismatch"))
    #expect(join.phase == .idle)
    #expect(model.discovery == nil)

    let unreachable = makeJoin(model, FakeDiscoveryDriver(choosing: nil, refusal: "unreachable"))
    #expect(await unreachable.join(text: Self.link) == false)
    #expect(unreachable.errorText == L10n.Settings.MeconBackend.Join.Failed.unreachable)
  }

  @Test
  func `single-endpoint mode is unchanged and never starts discovery`() async throws {
    let manual = FakeBackend()
    let model = try makeModel(manual: manual, endpoints: [:])
    let made = JoinCounter()
    _ = makeJoin(model, FakeDiscoveryDriver(choosing: nil), made: made)
    await model.loadIfNeeded()
    try await waitUntil("manual snapshot") { model.snapshot?.scope.host == "manual.example.invalid" }
    #expect(await model.useEndpoint("https://other.example.invalid/api/reader/v1"))
    #expect(model.endpoint?.host == "other.example.invalid")
    #expect(model.discovery == nil)
    #expect(model.discoverySessionRecorder == nil)
    #expect(made.value == 0)
    #expect(await model.useEndpoint("http://other.example.invalid/api/reader/v1") == false, "a typed http address is still refused")
  }

  @Test
  func `a sign-in at the discovered endpoint is recorded in the runner, which then carries the session`() async throws {
    let cloud = FakeBackend()
    // No session at the endpoint yet; the user's sign-in there leaves this one in the account.
    let model = try makeModel(endpoints: ["cloud.example.invalid": cloud], cookie: "synthetic-login-session")
    let driver = FakeDiscoveryDriver(choosing: endpoint(host: "cloud.example.invalid", session: nil))
    let join = makeJoin(model, driver)
    #expect(await join.join(text: Self.link))
    try await waitUntil("signed in at the endpoint") { model.snapshot?.scope.host == "cloud.example.invalid" }
    #expect(model.discovery?.endpoint?.sessionId == nil)

    await model.recordDiscoverySignIn()
    let record = try #require(driver.recorded.first)
    #expect(driver.recorded.count == 1)
    #expect(record.endpoint == "ep-cloud")
    #expect(record.sid == "synthetic-login-session")
    #expect(record.expires == Int(ISO8601DateFormatter().date(from: "2030-01-31T00:00:00Z")?.timeIntervalSince1970 ?? 0),
            "the session's own end")
    #expect(model.discovery?.endpoint?.sessionId == "synthetic-login-session", "followed without a switch")
    #expect(model.snapshot?.scope.host == "cloud.example.invalid")

    // Recorded once: the endpoint followed now holds it.
    await model.recordDiscoverySignIn()
    #expect(driver.recorded.count == 1)
    await join.leave()
  }

  @Test
  func `a Deployment joined in an earlier run is followed again at launch`() async throws {
    let cloud = FakeBackend()
    let model = try makeModel(endpoints: ["cloud.example.invalid": cloud])
    let driver = FakeDiscoveryDriver(choosing: endpoint(host: "cloud.example.invalid"), previouslyEnrolled: Self.deployment)
    let join = makeJoin(model, driver)
    await join.resumeIfEnrolled()
    #expect(join.phase == .joined(deploymentID: Self.deployment))
    try await waitUntil("following") { model.discovery?.endpoint?.endpointId == "ep-cloud" }
    #expect(driver.enrolled.isEmpty, "no second enrolment")
    await join.leave()
  }

  @Test
  func `a join that does not resume enrolment leaves an earlier Deployment alone`() async throws {
    let cloud = FakeBackend()
    let model = try makeModel(endpoints: ["cloud.example.invalid": cloud])
    let driver = FakeDiscoveryDriver(choosing: endpoint(host: "cloud.example.invalid"), previouslyEnrolled: Self.deployment)
    let made = JoinCounter()
    let join = makeJoin(model, driver, made: made)
    join.resumesEnrolment = false
    await join.resumeIfEnrolled()
    #expect(made.value == 0, "no discovery driver is made")
    #expect(join.phase == .idle)
    #expect(model.discovery == nil, "nothing is followed")
  }

  @Test
  func `a universal link opens MECON Backend settings and joins through the same flow`() async throws {
    let cloud = FakeBackend()
    let model = try makeModel(endpoints: ["cloud.example.invalid": cloud])
    let driver = FakeDiscoveryDriver(choosing: endpoint(host: "cloud.example.invalid"))
    let join = makeJoin(model, driver)
    var routed: [URL] = []
    let holder = PendingExternalURL { url in
      routed.append(url)
      Task { await join.join(text: url.absoluteString) }
    }
    let appState = AppState()
    let url = try #require(URL(string: Self.link))
    holder.submit(url, appState: appState)
    #expect(routed.isEmpty, "held until launch settles")
    holder.markReady(appState)
    #expect(routed == [url])
    #expect(holder.url == nil)
    #expect(appState.navigation.selectedSetting == .meconBackend)
    #expect(appState.navigation.selectedTab == AppTab.settings.rawValue)
    try await waitUntil("enrolled from the link") { join.phase == .joined(deploymentID: Self.deployment) }
    #expect(driver.enrolled.first?.inviteToken == Self.token)
    try await waitUntil("following") { model.discovery?.endpoint?.endpointId == "ep-cloud" }

    // An https link elsewhere is not an invitation link: it goes to the chat router as before.
    try holder.submit(#require(URL(string: "https://link.example.org/join#v=1&d=\(Self.deployment)")), appState: appState)
    #expect(routed.count == 1)
    await join.leave()
  }

  @Test
  func `only an https link on mecon.cloud under join is an invitation link`() throws {
    let yes = ["https://mecon.cloud/join#v=1", "https://MECON.cloud/join/#v=1", "https://mecon.cloud/join"]
    let no = ["http://mecon.cloud/join#v=1", "https://mecon.cloud/joinx#v=1", "https://mecon.cloud/other#v=1",
              "https://link.example.org/join#v=1", "meshcore://join#v=1", "https://mecon.cloud.example.org/join#v=1"]
    for text in yes {
      #expect(try DeploymentJoin.isInvitationLink(#require(URL(string: text))), "\(text)")
    }
    for text in no {
      #expect(try !DeploymentJoin.isInvitationLink(#require(URL(string: text))), "\(text)")
    }
  }
}

private final class JoinCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func add() {
    lock.withLock { count += 1 }
  }

  var value: Int {
    lock.withLock { count }
  }
}
