import Foundation
@testable import MECONReaderAPI

private typealias Crypto = FakeCrypto

/// A made-up world for the conformance cases: the Backends of one or two Deployments, the Proxy path to one of them and the
/// network between them and the client. It is a port of the contract's reference world and talks to the client as an `EndpointTransport`.
/// Single task only; the lock-free state is why it is `@unchecked Sendable`.
final class FakeDiscoveryWorld: EndpointTransport, @unchecked Sendable {
  static let contractVersion = "1.0.0-draft.5"
  static let staleLimit = 3600

  final class Session {
    var user: String
    var via: String
    var expires: Int
    init(user: String, via: String, expires: Int) {
      self.user = user
      self.via = via
      self.expires = expires
    }
  }

  final class Instance {
    let name: String
    let deployment: String
    let key: String
    var idScope: String
    var up = true
    var sessions: [String: Session] = [:]
    var jtis = Set<String>()
    var disabled = Set<String>()
    var lastConverge = 0
    var events: [String] = []
    var executions: [String: Int] = [:]
    var posts: [String: Int] = [:]
    var snapshots = 0
    var presented: [String] = []
    var sid = 0
    var jti = 0
    init(name: String, deployment: String, key: String, idScope: String) {
      self.name = name
      self.deployment = deployment
      self.key = key
      self.idScope = idScope
    }
  }

  final class Endpoint {
    let id: String
    let origin: String
    let instance: String
    var spki: String
    var catalogue: String
    var mode = "ok"
    var loss: [Character]?
    var probes = 0
    var identity: JSONValue?
    var credentialed = 0
    var sidsSeen: [String] = []
    var identityRequests = 0
    init(id: String, origin: String, instance: String, spki: String, catalogue: String) {
      self.id = id
      self.origin = origin
      self.instance = instance
      self.spki = spki
      self.catalogue = catalogue
    }
  }

  var now = 0
  var instances: [String: Instance] = [:]
  var endpoints: [String: Endpoint] = [:]
  var catalogues: [String: EndpointCatalogue] = [:]
  var partitioned = false
  /// Every invite token a catalogue fetch presented, as "<endpoint id> <token>", in order.
  var inviteTokensSeen: [String] = []
  var reach: Set<String>
  var outcomes: [String: [String]] = [:]
  /// The code a session check and the event stream answer an unknown session with.
  var unknownSessionCode = "unauthenticated"
  private let deployments: [String: String]
  /// Deployments whose id is given rather than derived from the genesis key.
  private let givenIDs: [String: String]
  private var rate: [String: [Int]] = [:]
  private var lastIdentity: [String: JSONValue] = [:]

  init(spec: JSONValue, idScopes: [String: String] = [:], defaultCatalogue: String? = nil) throws {
    var deps: [String: String] = [:]
    var given: [String: String] = [:]
    for (d, v) in spec["deployments"]?.objectValue ?? [:] {
      deps[d] = v["genesis_key"]?.stringValue ?? ""
      if let id = v["id"]?.stringValue { given[d] = id }
    }
    deployments = deps
    givenIDs = given
    for (name, i) in spec["instances"]?.objectValue ?? [:] {
      instances[name] = Instance(
        name: name, deployment: i["deployment"]?.stringValue ?? "", key: i["key"]?.stringValue ?? "", idScope: idScopes[name] ?? i["id_scope"]?.stringValue ?? "deployment"
      )
    }
    let fallback = defaultCatalogue ?? spec["default_catalogue"]?.stringValue ?? ""
    for (id, e) in spec["endpoints"]?.objectValue ?? [:] {
      endpoints[id] = Endpoint(
        id: id, origin: e["origin"]?.stringValue ?? "", instance: e["instance"]?.stringValue ?? "", spki: e["spki"]?.stringValue ?? "", catalogue: e["catalogue"]?.stringValue ?? fallback
      )
    }
    reach = Set(endpoints.keys)
    for (name, c) in spec["catalogues"]?.objectValue ?? [:] {
      catalogues[name] = try Self.signCatalogue(c)
      // A full-form catalogue has a public sibling without its private entries: what a caller with no session or invitation is given.
      if c["body"]?["form"]?.stringValue == "full" {
        var body = c["body"] ?? .null
        guard case var .object(b) = body else { continue }
        b["form"] = .string("public")
        b["endpoints"] = .array((b["endpoints"]?.arrayValue ?? []).filter { !Self.isPrivate($0) })
        body = .object(b)
        var sibling = c
        if case var .object(s) = sibling {
          s["body"] = body
          s["tamper_after"] = nil
          sibling = .object(s)
        }
        catalogues["\(name):public"] = try Self.signCatalogue(sibling)
      }
    }
  }

  // MARK: Signed documents

  private static func isPrivate(_ endpoint: JSONValue) -> Bool {
    let tls = EndpointTLS(mode: endpoint["tls"]?["mode"]?.stringValue ?? "", pins: [])
    return CatalogueEndpoint.isPrivateEntry(origin: endpoint["origin"]?.stringValue ?? "", tls: tls)
  }

  /// Signs a catalogue body (and the links of its root chain) the way a Deployment's root key does.
  static func signCatalogue(_ spec: JSONValue) throws -> EndpointCatalogue {
    guard case var .object(body)? = spec["body"] else { throw DiscoveryDocumentError("no body") }
    body["genesis_key"] = .string(Crypto.pub(body["genesis_label"]?.stringValue ?? ""))
    body["root_key"] = .string(Crypto.pub(body["root_label"]?.stringValue ?? ""))
    body["genesis_label"] = nil
    body["root_label"] = nil
    body["endpoints"] = .array((body["endpoints"]?.arrayValue ?? []).map { e in
      guard case var .object(o) = e else { return e }
      o["instance_key"] = .string(Crypto.pub(o["instance_key"]?.stringValue ?? ""))
      return .object(o)
    })
    body["root_chain"] = .array((spec["chain"]?.arrayValue ?? []).map { pair in
      let from = pair.arrayValue?[0].stringValue ?? ""
      let to = pair.arrayValue?[1].stringValue ?? ""
      let link: [String: JSONValue] = ["from": .string(Crypto.pub(from)), "to": .string(Crypto.pub(to))]
      var withSig = link
      withSig["signature"] = .string(Crypto.sign(label: from, payload: .object(link)))
      return .object(withSig)
    })
    var doc = body
    doc["signature"] = .string(Crypto.sign(label: spec["signed_by"]?.stringValue ?? "", payload: .object(body)))
    for (k, v) in spec["tamper_after"]?.objectValue ?? [:] {
      doc[k] = v
    }
    return try EndpointCatalogue(json: .object(doc))
  }

  /// The Deployment id of the key pair named by a label.
  static func deploymentID(of genesisLabel: String) -> String {
    FakeCrypto().deploymentID(genesisKey: Crypto.pub(genesisLabel)) ?? ""
  }

  /// The genesis public key of a Deployment, as an invitation carries it.
  func genesisKey(_ deployment: String) -> String {
    Crypto.pub(deployments[deployment] ?? "")
  }

  func deploymentID(_ deployment: String) -> String {
    if let given = givenIDs[deployment] { return given }
    return FakeCrypto().deploymentID(genesisKey: Crypto.pub(deployments[deployment] ?? "")) ?? ""
  }

  // MARK: Time and convergence

  func tick() {
    now += 1
    if !partitioned { for i in instances.values {
      i.lastConverge = now
    } }
  }

  func jump(_ seconds: Int) {
    now += seconds
    if !partitioned { for i in instances.values {
      i.lastConverge = now
    } }
  }

  func converge() {
    let all = Array(instances.values)
    for a in all {
      for b in all where a.deployment == b.deployment {
        b.disabled.formUnion(a.disabled)
      }
    }
    for i in all {
      i.lastConverge = now
    }
  }

  private func peers(of i: Instance) -> Int {
    instances.values.filter { $0.deployment == i.deployment && $0 !== i }.count
  }

  func authzAge(_ i: Instance) -> Int {
    peers(of: i) > 0 && partitioned ? now - i.lastConverge : 0
  }

  // MARK: Paths

  private enum Path {
    case failed(String, retryAfter: Int?)
    case open(Endpoint, Instance)
  }

  private func path(_ id: String, probe: Bool) -> Path {
    guard let ep = endpoints[id], reach.contains(id) else { return .failed("timeout", retryAfter: nil) }
    if ep.mode == "blackhole" { return .failed("timeout", retryAfter: nil) }
    if ep.mode == "refused" { return .failed("refused", retryAfter: nil) }
    if ep.mode == "throttle", probe { return .failed("throttled", retryAfter: DiscoveryParameters.reference.probeInterval) }
    guard let inst = instances[ep.instance], inst.up else { return .failed("refused", retryAfter: nil) }
    if probe, let loss = ep.loss {
      let c = loss[ep.probes % loss.count]
      ep.probes += 1
      if c == "f" { return .failed("timeout", retryAfter: nil) }
    }
    return .open(ep, inst)
  }

  private static func failure(_ name: String, _ retry: Int?) -> TransportFailure {
    switch name {
    case "refused": .refused
    case "throttled": .throttled(retryAfter: retry ?? 0)
    default: .timeout
    }
  }

  /// The identity answer of an endpoint to a challenge; also used directly by cases that ask on behalf of another source.
  func identityDirect(_ id: String, nonce: String, caller: String) -> EndpointReply<IdentityResponse> {
    guard let ep = endpoints[id] else { return .failed(.timeout) }
    ep.identityRequests += 1
    let opened = path(id, probe: true)
    if case let .failed(name, retry) = opened { return .failed(Self.failure(name, retry)) }
    guard case let .open(_, inst) = opened else { return .failed(.timeout) }
    // A per-source limit on this public, unauthenticated route: answers up to the limit in a minute, then 429 with Retry-After.
    let key = "\(id)/\(caller)"
    var log = rate[key] ?? []
    while let first = log.first, first <= now - 60 {
      log.removeFirst()
    }
    if log.count >= 600 {
      rate[key] = log
      return .failed(.throttled(retryAfter: log[0] + 60 - now))
    }
    log.append(now)
    rate[key] = log
    let override = ep.identity
    if override?["replay"] != nil {
      guard let last = lastIdentity[id], let answer = try? IdentityAnswer(json: last) else { return .failed(.malformed) }
      return .ok(IdentityResponse(answer: answer, presentedPin: ep.spki))
    }
    var source = (name: inst.name, host: CatalogueEndpoint.host(ofOrigin: ep.origin), key: inst.key, deployment: inst.deployment)
    if let relay = override?["relay_of"]?.stringValue, let o = endpoints[relay], let oi = instances[o.instance] {
      source = (oi.name, CatalogueEndpoint.host(ofOrigin: o.origin), oi.key, oi.deployment)
    }
    if let n = override?["instance"]?.stringValue { source.name = n }
    if let d = override?["deployment"]?.stringValue { source.deployment = d }
    if let k = override?["key"]?.stringValue { source.key = k }
    let version = override?["catalogue_version"]?.intValue ?? catalogues[ep.catalogue]?.version ?? 0
    let body: [String: JSONValue] = [
      "contract": .string("mecon-endpoint-discovery/\(Self.contractVersion)"), "deployment_id": .string(deploymentID(source.deployment)),
      "instance_id": .string(source.name), "host": .string(source.host), "nonce": .string(nonce), "authz_age_s": .int(authzAge(inst)),
      "id_scope": .string(inst.idScope), "catalogue_version": .int(version)
    ]
    var doc = body
    doc["signature"] = .string(Crypto.sign(label: source.key, payload: .object(body)))
    lastIdentity[id] = .object(doc)
    guard let answer = try? IdentityAnswer(json: .object(doc)) else { return .failed(.malformed) }
    return .ok(IdentityResponse(answer: answer, presentedPin: ep.spki))
  }

  private func note(_ ep: Endpoint, sid: String?, grant: Bool) {
    if sid != nil || grant { ep.credentialed += 1 }
    if let sid { ep.sidsSeen.append(sid) }
  }

  private func session(_ inst: Instance, _ sid: String?) -> Session? {
    guard let sid, let s = inst.sessions[sid], s.expires > now, !inst.disabled.contains(s.user) else { return nil }
    return s
  }

  /// A user signs in at an endpoint; returns the session id and its expiry, or the refusal.
  func login(_ id: String, user: String) -> (sid: String, expires: Int)? {
    guard case let .open(_, inst) = path(id, probe: false), !inst.disabled.contains(user) else { return nil }
    inst.sid += 1
    let sid = "\(inst.name)-s\(inst.sid)"
    inst.sessions[sid] = Session(user: user, via: "login", expires: now + 604_800)
    return (sid, now + 604_800)
  }

  func loginRefusal(_ id: String, user: String) -> String {
    switch path(id, probe: false) {
    case let .failed(name, _): name
    case let .open(_, inst): inst.disabled.contains(user) ? "user_not_authorized" : "ok"
    }
  }

  /// A catalogue as a request with this entitlement is served it; also used directly by a case that fetches as another caller.
  func serveCatalogue(_ id: String, sid: String?, invitation: Bool) -> EndpointCatalogue? {
    guard case let .open(ep, inst) = path(id, probe: false) else { return nil }
    note(ep, sid: sid, grant: false)
    guard let full = catalogues[ep.catalogue] else { return nil }
    let entitled = invitation || session(inst, sid) != nil
    return full.form == "full" && !entitled ? catalogues["\(ep.catalogue):public"] : full
  }

  // MARK: EndpointTransport

  func catalogue(from endpoint: EndpointRef, entitlement: CatalogueEntitlement) async -> EndpointReply<EndpointCatalogue> {
    var sid: String?
    var invitation = false
    switch entitlement {
    case .none: break
    case let .session(s): sid = s
    case let .invitation(token):
      // Only an invitation that carries its token is entitled to the full form (cat-forms, inv-token).
      invitation = token != nil
      if let token { inviteTokensSeen.append(endpoint.id + " " + token) }
    }
    guard let doc = serveCatalogue(endpoint.id, sid: sid, invitation: invitation) else { return pathFailure(endpoint.id) }
    return .ok(doc)
  }

  func identity(from endpoint: EndpointRef, nonce: String) async -> EndpointReply<IdentityResponse> {
    identityDirect(endpoint.id, nonce: nonce, caller: "client")
  }

  private func pathFailure<T: Sendable>(_ id: String) -> EndpointReply<T> {
    if case let .failed(name, retry) = path(id, probe: false) { return .failed(Self.failure(name, retry)) }
    return .failed(.timeout)
  }

  func checkSession(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
    guard case let .open(ep, inst) = path(endpoint.id, probe: false) else { return pathFailure(endpoint.id) }
    note(ep, sid: sessionId, grant: false)
    return session(inst, sessionId) == nil ? EndpointReply(status: 401, code: unknownSessionCode) : .ok()
  }

  func requestGrant(at endpoint: EndpointRef, sessionId: String, audienceInstance: String) async -> EndpointReply<GrantDocument> {
    guard case let .open(ep, inst) = path(endpoint.id, probe: false) else { return pathFailure(endpoint.id) }
    note(ep, sid: sessionId, grant: false)
    guard let s = session(inst, sessionId) else { return EndpointReply(status: 401, code: "unauthenticated") }
    if authzAge(inst) > Self.staleLimit { return EndpointReply(status: 403, code: "authorization_stale") }
    inst.jti += 1
    let body: [String: JSONValue] = [
      "iss": .string(inst.name), "aud": .string(audienceInstance), "user": .string(s.user), "jti": .string("\(inst.name)-j\(inst.jti)"), "exp": .int(now + 60),
      "session_exp": .int(s.expires), "deployment_id": .string(deploymentID(inst.deployment))
    ]
    var doc = body
    doc["signature"] = .string(Crypto.sign(label: inst.key, payload: .object(body)))
    guard let grant = try? GrantDocument(json: .object(doc)) else { return .failed(.malformed) }
    return .ok(grant)
  }

  func exchange(at endpoint: EndpointRef, grant: GrantDocument) async -> EndpointReply<ExchangedSession> {
    guard case let .open(ep, inst) = path(endpoint.id, probe: false) else { return pathFailure(endpoint.id) }
    note(ep, sid: nil, grant: true)
    let g = grant.json
    func refuse(_ code: String) -> EndpointReply<ExchangedSession> {
      EndpointReply(status: 403, code: code)
    }
    guard let issuer = instances[g["iss"]?.stringValue ?? ""] else { return refuse("unknown_issuer") }
    if issuer.deployment != inst.deployment || g["deployment_id"]?.stringValue != deploymentID(inst.deployment) { return refuse("foreign_deployment") }
    if !FakeCrypto().verify(signature: g["signature"]?.stringValue ?? "", publicKey: Crypto.pub(issuer.key), message: g.removing("signature").canonicalBytes) { return refuse("bad_signature") }
    if g["aud"]?.stringValue != inst.name { return refuse("wrong_audience") }
    if now >= (g["exp"]?.intValue ?? 0) { return refuse("grant_expired") }
    if inst.jtis.contains(grant.jti) { return refuse("grant_replayed") }
    if authzAge(inst) > Self.staleLimit { return refuse("authorization_stale") }
    let user = g["user"]?.stringValue ?? ""
    if inst.disabled.contains(user) { return refuse("user_not_authorized") }
    inst.jtis.insert(grant.jti)
    inst.sid += 1
    let sid = "\(inst.name)-s\(inst.sid)"
    let expires = min(g["session_exp"]?.intValue ?? 0, now + DiscoveryParameters.reference.exchangedSessionMax)
    inst.sessions[sid] = Session(user: user, via: "exchange", expires: expires)
    return .ok(ExchangedSession(sid: sid, expires: expires))
  }

  func signOut(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
    guard case let .open(ep, inst) = path(endpoint.id, probe: false) else { return pathFailure(endpoint.id) }
    note(ep, sid: sessionId, grant: false)
    guard session(inst, sessionId) != nil else { return EndpointReply(status: 401, code: "unauthenticated") }
    inst.sessions[sessionId] = nil
    return EndpointReply(status: 204)
  }

  func send(to endpoint: EndpointRef, request: DiscoverySendRequest) async -> DiscoverySendReply {
    var queue = outcomes[request.attemptId] ?? []
    let outcome = queue.isEmpty ? "lost_request" : queue.removeFirst()
    outcomes[request.attemptId] = queue
    guard case let .open(ep, inst) = path(endpoint.id, probe: false) else { return .noAnswer }
    note(ep, sid: request.sessionId, grant: false)
    guard let s = session(inst, request.sessionId) else { return .answered(status: 401, code: "unauthenticated", retryAfter: nil) }
    if s.via == "exchange", authzAge(inst) > Self.staleLimit { return .answered(status: 403, code: "authorization_stale", retryAfter: nil) }
    let a = request.attemptId
    if outcome != "lost_request" { inst.posts[a, default: 0] += 1 }
    if outcome == "lost_request" { return .noAnswer }
    if outcome == "throttled" { return .answered(status: 429, code: "throttled", retryAfter: 10) }
    if outcome == "unauth" { return .answered(status: 401, code: "unauthenticated", retryAfter: nil) }
    if outcome.hasPrefix("reject_"), let status = Int(outcome.dropFirst(7)) {
      return .answered(status: status, code: status == 403 ? "forbidden" : "status_\(status)", retryAfter: nil)
    }
    inst.executions[a] = 1
    if outcome == "lost_response" { return .noAnswer }
    if outcome == "pending" { return .inFlight }
    return .answered(status: outcome == "held" ? 200 : 201, code: nil, retryAfter: nil)
  }

  func events(at endpoint: EndpointRef, sessionId: String, cursor: String?) async -> EndpointReply<EventPage> {
    guard case let .open(ep, inst) = path(endpoint.id, probe: false) else { return pathFailure(endpoint.id) }
    note(ep, sid: sessionId, grant: false)
    guard session(inst, sessionId) != nil else { return EndpointReply(status: 401, code: unknownSessionCode) }
    let ev = inst.events
    guard let cursor else {
      inst.snapshots += 1
      return .ok(EventPage(snapshot: true, events: [], latest: ev.last))
    }
    if cursor != "@start", !inst.presented.contains(cursor) { inst.presented.append(cursor) }
    let at = cursor == "@start" ? -1 : (ev.firstIndex(of: cursor) ?? -1)
    let retain = 5
    let valid = cursor == (ev.last ?? "@start") || (at >= 0 && ev.count - at <= retain) || (at == -1 && cursor == "@start" && ev.count <= retain)
    if !valid { return EndpointReply(status: 410, code: "cursor_expired") }
    return .ok(EventPage(snapshot: false, events: Array(ev[(at + 1)...]), latest: ev.last))
  }

  func connectionRefused(at endpoint: EndpointRef) async -> Bool {
    if case let .failed(name, _) = path(endpoint.id, probe: false) { return name == "refused" }
    return false
  }
}
