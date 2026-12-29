import Foundation
@testable import MECONReaderAPI

/// Replays one case of the contract against the production client, with a fake world behind the transport.
/// Returns the mismatches, empty when the case passes.
enum DiscoveryCaseRunner {
  static func replay(_ c: JSONValue, spec: JSONValue) async -> [String] {
    var errors: [String] = []
    let id = c["id"]?.stringValue ?? "?"
    let setup = c["setup"] ?? .null
    var scopes: [String: String] = [:]
    for (i, v) in setup["id_scope"]?.objectValue ?? [:] {
      scopes[i] = v.stringValue
    }
    let world: FakeDiscoveryWorld
    do { world = try FakeDiscoveryWorld(spec: spec, idScopes: scopes, defaultCatalogue: setup["default_catalogue"]?.stringValue) } catch { return ["\(id): the world did not build: \(error)"] }
    for (ep, name) in setup["catalogue_at"]?.objectValue ?? [:] {
      world.endpoints[ep]?.catalogue = name.stringValue ?? ""
    }
    if let reach = setup["reach"]?.arrayValue { world.reach = Set(reach.compactMap(\.stringValue)) }
    let user = setup["user"]?.stringValue ?? "u1"
    let client = EndpointDiscoveryClient(kind: setup["client"]?.stringValue == "web" ? .web : .native, user: user, transport: world, verifier: FakeCrypto(), now: 0)
    let harness = Harness(world: world, client: client, user: user)
    if let enrolled = setup["enrolled"] {
      _ = await harness.enrol(via: enrolled["via"]?.stringValue ?? "", deployment: enrolled["deployment"]?.stringValue ?? "")
      for ep in setup["login"]?.arrayValue ?? [] {
        _ = harness.signIn(ep.stringValue ?? "")
      }
    }
    let steps = c["steps"]?.arrayValue ?? []
    for (i, st) in steps.enumerated() {
      let verb = st["do"]?.stringValue ?? "?"
      let at = "\(id) step \(i + 1) (\(verb))"
      guard let result = await harness.run(verb, st) else {
        errors.append("\(at): unknown step")
        return errors
      }
      guard let expected = st["expect"] else { continue }
      if !JSONValue.subset(expected, of: result) { errors.append("\(at): expected \(expected.canonicalString), got \(result.canonicalString)") }
    }
    if steps.last?["expect"] == nil { errors.append("\(id): the last step asserts nothing") }
    return errors
  }

  final class Harness {
    /// Synthetic.
    static let syntheticToken = "SyntheticInviteToken_0123456789"
    let world: FakeDiscoveryWorld
    let client: EndpointDiscoveryClient
    let user: String

    init(world: FakeDiscoveryWorld, client: EndpointDiscoveryClient, user: String) {
      self.world = world
      self.client = client
      self.user = user
    }

    func ref(_ ep: String) -> EndpointRef {
      EndpointRef(id: ep, origin: world.endpoints[ep]?.origin ?? "")
    }

    func enrol(via: String, deployment: String, invitationGenesis: String? = nil) async -> JSONValue {
      // "The invitation" of the cases entitles the fetch to the full form, which takes its invite token (cat-forms, inv-token).
      let r = await client.enrol(Invitation(deploymentId: world.deploymentID(deployment), bootstrap: ref(via), inviteToken: Self.syntheticToken, genesisKey: invitationGenesis.map(FakeCrypto.pub)))
      var o: [String: JSONValue] = ["accepted": .bool(r.accepted)]
      if let v = r.version { o["version"] = .int(v) }
      if let why = r.reason { o["reason"] = .string(why) }
      return .object(o)
    }

    func signIn(_ ep: String) -> JSONValue {
      guard let s = world.login(ep, user: user) else { return .object(["accepted": .bool(false), "reason": .string(world.loginRefusal(ep, user: user))]) }
      client.recordSession(endpoint: ep, sid: s.sid, expires: s.expires)
      return .object(["accepted": .bool(true)])
    }

    func advance(_ seconds: Int) async {
      for _ in 0..<seconds {
        world.tick()
        await client.tick(now: world.now)
      }
    }

    // swiftlint:disable:next cyclomatic_complexity
    func run(_ verb: String, _ st: JSONValue) async -> JSONValue? {
      let ep = st["endpoint"]?.stringValue ?? st["target"]?.stringValue ?? ""
      switch verb {
      case "enrol": return await enrol(
          via: st["via"]?.stringValue ?? "", deployment: st["deployment"]?.stringValue ?? "", invitationGenesis: st["invitation_genesis"]?.stringValue
        )
      case "advance":
        await advance(st["s"]?.intValue ?? 0)
        return view()
      case "advance_until":
        let want = st["active"]?.stringValue
        var k = 0
        while client.snapshot().active != want, k < (st["max_s"]?.intValue ?? 2000) {
          await advance(1)
          k += 1
        }
        guard case var .object(o) = view() else { return nil }
        o["elapsed_s"] = .int(k)
        return .object(o)
      case "request":
        let path = st["path"]?.stringValue ?? ""
        if let why = client.checkRequest(path: path) { return .object(["sent": .bool(false), "reason": .string(why.rawValue)]) }
        return .object(["sent": .bool(true)])
      case "jump":
        world.jump(st["s"]?.intValue ?? 0)
        client.clockJumped(to: world.now)
        return view()
      case "net":
        world.endpoints[ep]?.mode = st["mode"]?.stringValue ?? "ok"
        return .object([:])
      case "instance":
        guard let inst = world.instances[st["instance"]?.stringValue ?? ""] else { return nil }
        inst.up = st["state"]?.stringValue == "up"
        if st["lose_sessions"] == .bool(true) { inst.sessions = [:] }
        return .object([:])
      case "roam":
        world.reach = Set((st["reach"]?.arrayValue ?? []).compactMap(\.stringValue))
        client.networkChanged()
        return .object([:])
      case "lossy":
        world.endpoints[ep]?.loss = st["pattern"]?.stringValue.map { Array($0) }
        return .object([:])
      case "serve_identity":
        world.endpoints[ep]?.identity = st["as"]
        return .object([:])
      case "clear_identity":
        world.endpoints[ep]?.identity = nil
        return .object([:])
      case "serve_catalogue":
        world.endpoints[ep]?.catalogue = st["catalogue"]?.stringValue ?? ""
        return .object([:])
      case "identity_requests":
        var answered = 0
        var throttled = 0
        var retry = 0
        for k in 0..<(st["n"]?.intValue ?? 0) {
          let r = world.identityDirect(ep, nonce: "n\(k)", caller: st["source"]?.stringValue ?? "client")
          if case let .throttled(after)? = r.failure {
            throttled += 1
            retry = after
          } else if r.failure == nil { answered += 1 }
        }
        var o: [String: JSONValue] = ["answered": .int(answered), "throttled": .int(throttled)]
        if throttled > 0 { o["retry_after"] = .int(retry) }
        return .object(o)
      case "fetch_catalogue":
        let sid = st["signed_in"] == .bool(true) ? client.store.sessions[ep]?.sid : nil
        guard let d = world.serveCatalogue(ep, sid: sid, invitation: st["invitation"] == .bool(true)) else { return nil }
        return .object(["form": .string(d.form), "endpoints": .array(d.endpoints.map(\.id).sorted().map { .string($0) })])
      case "refresh_catalogue":
        let r = await client.refreshCatalogue()
        return .object(["version": r.version.map { .int($0) } ?? .null, "error": r.error.map { .string($0) } ?? .null])
      case "swap_pin":
        world.endpoints[ep]?.spki = st["spki"]?.stringValue ?? ""
        return .object([:])
      case "login": return signIn(ep)
      case "exchange": return await exchange(ep, st["grant"] ?? .null)
      case "disable_user":
        world.instances[st["instance"]?.stringValue ?? ""]?.disabled.insert(st["user"]?.stringValue ?? "")
        return .object([:])
      case "converge":
        world.converge()
        return .object([:])
      case "partition":
        world.partitioned = true
        return .object([:])
      case "heal":
        world.partitioned = false
        world.converge()
        return .object([:])
      case "logout":
        let r = await client.signOut()
        return .object(["revoked": .array(r.revoked.map { .string($0) }), "pending": .array(r.pending.map { .string($0) })])
      case "draft":
        client.saveDraft(id: st["id"]?.stringValue ?? "", text: st["text"]?.stringValue ?? "text")
        return .object(["stored": .bool(true)])
      case "send":
        let a = st["attempt"]?.stringValue ?? ""
        world.outcomes[a] = (st["outcomes"]?.arrayValue ?? [.string("ok")]).compactMap(\.stringValue)
        return await sendJSON(client.send(attempt: a, draft: st["draft"]?.stringValue ?? ""))
      case "resolve":
        let state = client.completeInFlight(attempt: st["attempt"]?.stringValue ?? "", accepted: st["outcome"]?.stringValue == "ok")
        return .object(["state": state.map { .string($0.rawValue) } ?? .null])
      case "recheck":
        let a = st["attempt"]?.stringValue ?? ""
        let before = world.outcomes[a]
        world.outcomes[a] = ["ok"]
        let r = await client.recheck(attempt: a)
        if !r.rechecked { world.outcomes[a] = before }
        var o: [String: JSONValue] = ["rechecked": .bool(r.rechecked)]
        if let why = r.reason { o["reason"] = .string(why) }
        if let s = r.send, case let .object(extra) = sendJSON(s) { o.merge(extra) { a, _ in a } }
        return .object(o)
      case "new_attempt":
        let a = st["attempt"]?.stringValue ?? ""
        world.outcomes[a] = ["ok"]
        return await sendJSON(client.newAttempt(a, draft: st["draft"]?.stringValue ?? "", replaces: st["replaces"]?.stringValue ?? ""))
      case "emit":
        world.instances[st["instance"]?.stringValue ?? ""]?.events.append(st["event"]?.stringValue ?? "")
        return .object([:])
      case "restart_client":
        client.restart()
        return view()
      case "check": return view()
      default: return InvitationSteps.run(verb, st)
      }
    }

    func exchange(_ ep: String, _ g: JSONValue) async -> JSONValue? {
      let from = g["from"]?.stringValue ?? ""
      let issuer = world.instances[from]
      let deployment = g["deployment"]?.stringValue ?? issuer?.deployment ?? "D1"
      let key = g["key"]?.stringValue ?? issuer?.key ?? ""
      let body: [String: JSONValue] = [
        "iss": .string(from), "aud": g["aud"] ?? .null, "user": .string(g["user"]?.stringValue ?? "u1"), "jti": g["jti"] ?? .null,
        "exp": .int(world.now + (g["ttl_s"]?.intValue ?? 60)), "session_exp": .int(world.now + 3600), "deployment_id": .string(world.deploymentID(deployment))
      ]
      var doc = body
      doc["signature"] = .string(FakeCrypto.sign(label: key, payload: .object(body)))
      if g["tamper"]?.stringValue == "aud" { doc["aud"] = .string("L1") }
      guard let grant = try? GrantDocument(json: .object(doc)) else { return nil }
      switch await client.presentGrant(grant, to: ep) {
      case .accepted: return .object(["accepted": .bool(true)])
      case let .refused(why): return .object(["accepted": .bool(false), "refused": .string(why)])
      }
    }

    func sendJSON(_ r: DiscoverySendResult) -> JSONValue {
      var o: [String: JSONValue] = ["posted": .bool(r.posted)]
      if let s = r.state { o["state"] = .string(s.rawValue) }
      if let why = r.reason { o["reason"] = .string(why) }
      if let w = r.wait { o["wait"] = .string(w.rawValue) }
      if let after = r.retryAfter { o["retry_after"] = .int(after) }
      if let code = r.code { o["code"] = .string(code) }
      return .object(o)
    }

    /// The client's snapshot as JSON, with what only the world can see (what each instance received, which credentials went where).
    func view() -> JSONValue {
      let s = client.snapshot()
      func opt(_ v: String?) -> JSONValue {
        v.map { .string($0) } ?? .null
      }
      func strings(_ v: [String]) -> JSONValue {
        .array(v.map { .string($0) })
      }
      var attempts: [String: JSONValue] = [:]
      for (id, a) in s.attempts {
        var o: [String: JSONValue] = ["state": .string(a.state.rawValue), "instance": .string(a.instance)]
        if let r = a.replaces { o["replaces"] = .string(r) }
        if let code = a.code { o["code"] = .string(code) }
        if let w = a.wait { o["wait"] = .string(w.rawValue) }
        attempts[id] = .object(o)
      }
      var instances: [String: JSONValue] = [:]
      for (n, i) in world.instances {
        instances[n] = .object([
          "posts": .object(i.posts.mapValues { .int($0) }), "executions": .object(i.executions.mapValues { .int($0) }), "snapshots": .int(i.snapshots), "presented": strings(i.presented)
        ])
      }
      var seen: [String: JSONValue] = [:]
      for (id, e) in world.endpoints {
        var uniq: [String] = []
        for sid in e.sidsSeen where !uniq.contains(sid) {
          uniq.append(sid)
        }
        seen[id] = strings(uniq)
      }
      return .object([
        "active": opt(s.active), "state": .string(s.state.rawValue),
        "status": .object(s.status.mapValues { .string($0.rawValue) }), "probes": .object(s.probes.mapValues { .int($0) }),
        "refused": .object(s.refused.mapValues { .string($0) }), "degraded": strings(s.degraded), "switches": strings(s.switches),
        "hold_down_s": .object(s.holdDownSeconds.mapValues { .int($0) }),
        "sessions": .object(s.sessions.mapValues { v in v.map { JSONValue.string($0.rawValue) } ?? .null }),
        "catalogue": .object([
          "version": s.catalogue.version.map { .int($0) } ?? .null, "expires_at": s.catalogue.expiresAt.map { .int($0) } ?? .null, "root": opt(s.catalogue.root),
          "state": .string(s.catalogue.state.rawValue), "endpoints": strings(s.catalogue.endpoints), "error": opt(s.catalogue.error)
        ]),
        "cursors": .object(s.cursors.mapValues { .string($0) }),
        "stream": .object(["instance": opt(s.stream.instance), "resumed": opt(s.stream.resumed), "resync": .bool(s.stream.resync)]),
        "cache": .object(["from": opt(s.cache.from), "state": .string(s.cache.state)]),
        "drafts": strings(s.drafts), "attempts": .object(attempts), "instances": .object(instances), "sids_seen": .object(seen),
        "credentialed": .object(world.endpoints.mapValues { .int($0.credentialed) }), "navigations": strings(s.navigations), "notice": opt(s.notice),
        "requests": .object(world.endpoints.mapValues { .int($0.identityRequests) }), "handoff": s.handoff?.json ?? .null,
        "exchange_errors": strings(s.exchangeErrors), "pending_revoke": strings(s.pendingRevocations), "shell": opt(s.shell)
      ])
    }
  }
}

/// The invitation steps of the contract (parse_invitation, scan_qr, qr_payload, typed_url) against the production parser.
enum InvitationSteps {
  /// The text of a step: its url, extended with an unknown field to exactly `pad_to` characters when that is given (as the reference
  /// pads it).
  static func text(_ st: JSONValue) -> String {
    let url = st["url"]?.stringValue ?? ""
    guard let padTo = st["pad_to"]?.intValue else { return url }
    return url + "&x=" + String(repeating: "a", count: max(0, padTo - url.utf16.count - 3))
  }

  static func run(_ verb: String, _ st: JSONValue) -> JSONValue? {
    switch verb {
    case "parse_invitation", "scan_qr": result(InvitationParser.parse(text(st)))
    case "qr_payload": .object(["payload": .string(InvitationParser.qrPayload(for: st["url"]?.stringValue ?? ""))])
    case "typed_url": typed(InvitationParser.parseTyped(text(st)))
    default: nil
    }
  }

  static func result(_ r: Result<ParsedInvitation, InvitationRefusal>, mode: String? = nil) -> JSONValue {
    switch r {
    case let .success(p):
      var o: [String: JSONValue] = [
        "accepted": .bool(true), "deployment_id": .string(p.deploymentId), "bootstrap_origin": .string(p.bootstrapOrigin),
        "invite_token": p.inviteToken.map { .string($0) } ?? .null, "genesis_key": p.genesisKey.map { .string($0) } ?? .null,
      ]
      if let mode { o["mode"] = .string(mode) }
      return .object(o)
    case let .failure(why): return .object(["accepted": .bool(false), "reason": .string(why.rawValue)])
    }
  }

  static func typed(_ r: Result<TypedBackendURL, InvitationRefusal>) -> JSONValue {
    switch r {
    case let .success(.singleEndpoint(origin)): .object(["accepted": .bool(true), "mode": .string("single_endpoint"), "origin": .string(origin)])
    case let .success(.invitation(p)): result(.success(p), mode: "invitation")
    case let .failure(why): result(.failure(why))
    }
  }
}
