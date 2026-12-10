/// A read-only picture of the client for the interface and for tests.
public struct DiscoverySnapshot: Sendable, Equatable {
  public struct CatalogueInfo: Sendable, Equatable {
    public var version: Int?
    public var expiresAt: Int?
    public var root: String?
    public var state: CatalogueState
    public var endpoints: [String]
    public var error: String?
  }

  public struct Stream: Sendable, Equatable {
    public var instance: String?
    public var resumed: String?
    public var resync: Bool
  }

  public struct Cache: Sendable, Equatable {
    public var from: String?
    /// `fresh`, `merge_by_id` or `unproven`.
    public var state: String
  }

  public struct Attempt: Sendable, Equatable {
    public var state: AttemptState
    public var instance: String
    public var replaces: String?
    public var code: String?
    public var wait: WaitReason?
  }

  public var active: String?
  public var state: ClientState
  public var status: [String: EndpointStatus]
  public var probes: [String: Int]
  public var refused: [String: String]
  public var degraded: [String]
  public var switches: [String]
  public var holdDownSeconds: [String: Int]
  /// How each endpoint's live session was obtained; nil where there is none.
  public var sessions: [String: SessionOrigin?]
  public var catalogue: CatalogueInfo
  public var cursors: [String: String]
  public var stream: Stream
  public var cache: Cache
  public var drafts: [String]
  public var attempts: [String: Attempt]
  public var navigations: [String]
  public var notice: String?
  public var handoff: Handoff?
  public var exchangeErrors: [String]
  public var pendingRevocations: [String]
  /// For a web client, the origin of the endpoint it is on.
  public var shell: String?
}

public extension EndpointDiscoveryClient {
  func snapshot() -> DiscoverySnapshot {
    let all = ordered
    var sessions: [String: SessionOrigin?] = [:]
    for e in all {
      sessions[e.id] = hasSession(e) ? .some(store.sessions[e.id]?.via) : .some(nil)
    }
    return DiscoverySnapshot(
      active: active, state: state,
      status: Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0.status) }),
      probes: Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0.probeCount) }),
      refused: refused,
      degraded: all.filter(degraded).map(\.id).sorted(),
      switches: switchLog,
      holdDownSeconds: Dictionary(uniqueKeysWithValues: all.map { ($0.id, holdFor($0)) }),
      sessions: sessions,
      catalogue: DiscoverySnapshot.CatalogueInfo(
        version: catalogue?.version, expiresAt: catalogue?.expiresAt, root: store.pinned?.rootKey, state: catalogueState(),
        endpoints: order.sorted(), error: catalogueError
      ),
      cursors: store.cursors,
      stream: DiscoverySnapshot.Stream(instance: streamInstance, resumed: streamResumed, resync: streamResync),
      cache: DiscoverySnapshot.Cache(from: cacheFrom, state: cacheState),
      drafts: store.drafts.map(\.id).sorted(),
      attempts: Dictionary(uniqueKeysWithValues: store.attempts.map {
        ($0.id, DiscoverySnapshot.Attempt(state: $0.state, instance: $0.instance, replaces: $0.replaces, code: $0.code, wait: $0.wait))
      }),
      navigations: navigations, notice: notice, handoff: handoff, exchangeErrors: exchangeErrors,
      pendingRevocations: store.pendingRevocations.map(\.endpoint).sorted(),
      shell: kind == .web ? active.flatMap { endpoints[$0]?.origin } : nil
    )
  }
}
