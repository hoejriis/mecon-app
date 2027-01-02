public struct DiscoverySendResult: Sendable, Equatable {
  public var posted: Bool
  public var state: AttemptState?
  /// Why nothing was posted: `no_draft` or the client's state.
  public var reason: String?
  public var wait: WaitReason?
  public var retryAfter: Int?
  public var code: String?
}

public struct RecheckResult: Sendable, Equatable {
  public var rechecked: Bool
  public var reason: String?
  public var send: DiscoverySendResult?
}

public extension EndpointDiscoveryClient {
  /// Stores a draft. A draft is never discarded or sent by a switch, a sign-in request or a restart.
  func saveDraft(id: String, text: String) {
    if let i = store.drafts.firstIndex(where: { $0.id == id }) { store.drafts[i].text = text } else { store.drafts.append(DraftRecord(id: id, text: text)) }
  }

  /// Posts a draft to the active endpoint only, as one attempt bound to that endpoint's instance.
  func send(attempt id: String, draft draftId: String) async -> DiscoverySendResult {
    guard store.drafts.contains(where: { $0.id == draftId }) else { return DiscoverySendResult(posted: false, reason: "no_draft") }
    guard state == .connected, let a = active, let e = endpoints[a] else { return DiscoverySendResult(posted: false, reason: state.rawValue) }
    let attempt = DiscoverySendAttempt(id: id, draftId: draftId, state: .posting, instance: e.instance, endpoint: e.id, reposts: parameters.repostDelays)
    if let i = store.attempts.firstIndex(where: { $0.id == id }) { store.attempts[i] = attempt } else { store.attempts.append(attempt) }
    return await post(id)
  }

  internal func post(_ id: String) async -> DiscoverySendResult {
    guard let i = store.attempts.firstIndex(where: { $0.id == id }), let e = endpoints[store.attempts[i].endpoint] else { return DiscoverySendResult(posted: false, reason: "no_such_attempt") }
    let request = DiscoverySendRequest(attemptId: id, draftId: store.attempts[i].draftId, sessionId: store.sessions[e.id]?.sid)
    let reply = await transport.send(to: e.ref, request: request)
    guard let k = store.attempts.firstIndex(where: { $0.id == id }) else { return DiscoverySendResult(posted: false, reason: "no_such_attempt") }
    switch reply {
    case let .answered(status, code, retryAfter):
      // 201: created. 200: a repeat, answered with the attempt the endpoint already holds.
      if status == 201 || status == 200 {
        store.attempts[k].state = .accepted
        return DiscoverySendResult(posted: true, state: .accepted)
      }
      if status == 429 {
        let wait = retryAfter ?? 0
        store.attempts[k].state = .waiting
        store.attempts[k].wait = .throttled
        store.attempts[k].retryAt = now + wait
        return DiscoverySendResult(posted: true, state: .waiting, wait: .throttled, retryAfter: wait)
      }
      if status == 401 {
        store.sessions[e.id] = nil
        if active == e.id { state = .needsSignin }
        store.attempts[k].state = .waiting
        store.attempts[k].wait = .unauthenticated
        return DiscoverySendResult(posted: true, state: .waiting, wait: .unauthenticated)
      }
      if definiteSendRefusals.contains(status) {
        store.attempts[k].state = .rejected
        store.attempts[k].code = code
        return DiscoverySendResult(posted: true, state: .rejected, code: code)
      }
    case .inFlight:
      store.attempts[k].state = .posting
      store.attempts[k].deadline = now + parameters.sendTimeout
      return DiscoverySendResult(posted: true, state: .posting)
    case .noAnswer:
      break
    }
    markAmbiguous(k)
    return DiscoverySendResult(posted: true, state: .ambiguous)
  }

  /// An attempt with no usable answer: it may be posted again, as the same attempt, to the same instance, at the next of the repost delays.
  private func markAmbiguous(_ k: Int) {
    var a = store.attempts[k]
    a.state = .ambiguous
    a.nextRepost = a.reposts.isEmpty ? nil : now + a.reposts.removeFirst()
    store.attempts[k] = a
  }

  /// The transport reports that an attempt that was in flight ended: accepted, or with no usable answer (ambiguous).
  @discardableResult
  func completeInFlight(attempt id: String, accepted: Bool) -> AttemptState? {
    guard let i = store.attempts.firstIndex(where: { $0.id == id }) else { return nil }
    if store.attempts[i].state == .posting { store.attempts[i].state = accepted ? .accepted : .ambiguous }
    return store.attempts[i].state
  }

  internal func attemptTimers() async {
    for id in store.attempts.map(\.id) {
      guard let i = store.attempts.firstIndex(where: { $0.id == id }) else { continue }
      if store.attempts[i].state == .posting, let d = store.attempts[i].deadline, now >= d {
        markAmbiguous(i)
      }
      let a = store.attempts[i]
      let here = active.flatMap { endpoints[$0] }
      if a.state == .waiting {
        // A throttled attempt waits out Retry-After and an unauthenticated one waits for a session; both go to the same instance only.
        let ready = a.wait == .unauthenticated || now >= (a.retryAt ?? 0)
        if let e = here, ready, e.instance == a.instance, state == .connected {
          store.attempts[i].endpoint = e.id
          _ = await post(id)
        }
      }
      guard let j = store.attempts.firstIndex(where: { $0.id == id }) else { continue }
      let b = store.attempts[j]
      if b.state == .ambiguous, let due = b.nextRepost, now >= due {
        if let e = here, e.instance == b.instance, state == .connected {
          store.attempts[j].endpoint = e.id
          _ = await post(id)
        } else {
          store.attempts[j].nextRepost = nil
        }
      }
    }
  }

  /// The user's check of an ambiguous send: the same attempt is posted again, by this action, to an endpoint of the same instance.
  func recheck(attempt id: String) async -> RecheckResult {
    guard let i = store.attempts.firstIndex(where: { $0.id == id }), store.attempts[i].state == .ambiguous else { return RecheckResult(rechecked: false, reason: "not_ambiguous") }
    let instance = store.attempts[i].instance
    guard let e = ordered.first(where: { $0.instance == instance && $0.status == .up && hasSession($0) }) else { return RecheckResult(rechecked: false, reason: "instance_unreachable") }
    store.attempts[i].endpoint = e.id
    return await RecheckResult(rechecked: true, send: post(id))
  }

  /// A new attempt for a draft, by an explicit user action, with a new identity naming the one it replaces.
  func newAttempt(_ id: String, draft: String, replaces: String) async -> DiscoverySendResult {
    guard store.attempts.contains(where: { $0.id == replaces }) else { return DiscoverySendResult(posted: false, reason: "no_such_attempt") }
    let r = await send(attempt: id, draft: draft)
    if r.posted, let i = store.attempts.firstIndex(where: { $0.id == id }) { store.attempts[i].replaces = replaces }
    return r
  }
}
