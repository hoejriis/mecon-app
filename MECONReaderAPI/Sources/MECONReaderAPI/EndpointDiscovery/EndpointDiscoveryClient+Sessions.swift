public struct SignOutResult: Sendable, Equatable {
  public var revoked: [String]
  public var pending: [String]
}

public enum GrantPresentation: Sendable, Equatable {
  case accepted
  /// The endpoint's refusal code, or the name of the transport failure.
  case refused(String)
}

extension EndpointDiscoveryClient {
  /// Records a session the user obtained at an endpoint by signing in (the sign-in itself belongs to the app's login flow).
  public func recordSession(endpoint id: String, sid: String, expires: Int, via: SessionOrigin = .login) {
    store.sessions[id] = EndpointSession(sid: sid, expires: expires, via: via)
    if active == id { state = .connected }
  }

  /// Presents a grant to an endpoint. An accepted one makes a session there, signed in by exchange.
  @discardableResult
  public func presentGrant(_ grant: GrantDocument, to id: String) async -> GrantPresentation {
    guard let e = endpoints[id] else { return .refused("unknown_endpoint") }
    let r = await transport.exchange(at: e.ref, grant: grant)
    guard r.status == 200, let session = r.body else {
      exchangeErrors.append("\(id):\(r.reason)")
      return .refused(r.reason)
    }
    store.sessions[id] = EndpointSession(sid: session.sid, expires: session.expires, via: .exchange)
    if active == id { state = .connected }
    return .accepted
  }

  /// A native client keeps a session at every endpoint that is up, each obtained by an exchange from a signed-in one.
  func standingSet() async {
    guard kind == .native, let a = active, state == .connected else { return }
    for e in ordered where e.id != a && e.status == .up {
      if let s = store.sessions[e.id], s.expires - now > parameters.sessionRefreshBefore { continue }
      _ = await tryExchange(e)
    }
  }

  func tryExchange(_ e: EndpointRuntime) async -> Bool {
    if e.exchangeNext > now { return false }
    let ok = await exchangeOnce(e)
    if !ok { e.exchangeNext = now + parameters.exchangeRetry }
    return ok
  }

  private func exchangeOnce(_ e: EndpointRuntime) async -> Bool {
    let sources = ordered.filter { $0.id != e.id && $0.status == .up && hasSession($0) }
    guard let src = sources.first(where: { store.sessions[$0.id]?.via == .login }) ?? sources.first, let s = store.sessions[src.id] else { return false }
    let g = await transport.requestGrant(at: src.ref, sessionId: s.sid, audienceInstance: e.instance)
    guard g.status == 200, let grant = g.body else {
      exchangeErrors.append("\(src.id)>\(e.id):\(g.reason)")
      return false
    }
    return await presentGrant(grant, to: e.id) == .accepted
  }

  /// Signs out everywhere: revokes at every endpoint that answers and queues the rest for retry.
  public func signOut() async -> SignOutResult {
    var done: [String] = []
    for (id, s) in store.sessions.sorted(by: { $0.key < $1.key }) {
      var r = EndpointReply<Void>.failed(.refused)
      if let e = endpoints[id] { r = await transport.signOut(at: e.ref, sessionId: s.sid) }
      if r.status == 204 || r.status == 200 {
        done.append(id)
      } else if let i = store.pendingRevocations.firstIndex(where: { $0.endpoint == id }) {
        store.pendingRevocations[i].sid = s.sid
      } else {
        store.pendingRevocations.append(PendingRevocation(endpoint: id, sid: s.sid))
      }
    }
    store.sessions = [:]
    state = .needsSignin
    return SignOutResult(revoked: done.sorted(), pending: store.pendingRevocations.map(\.endpoint).sorted())
  }

  func retryRevocations() async {
    for p in store.pendingRevocations {
      guard let e = endpoints[p.endpoint], e.status == .up else { continue }
      let r = await transport.signOut(at: e.ref, sessionId: p.sid)
      if r.saysSessionIsGone { store.pendingRevocations.removeAll { $0.endpoint == p.endpoint } }
    }
  }
}
