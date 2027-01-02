public enum SessionOrigin: String, Sendable, Codable { case login, exchange }

/// A session held at one endpoint. `sid` stands for whatever the transport needs to authenticate (a cookie in a real transport).
public struct EndpointSession: Sendable, Equatable, Codable {
  public var sid: String
  public var expires: Int
  public var via: SessionOrigin
  public init(sid: String, expires: Int, via: SessionOrigin) {
    self.sid = sid
    self.expires = expires
    self.via = via
  }
}

public enum AttemptState: String, Sendable, Codable { case posting, waiting, ambiguous, accepted, rejected }
public enum WaitReason: String, Sendable, Codable { case throttled, unauthenticated }

public struct DraftRecord: Sendable, Equatable, Codable {
  public var id: String
  public var text: String
}

/// One send. It is bound to the instance it was first posted to and is never posted to another.
public struct DiscoverySendAttempt: Sendable, Equatable, Codable {
  public var id: String
  public var draftId: String
  public var state: AttemptState
  public var instance: String
  public var endpoint: String
  /// Delays still available for posting the same attempt again to the same instance.
  public var reposts: [Int]
  public var nextRepost: Int?
  public var retryAt: Int?
  public var wait: WaitReason?
  public var deadline: Int?
  public var code: String?
  public var replaces: String?
}

public struct PendingRevocation: Sendable, Equatable, Codable {
  public var endpoint: String
  public var sid: String
}

/// Everything that survives a restart of the client: the catalogue and what it is checked against, sessions, event cursors,
/// drafts, send attempts and sign-outs still to deliver.
public struct DiscoveryStore: Sendable, Equatable, Codable {
  public var catalogue: EndpointCatalogue?
  public var pinned: PinnedRoot?
  public var sessions: [String: EndpointSession] = [:]
  public var cursors: [String: String] = [:]
  public var drafts: [DraftRecord] = []
  public var attempts: [DiscoverySendAttempt] = []
  public var pendingRevocations: [PendingRevocation] = []
  /// A session check was answered with a confirmed revocation and the account's offline store has not been told yet. Nil in a file
  /// written before this was kept.
  public var revocationSeen: Bool?
  public init() {}
}
