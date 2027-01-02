/// The endpoint a client was invited through: the Deployment it names, one origin to fetch the first catalogue from and the invite
/// token, if the invitation carried one.
///
/// The token is presented on the bootstrap catalogue fetch only and is not kept: the client does not store the invitation, so the
/// token never reaches the discovery store or its archive. The descriptions redact it.
public struct Invitation: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var deploymentId: String
  public var bootstrap: EndpointRef
  public var inviteToken: String?
  /// The Deployment's genesis public key when the invitation names it (a Deployment with a given id); nil otherwise.
  public var genesisKey: String?
  public init(deploymentId: String, bootstrap: EndpointRef, inviteToken: String? = nil, genesisKey: String? = nil) {
    self.deploymentId = deploymentId
    self.bootstrap = bootstrap
    self.inviteToken = inviteToken
    self.genesisKey = genesisKey
  }

  public var description: String {
    "Invitation(\(deploymentId), \(bootstrap.origin), genesis: \(genesisKey ?? "none"), token: \(inviteToken == nil ? "none" : "<redacted>"))"
  }

  public var debugDescription: String {
    description
  }

  public var customMirror: Mirror {
    Mirror(self, children: ["deploymentId": deploymentId, "bootstrap": bootstrap, "genesisKey": genesisKey ?? "none", "inviteToken": inviteToken == nil ? "none" : "<redacted>"])
  }
}

public struct EnrolmentResult: Sendable, Equatable {
  public var accepted: Bool
  public var version: Int?
  public var reason: String?
  public init(accepted: Bool, version: Int?, reason: String?) {
    self.accepted = accepted
    self.version = version
    self.reason = reason
  }
}

public struct CatalogueRefresh: Sendable, Equatable {
  public var version: Int?
  public var error: String?
}

/// What the client knows about one configured endpoint while it runs.
final class EndpointRuntime {
  let id: String
  var status: EndpointStatus = .unknown
  var kind = ""
  var instance = ""
  var origin = ""
  var tls = EndpointTLS(mode: "public_ca", pins: [])
  var instanceKey = ""
  var rtt = 0
  var fails = 0
  var oks = 0
  var upSince: Int?
  var window: [Int] = []
  var next: Int
  var lastProven = 0
  var idScope = "deployment"
  var probeCount = 0
  var exchangeNext = 0

  init(id: String, next: Int) {
    self.id = id
    self.next = next
  }

  var ref: EndpointRef {
    EndpointRef(id: id, origin: origin)
  }

  var endpointKind: EndpointKind? {
    EndpointKind(rawValue: kind)
  }
}

/// Selects among the endpoints of a Deployment's catalogue, proves each one, holds a session per endpoint, switches with hysteresis,
/// reconciles events and handles sends. All time is whole seconds given by the caller; all network is behind `EndpointTransport`.
/// Not thread safe: drive it from one task at a time.
public final class EndpointDiscoveryClient {
  public let kind: ClientKind
  public let user: String
  public let parameters: DiscoveryParameters
  let transport: any EndpointTransport
  let verifier: any DiscoveryVerifier
  let checker: CatalogueChecker

  /// What survives a restart. The caller persists it after each input.
  public internal(set) var store: DiscoveryStore
  public internal(set) var now: Int

  // Volatile state, rebuilt by `restart()` from the store.
  var endpoints: [String: EndpointRuntime] = [:]
  var order: [String] = []
  var active: String?
  var activeSince = 0
  var lastActive: String?
  var state: ClientState = .notEnrolled
  var catalogue: EndpointCatalogue?
  var catalogueError: String?
  var unstable: [String: Int] = [:]
  var refused: [String: String] = [:]
  var exchangeErrors: [String] = []
  var cacheFrom: String?
  var cacheState = "fresh"
  var cacheInstance: String?
  var streamInstance: String?
  var streamResumed: String?
  var streamResync = false
  var picked = false
  var hadNone = false
  var allDownRounds = 0
  var probedUp: [EndpointRuntime] = []
  var switchLog: [String] = []
  var navigations: [String] = []
  var handoff: Handoff?
  var notice: String?

  public init(
    kind: ClientKind, user: String, transport: any EndpointTransport, verifier: any DiscoveryVerifier,
    store: DiscoveryStore = DiscoveryStore(), parameters: DiscoveryParameters = .reference, now: Int
  ) {
    self.kind = kind
    self.user = user
    self.transport = transport
    self.verifier = verifier
    self.parameters = parameters
    checker = CatalogueChecker(verifier: verifier, parameters: parameters)
    self.store = store
    self.now = now
    boot()
  }

  /// Rebuilds the volatile state from the store, as after a restart of the app. The switch log and the navigations are kept as a record.
  public func restart() {
    boot()
  }

  private func boot() {
    endpoints = [:]
    order = []
    active = nil
    state = store.catalogue == nil ? .notEnrolled : .probing
    handoff = nil
    notice = nil
    catalogueError = nil
    unstable = [:]
    refused = [:]
    exchangeErrors = []
    cacheFrom = nil
    cacheState = "fresh"
    cacheInstance = nil
    streamInstance = nil
    streamResumed = nil
    streamResync = false
    picked = false
    hadNone = false
    catalogue = nil
    if let held = store.catalogue { adopt(held) }
  }

  // MARK: Catalogue

  /// Enrols from an invitation: the first catalogue is accepted only if the invitation's genesis key, or else the Deployment id, proves its genesis key.
  public func enrol(_ invitation: Invitation) async -> EnrolmentResult {
    let r = await transport.catalogue(from: invitation.bootstrap, entitlement: .invitation(token: invitation.inviteToken))
    guard let doc = r.body else { return EnrolmentResult(accepted: false, version: nil, reason: r.failure == .malformed ? "malformed" : "unreachable") }
    if let why = checker.refusal(doc, trust: .invitation(deploymentId: invitation.deploymentId, genesisKey: invitation.genesisKey), now: now) {
      return EnrolmentResult(accepted: false, version: nil, reason: why.rawValue)
    }
    store.pinned = PinnedRoot(deploymentId: doc.deploymentId, rootKey: doc.rootKey, version: doc.version, digests: [doc.form: verifier.digest(of: doc)])
    state = .probing
    store.catalogue = doc
    adopt(doc)
    return EnrolmentResult(accepted: true, version: doc.version, reason: nil)
  }

  func adopt(_ doc: EndpointCatalogue) {
    catalogue = doc
    var keep: [String: EndpointRuntime] = [:]
    var keepOrder: [String] = []
    let revoked = Set(doc.revokedInstances)
    for e in doc.endpoints where !revoked.contains(e.instanceId) {
      let rt = endpoints[e.id] ?? EndpointRuntime(id: e.id, next: now)
      rt.kind = e.kind
      rt.instance = e.instanceId
      rt.origin = e.origin
      rt.tls = e.tls
      rt.instanceKey = e.instanceKey
      rt.rtt = e.rttHintMs ?? 0
      if keep[e.id] == nil { keepOrder.append(e.id) }
      keep[e.id] = rt
    }
    // A public-form catalogue never removes a held entry that only the full form carries.
    if doc.form == "public" {
      for id in order {
        guard keep[id] == nil, let e = endpoints[id], CatalogueEndpoint.isPrivateEntry(origin: e.origin, tls: e.tls), !revoked.contains(e.instance) else { continue }
        keep[id] = e
        keepOrder.append(id)
      }
    }
    for id in order where keep[id] == nil {
      store.sessions[id] = nil
      if active == id {
        active = nil
        state = .probing
      }
    }
    endpoints = keep
    order = keepOrder
  }

  var ordered: [EndpointRuntime] {
    order.compactMap { endpoints[$0] }
  }

  /// Asks an endpoint that is up for its catalogue. A manual refresh calls this.
  public func refreshCatalogue() async -> CatalogueRefresh {
    if let src = ordered.first(where: { $0.status == .up }) { await fetchCatalogue(from: src) }
    return CatalogueRefresh(version: catalogue?.version, error: catalogueError)
  }

  func fetchCatalogue(from src: EndpointRuntime) async {
    let entitlement = store.sessions[src.id].map { CatalogueEntitlement.session($0.sid) } ?? .none
    let r = await transport.catalogue(from: src.ref, entitlement: entitlement)
    guard let doc = r.body, var pin = store.pinned else { return }
    if let why = checker.refusal(doc, trust: .pinned(pin), now: now) {
      catalogueError = why.rawValue
      return
    }
    catalogueError = nil
    pin.rootKey = doc.rootKey
    let digest = verifier.digest(of: doc)
    if doc.version == pin.version { pin.digests[doc.form] = digest } else { pin.digests = [doc.form: digest] }
    pin.version = doc.version
    store.pinned = pin
    store.catalogue = doc
    adopt(doc)
  }

  func catalogueState() -> CatalogueState {
    guard let cat = catalogue else { return .none }
    if now < cat.expiresAt { return .valid }
    return now < cat.expiresAt + parameters.catalogueGrace ? .stale : .dead
  }

  // MARK: Inputs of time and network

  /// One step of time. `now` is the caller's clock in seconds; the client probes, decides, exchanges, polls and retries.
  public func tick(now: Int) async {
    self.now = now
    maintain()
    guard catalogue != nil, catalogueState() != .dead else { return }
    let anyUp = ordered.contains { $0.status == .up }
    let interval = anyUp ? parameters.probeInterval : min(parameters.probeBackoffMax, parameters.probeInterval << min(allDownRounds, 10))
    var ran = false
    probedUp = []
    for e in ordered {
      if endpoints[e.id] !== e { continue }
      if unsupported(e) {
        e.status = .unsupported
        continue
      }
      if self.now < e.next { continue }
      e.next = self.now + interval
      e.probeCount += 1
      ran = true
      await probe(e)
    }
    if ran { allDownRounds = ordered.contains { $0.status == .up } ? 0 : allDownRounds + 1 }
    // A session held for an endpoint that is not the active one is checked after every probe of the round,
    // so a catalogue learnt in the round has been applied first.
    for e in probedUp where e.id != active && hasSession(e) {
      await validateSession(e)
    }
    if active != nil { await watchActive() }
    if let a = active, self.now - activeSince >= parameters.stableReset { unstable[a] = 0 }
    await decide()
    await standingSet()
    if let a = active, state == .connected, let e = endpoints[a] { await pollStream(e) }
    await attemptTimers()
    await retryRevocations()
  }

  /// The clock moved by more than a tick (a sleep, a wake): every endpoint is probed at once and its history is dropped.
  public func clockJumped(to newNow: Int) {
    now = newNow
    for e in ordered {
      e.next = now
      e.window = []
    }
    maintain()
    if let a = active, let e = endpoints[a], !hasSession(e) { state = .needsSignin }
  }

  /// The network changed: every endpoint is probed again at once.
  public func networkChanged() {
    for e in ordered {
      e.next = now
    }
  }

  func maintain() {
    if catalogue != nil, catalogueState() == .dead {
      active = nil
      state = .catalogueDead
    }
  }

  // MARK: Probing

  /// A web client never probes or uses a Local Backend, nor any endpoint that needs a pinned key.
  func unsupported(_ e: EndpointRuntime) -> Bool {
    kind == .web && (!(e.endpointKind?.webCanUse ?? false) || e.tls.isPinned)
  }

  func probe(_ e: EndpointRuntime) async {
    let nonce = "n\(now)-\(e.id)"
    let r = await transport.identity(from: e.ref, nonce: nonce)
    // A 429 is no answer: it counts no failure for an endpoint that is up (it stays up), and neither proves nor fails one that is not.
    if case let .throttled(retryAfter)? = r.failure {
      e.next = now + retryAfter
      // Bounded: an endpoint that has given only 429 for longer than the down window is down.
      if e.status == .up, now - e.lastProven > parameters.throttleDownAfter {
        e.status = .down
        e.upSince = nil
        e.oks = 0
      }
      return
    }
    guard r.failure == nil, let response = r.body else { return probeFailed(e) }
    if e.tls.isPinned, !(response.presentedPin.map { e.tls.pins.contains($0) } ?? false) { return refuse(e, "pin_mismatch") }
    if let why = verifyIdentity(e, response.answer, nonce: nonce) { return refuse(e, why) }
    refused[e.id] = nil
    // An endpoint that advertises a newer catalogue than the one held is asked for it before any credential goes anywhere.
    if let held = catalogue, response.answer.catalogueVersion > held.version {
      await fetchCatalogue(from: e)
      if let after = catalogue, after.version < response.answer.catalogueVersion { return refuse(e, "catalogue_unproven") }
    }
    e.window.append(1)
    if e.window.count > parameters.window { e.window.removeFirst() }
    e.fails = 0
    e.oks += 1
    e.lastProven = now
    e.idScope = response.answer.idScope
    if e.status != .up {
      e.status = .up
      e.upSince = now
      e.oks = 1
    }
    probedUp.append(e)
  }

  /// The first reason an identity answer does not prove the endpoint, or nil when it does.
  func verifyIdentity(_ e: EndpointRuntime, _ b: IdentityAnswer, nonce: String) -> String? {
    guard let pin = store.pinned else { return "deployment_mismatch" }
    if b.deploymentId != pin.deploymentId { return "deployment_mismatch" }
    if b.instanceId != e.instance { return "instance_mismatch" }
    if b.host != CatalogueEndpoint.host(ofOrigin: e.origin) { return "host_mismatch" }
    if b.nonce != nonce { return "nonce_mismatch" }
    if !verifier.verify(signature: b.signature, publicKey: e.instanceKey, message: b.signedPayload) { return "bad_signature" }
    return nil
  }

  func refuse(_ e: EndpointRuntime, _ reason: String) {
    refused[e.id] = reason
    e.status = .refused
    e.fails = 0
    e.oks = 0
    e.upSince = nil
    if active == e.id { lose(e) }
  }

  func probeFailed(_ e: EndpointRuntime) {
    e.window.append(0)
    if e.window.count > parameters.window { e.window.removeFirst() }
    e.fails += 1
    e.oks = 0
    if e.status == .refused { return }
    if e.fails >= parameters.downAfter, e.status != .down {
      e.status = .down
      e.upSince = nil
      if active == e.id { lose(e) }
    }
  }

  /// A session held for an endpoint that is not the active one is checked as the endpoint is probed, so a lost or revoked one is found before it is needed.
  func validateSession(_ e: EndpointRuntime) async {
    guard let s = store.sessions[e.id] else { return }
    let r = await transport.checkSession(at: e.ref, sessionId: s.sid)
    if r.status == 401 { dropSession(e, code: r.code) }
  }

  /// The endpoint no longer knows the session. When its code says the session or credential was revoked, that is kept until the caller
  /// has purged the account's offline store (`clearRevocationSeen`): with the session gone, no later read would be told.
  private func dropSession(_ e: EndpointRuntime, code: String?) {
    store.sessions[e.id] = nil
    if let code, OfflineCache.revocationCodes.contains(code) { store.revocationSeen = true }
  }

  /// Whether a session was found revoked and the caller has not acted on it yet. It survives a restart with the store.
  public var revocationSeen: Bool {
    store.revocationSeen == true
  }

  public func clearRevocationSeen() {
    store.revocationSeen = nil
  }

  func watchActive() async {
    // A refused or closed connection is seen at once; a path that merely stops answering is seen by the probes.
    guard let a = active, let e = endpoints[a] else { return }
    if await transport.connectionRefused(at: e.ref) { failHard(e) }
  }

  func failHard(_ e: EndpointRuntime) {
    e.status = .down
    e.upSince = nil
    e.fails = parameters.downAfter
    e.oks = 0
    lose(e)
  }

  // MARK: Choice

  func availabilityIsLow(_ e: EndpointRuntime) -> Bool {
    guard e.window.count >= parameters.windowMin else { return false }
    return e.window.reduce(0, +) * parameters.degradedBelowDenominator < e.window.count * parameters.degradedBelowNumerator
  }

  func degraded(_ e: EndpointRuntime) -> Bool {
    e.status == .up && availabilityIsLow(e)
  }

  func hasSession(_ e: EndpointRuntime) -> Bool {
    guard let s = store.sessions[e.id] else { return false }
    return s.expires > now
  }

  /// Local before cloud before proxy; a degraded endpoint after every healthy one; then round trip, the one in use, the id.
  func rank(_ candidates: [EndpointRuntime]) -> [EndpointRuntime] {
    let sessioned = candidates.filter(hasSession)
    let pool = sessioned.isEmpty ? candidates : sessioned
    return pool.sorted { a, b in
      let da = degraded(a) ? 1 : 0
      let db = degraded(b) ? 1 : 0
      if da != db { return da < db }
      let ka = a.endpointKind?.rank ?? 9
      let kb = b.endpointKind?.rank ?? 9
      if ka != kb { return ka < kb }
      if a.rtt != b.rtt { return a.rtt < b.rtt }
      if (a.id == active) != (b.id == active) { return a.id == active }
      return a.id < b.id
    }
  }

  func holdFor(_ e: EndpointRuntime) -> Int {
    min(parameters.holdDownMax, parameters.holdDown << min(unstable[e.id] ?? 0, 20))
  }

  var attemptsPosting: Bool {
    store.attempts.contains { $0.state == .posting }
  }

  func lose(_ e: EndpointRuntime) {
    if now - activeSince < parameters.earlyFailure { unstable[e.id, default: 0] += 1 }
    for i in store.attempts.indices where store.attempts[i].state == .posting {
      store.attempts[i].state = .ambiguous
    }
    active = nil
    state = .probing
  }

  func switchTo(_ e: EndpointRuntime, _ why: String) async {
    let prev = lastActive
    active = e.id
    activeSince = now
    lastActive = e.id
    switchLog.append("\(why):\(e.id)")
    await connectStream(e)
    if kind == .web, let prev, prev != e.id {
      navigations.append("\(prev)>\(e.id)")
      notice = "endpoint_changed:\(e.id)"
      handoff = Handoff(
        contract: catalogue?.contract ?? "", deploymentId: store.pinned?.deploymentId ?? "", from: prev, to: e.id,
        drafts: store.drafts.map { Handoff.Draft(id: $0.id, text: $0.text) },
        attempts: Dictionary(uniqueKeysWithValues: store.attempts.map { ($0.id, Handoff.Attempt(state: $0.state, instance: $0.instance)) })
      )
    }
    if let held = cacheInstance, held != e.instance {
      cacheFrom = held
      cacheState = e.idScope == "deployment" ? "merge_by_id" : "unproven"
    }
    cacheInstance = e.instance
    state = hasSession(e) ? .connected : .needsSignin
  }

  func decide() async {
    let candidates = ordered.filter { $0.status == .up }
    if candidates.isEmpty {
      if active == nil {
        if state != .notEnrolled { state = .noEndpoint }
        if picked { hadNone = true }
      }
      return
    }
    let ranked = rank(candidates)
    guard let a = active, let cur = endpoints[a] else {
      let why = !picked ? "initial" : hadNone ? "recover" : "failover"
      picked = true
      hadNone = false
      await switchTo(ranked[0], why)
      return
    }
    guard let here = ranked.firstIndex(where: { $0 === cur }) else {
      lose(cur)
      await switchTo(ranked[0], "failover")
      return
    }
    for t in ranked[..<here] {
      if now - activeSince < holdFor(t) { continue }
      guard let upSince = t.upSince, now - upSince >= holdFor(t), t.oks >= parameters.upAfter else { continue }
      if attemptsPosting { continue }
      await switchTo(t, "failback")
      return
    }
  }

  // MARK: Events

  func connectStream(_ e: EndpointRuntime) async {
    guard let s = store.sessions[e.id] else { return }
    let cursor = store.cursors[e.instance]
    var r = await transport.events(at: e.ref, sessionId: s.sid, cursor: cursor)
    streamInstance = e.instance
    streamResumed = cursor != nil && r.status == 200 ? cursor : nil
    streamResync = false
    if r.status == 410 {
      streamResync = true
      r = await transport.events(at: e.ref, sessionId: s.sid, cursor: nil)
    }
    guard r.status == 200, let page = r.body else { return }
    if page.snapshot { store.cursors[e.instance] = page.latest ?? "@start" }
    for ev in page.events {
      store.cursors[e.instance] = ev
    }
  }

  func pollStream(_ e: EndpointRuntime) async {
    guard let s = store.sessions[e.id], let cursor = store.cursors[e.instance] else { return }
    let r = await transport.events(at: e.ref, sessionId: s.sid, cursor: cursor)
    if r.status == 401 {
      dropSession(e, code: r.code)
      state = .needsSignin
      return
    }
    if r.status == 200, let page = r.body { for ev in page.events {
      store.cursors[e.instance] = ev
    } }
  }

  /// A request path the client would send; nothing outside the published routes is ever requested.
  public func checkRequest(path: String) -> RouteRefusal? {
    RouteGuard.refusal(forPath: path)
  }
}
