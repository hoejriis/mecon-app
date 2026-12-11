import Foundation

/// One cached message: what an offline reader needs to show it, nothing more.
public struct CachedMessage: Codable, Sendable, Equatable {
  public var messageID: String
  public var conversationID: String
  public var identityID: String?
  public var direction: Message.Direction
  public var senderLabel: String?
  public var sourcePath: Message.SourcePath
  public var observedAt: Date
  public var text: String
  public var attemptID: String?

  public init(messageID: String, conversationID: String, identityID: String?, direction: Message.Direction,
              senderLabel: String?, sourcePath: Message.SourcePath, observedAt: Date, text: String, attemptID: String?) {
    self.messageID = messageID
    self.conversationID = conversationID
    self.identityID = identityID
    self.direction = direction
    self.senderLabel = senderLabel
    self.sourcePath = sourcePath
    self.observedAt = observedAt
    self.text = text
    self.attemptID = attemptID
  }

  public init(_ message: Message) {
    self.init(messageID: message.messageID, conversationID: message.conversationID, identityID: message.identityID,
              direction: message.direction, senderLabel: message.senderLabel, sourcePath: message.sourcePath,
              observedAt: message.observedAt.date, text: message.content.text, attemptID: message.attemptID)
  }

  /// What the record counts against the storage limit: its strings and a fixed overhead.
  public var storageBytes: Int {
    let strings = [messageID, conversationID, identityID ?? "", senderLabel ?? "", text, attemptID ?? ""]
    return strings.reduce(64) { $0 + $1.utf8.count }
  }
}

/// One cached conversation, for listing offline.
public struct CachedConversation: Codable, Sendable, Equatable {
  public var id: String
  public var identityID: String
  public var targetKind: Target.Kind
  public var targetID: String
  public var title: String
  public var lastActivityAt: Date

  public init(id: String, identityID: String, targetKind: Target.Kind, targetID: String, title: String, lastActivityAt: Date) {
    self.id = id
    self.identityID = identityID
    self.targetKind = targetKind
    self.targetID = targetID
    self.title = title
    self.lastActivityAt = lastActivityAt
  }

  public init(_ conversation: Conversation) {
    self.init(id: conversation.id, identityID: conversation.identityID, targetKind: conversation.target.kind,
              targetID: conversation.target.id, title: conversation.title, lastActivityAt: conversation.lastActivityAt.date)
  }
}

/// Unsent text, kept apart from history: history eviction never removes a draft.
public struct CachedDraft: Codable, Sendable, Equatable {
  public var conversationID: String
  public var text: String
  public var updatedAt: Date

  public init(conversationID: String, text: String, updatedAt: Date) {
    self.conversationID = conversationID
    self.text = text
    self.updatedAt = updatedAt
  }
}

/// A send attempt whose outcome is still to reconcile. Kept so it is never transmitted again
/// by itself; apart from history, like drafts.
public struct CachedAttempt: Codable, Sendable, Equatable {
  public var clientAttemptID: String
  public var conversationID: String
  public var createdAt: Date
  /// Where the attempt stands: an `OfflineAttemptState` raw value (for example `not_confirmed`).
  public var state: String
  /// The text sent, cut to the draft bound; nil in stores written before it was kept.
  public var text: String?

  public init(clientAttemptID: String, conversationID: String, createdAt: Date, state: String, text: String? = nil) {
    self.clientAttemptID = clientAttemptID
    self.conversationID = conversationID
    self.createdAt = createdAt
    self.state = state
    self.text = text
  }
}

/// What an offline send needs to know of an identity: whose key the connected Companion must
/// hold, and the Backend device a lease names for it.
public struct CachedIdentity: Codable, Sendable, Equatable {
  public var id: String
  public var displayName: String
  public var publicKeyPrefix: String
  /// The Backend's id of the Companion that holds the identity; nil when none does.
  public var deviceID: String?
  /// False when the Backend marks the direct path `not_permitted`.
  public var directPermitted: Bool

  public init(id: String, displayName: String, publicKeyPrefix: String, deviceID: String?, directPermitted: Bool) {
    self.id = id
    self.displayName = displayName
    self.publicKeyPrefix = publicKeyPrefix
    self.deviceID = deviceID
    self.directPermitted = directPermitted
  }

  public init(_ identity: Identity) {
    self.init(id: identity.id, displayName: identity.displayName, publicKeyPrefix: identity.publicKeyPrefix,
              deviceID: identity.deviceID, directPermitted: identity.paths?.direct != .notPermitted)
  }
}

/// A Backend contact, as far as mapping it onto the Companion's contacts needs.
public struct CachedContact: Codable, Sendable, Equatable {
  public var id: String
  public var publicKeyPrefix: String

  public init(id: String, publicKeyPrefix: String) {
    self.id = id
    self.publicKeyPrefix = publicKeyPrefix
  }

  public init(_ contact: Contact) {
    self.init(id: contact.id, publicKeyPrefix: contact.publicKeyPrefix)
  }
}

/// A Backend channel, as far as mapping it onto the Companion's channel slots needs.
public struct CachedChannel: Codable, Sendable, Equatable {
  public var id: String
  public var name: String
  /// Two hex digits, when the Backend gives it.
  public var hash: String?

  public init(id: String, name: String, hash: String?) {
    self.id = id
    self.name = name
    self.hash = hash
  }

  public init(_ channel: Channel) {
    self.init(id: channel.id, name: channel.name, hash: channel.hash)
  }
}

/// The lease held for the scope: the token as received and the signed times it carried when it
/// last verified. The token is verified again before any use; the times only drive renewal.
public struct StoredLease: Codable, Sendable, Equatable {
  public var token: String
  public var issuedAt: Date
  public var expiresAt: Date

  public init(token: String, issuedAt: Date, expiresAt: Date) {
    self.token = token
    self.issuedAt = issuedAt
    self.expiresAt = expiresAt
  }

  init(_ verified: VerifiedLease) {
    self.init(token: verified.token, issuedAt: verified.payload.issuedAt.date, expiresAt: verified.payload.expiresAt.date)
  }
}

/// What the last renewal came to.
public enum LeaseRenewalState: Codable, Sendable, Equatable {
  /// No renewal tried yet.
  case none
  /// A verified lease was stored.
  case current(at: Date)
  /// The Backend does not offer leases (404).
  case notOffered(at: Date)
  /// 503 `lease_signing_unavailable`: not retried until `OfflineCache.renewalBackoff` has passed.
  case signingUnavailable(at: Date)
  /// An issued lease did not verify; it was not stored.
  case rejected(at: Date, reason: String)

  /// When the Backend last refused to issue, if it did.
  var refusedAt: Date? {
    switch self {
    case let .notOffered(at), let .signingUnavailable(at): at
    case .none, .current, .rejected: nil
    }
  }
}

/// Everything one scope's sealed file holds.
public struct OfflineCacheContents: Codable, Sendable, Equatable {
  public static let currentFormat = 1

  public var format: Int
  public var namespace: String
  public var userID: String
  /// The latest trusted time seen (`LeaseClock`); it never moves back.
  public var highWaterMark: Date?
  public var lease: StoredLease?
  /// The key set last read from `GET /leases/keys`, replaced whole on every read.
  public var leaseKeys: [LeaseKey]
  public var leaseRenewal: LeaseRenewalState
  public var conversations: [CachedConversation]
  /// Oldest first.
  public var history: [CachedMessage]
  public var drafts: [CachedDraft]
  public var attempts: [CachedAttempt]
  /// The account's identities, contacts and channels as last read online, for deciding and
  /// mapping a send through a directly connected Companion. Nil in stores written before they
  /// were kept: then no offline send is possible until the next online read.
  public var identities: [CachedIdentity]?
  public var contacts: [CachedContact]?
  public var channels: [CachedChannel]?

  public init(scope: OfflineCacheScope) {
    format = Self.currentFormat
    namespace = scope.namespace
    userID = scope.userID
    highWaterMark = nil
    lease = nil
    leaseKeys = []
    leaseRenewal = .none
    conversations = []
    history = []
    drafts = []
    attempts = []
    identities = []
    contacts = []
    channels = []
  }

  public var scope: OfflineCacheScope {
    OfflineCacheScope(namespace: namespace, userID: userID)
  }
}

/// The bounds a store is kept within. History is bounded by age and by size; drafts and attempts
/// by count, separately, so neither ever evicts the other.
public struct OfflineCacheLimits: Sendable, Equatable {
  /// 30 days: the longest cached history is kept. A message exactly this old is kept.
  public static let maximumRetention: TimeInterval = 30 * 86400
  /// 50 MB of cached history per scope.
  public static let defaultHistoryBytes = 50 * 1024 * 1024

  public var retention: TimeInterval
  public var historyBytes: Int
  public var drafts: Int
  /// Longest draft text kept, in UTF-8 bytes; a longer draft is cut at a character boundary.
  public var draftBytes: Int
  public var attempts: Int

  public init(retention: TimeInterval = maximumRetention, historyBytes: Int = defaultHistoryBytes,
              drafts: Int = 100, draftBytes: Int = 16 * 1024, attempts: Int = 200) {
    self.retention = min(retention, Self.maximumRetention)
    self.historyBytes = historyBytes
    self.drafts = drafts
    self.draftBytes = draftBytes
    self.attempts = attempts
  }

  public static let standard = OfflineCacheLimits()
}

/// Applying the bounds. Pure.
enum OfflineCacheRetention {
  /// History within the retention window (age at most `retention`) and, oldest first evicted,
  /// within the size limit. Returned oldest first; ties break on message id.
  static func prune(_ history: [CachedMessage], now: Date, limits: OfflineCacheLimits) -> [CachedMessage] {
    let oldest = now.addingTimeInterval(-limits.retention)
    var kept = history.filter { $0.observedAt >= oldest }
      .sorted { ($0.observedAt, $0.messageID) < ($1.observedAt, $1.messageID) }
    var total = kept.reduce(0) { $0 + $1.storageBytes }
    var drop = 0
    while total > limits.historyBytes, drop < kept.count {
      total -= kept[drop].storageBytes
      drop += 1
    }
    kept.removeFirst(drop)
    return kept
  }

  /// Conversations with activity inside the retention window.
  static func prune(_ conversations: [CachedConversation], now: Date, limits: OfflineCacheLimits) -> [CachedConversation] {
    let oldest = now.addingTimeInterval(-limits.retention)
    return conversations.filter { $0.lastActivityAt >= oldest }
  }

  /// The newest drafts, each cut to `draftBytes`.
  static func bound(_ drafts: [CachedDraft], limits: OfflineCacheLimits) -> [CachedDraft] {
    let newest = drafts.sorted { $0.updatedAt > $1.updatedAt }.prefix(max(0, limits.drafts))
    return newest.map { draft in
      var draft = draft
      draft.text = truncate(draft.text, toBytes: limits.draftBytes)
      return draft
    }
  }

  /// The newest attempts, each text cut to `draftBytes`.
  static func bound(_ attempts: [CachedAttempt], limits: OfflineCacheLimits) -> [CachedAttempt] {
    attempts.sorted { $0.createdAt > $1.createdAt }.prefix(max(0, limits.attempts)).map { attempt in
      var attempt = attempt
      attempt.text = attempt.text.map { truncate($0, toBytes: limits.draftBytes) }
      return attempt
    }
  }

  static func truncate(_ text: String, toBytes limit: Int) -> String {
    guard text.utf8.count > limit else { return text }
    var out = ""
    var used = 0
    for character in text {
      let size = String(character).utf8.count
      guard used + size <= limit else { break }
      out.append(character)
      used += size
    }
    return out
  }
}
