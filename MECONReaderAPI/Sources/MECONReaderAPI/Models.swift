import Foundation

// Models mirror the schemas of the pinned openapi.yaml. Keys are mapped with
// explicit CodingKeys. Unknown JSON members are ignored; a missing required
// member, a wrong type, or a value outside a closed enum or a stated pattern
// or bound fails decoding.

/// RFC 3339 / ISO-8601 UTC timestamp (with or without fractional seconds).
public struct Timestamp: Codable, Sendable, Hashable {
  public var date: Date
  public init(_ date: Date) {
    self.date = date
  }

  public init(from decoder: Decoder) throws {
    let text = try decoder.singleValueContainer().decode(String.self)
    guard let date = Timestamp.parse(text) else {
      throw DecodingError.dataCorrupted(.init(
        codingPath: decoder.codingPath, debugDescription: "not an ISO-8601 timestamp: \(text)"
      ))
    }
    self.date = date
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
  }

  static func parse(_ text: String) -> Date? {
    if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
    return try? Date(text, strategy: Date.ISO8601FormatStyle())
  }
}

private func invalid(_ decoder: Decoder, _ message: String) -> DecodingError {
  .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: message))
}

// MARK: Health

public struct Health: Codable, Sendable, Equatable {
  public enum Status: String, Codable, Sendable { case ok, degraded }
  public var status: Status
  /// Deployed commit, or nil for a local build. The key itself is required.
  public var commit: String?

  enum CodingKeys: String, CodingKey { case status, commit }

  public init(status: Status, commit: String?) {
    self.status = status; self.commit = commit
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    status = try c.decode(Status.self, forKey: .status)
    commit = try c.decode(String?.self, forKey: .commit)
  }
}

// MARK: Session

public enum CapabilityState: String, Codable, Sendable, Equatable {
  case available, unavailable, forbidden
}

/// Capability members by their wire name. The five M1/M2 members are required;
/// any further member (the contract allows them) is kept in `states`.
public struct SessionCapabilities: Codable, Sendable, Equatable {
  public static let required = ["devices", "messaging", "send", "events", "observations"]
  public var states: [String: CapabilityState]

  public init(states: [String: CapabilityState]) {
    self.states = states
  }

  public init(from decoder: Decoder) throws {
    let states = try decoder.singleValueContainer().decode([String: CapabilityState].self)
    for key in Self.required where states[key] == nil {
      throw DecodingError.keyNotFound(
        DynamicKey(key), .init(codingPath: decoder.codingPath, debugDescription: "missing capability \(key)")
      )
    }
    self.states = states
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(states)
  }

  struct DynamicKey: CodingKey {
    var stringValue: String
    var intValue: Int? {
      nil
    }

    init(_ value: String) {
      stringValue = value
    }

    init?(stringValue: String) {
      self.stringValue = stringValue
    }

    init?(intValue: Int) {
      nil
    }
  }
}

public struct Session: Codable, Sendable, Equatable {
  public struct User: Codable, Sendable, Equatable {
    public var id: String
    public var displayName: String
    enum CodingKeys: String, CodingKey { case id; case displayName = "display_name" }
  }

  public var user: User
  public var capabilities: SessionCapabilities
  /// `major.minor`, major fixed by the URL prefix.
  public var contractVersion: String
  /// Present for a cookie session, absent for an agent token (draft 20).
  public var csrfToken: String?
  /// `agent_token` when the request carried an agent token (draft 20); absent for the cookie.
  public var credential: String?
  public var expiresAt: Timestamp

  enum CodingKeys: String, CodingKey {
    case user, capabilities, credential
    case contractVersion = "contract_version"
    case csrfToken = "csrf_token"
    case expiresAt = "expires_at"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    user = try c.decode(User.self, forKey: .user)
    capabilities = try c.decode(SessionCapabilities.self, forKey: .capabilities)
    contractVersion = try c.decode(String.self, forKey: .contractVersion)
    csrfToken = try c.decodeIfPresent(String.self, forKey: .csrfToken)
    credential = try c.decodeIfPresent(String.self, forKey: .credential)
    expiresAt = try c.decode(Timestamp.self, forKey: .expiresAt)
    // pattern ^1\.[0-9]+$
    let parts = contractVersion.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0] == "1", !parts[1].isEmpty, parts[1].allSatisfy({ $0.isASCII && $0.isNumber }) else {
      throw invalid(decoder, "contract_version must match ^1\\.[0-9]+$: \(contractVersion)")
    }
    // The cookie session has a CSRF token and no credential; an agent token session the reverse (draft 20).
    if let credential {
      guard credential == "agent_token" else { throw invalid(decoder, "unknown credential: \(credential)") }
      guard csrfToken == nil else { throw invalid(decoder, "an agent token session has no csrf_token") }
    } else {
      guard let csrfToken else { throw DecodingError.keyNotFound(CodingKeys.csrfToken, .init(codingPath: decoder.codingPath, debugDescription: "csrf_token is required for a cookie session")) }
      guard csrfToken.count >= 16 else { throw invalid(decoder, "csrf_token shorter than 16") }
    }
  }
}

// MARK: Lists

/// Paged list envelope (`ListMeta` plus `items`).
public struct Page<Item: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
  public var items: [Item]
  public var nextCursor: String?
  public var asOf: Timestamp

  enum CodingKeys: String, CodingKey { case items; case nextCursor = "next_cursor"; case asOf = "as_of" }

  public init(items: [Item], nextCursor: String?, asOf: Timestamp) {
    self.items = items; self.nextCursor = nextCursor; self.asOf = asOf
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    items = try c.decode([Item].self, forKey: .items)
    nextCursor = try c.decode(String?.self, forKey: .nextCursor)
    asOf = try c.decode(Timestamp.self, forKey: .asOf)
  }
}

// MARK: Devices

public struct Device: Codable, Sendable, Equatable {
  public enum Role: String, Codable, Sendable { case companion, repeater, roomServer = "room_server", unknown }
  public enum Reachability: String, Codable, Sendable { case online, stale, offline, unknown }

  public var id: String
  public var role: Role
  public var label: String
  public var capabilityEvidence: [String: Bool]
  public var batteryPercent: Int?
  public var reachability: Reachability
  public var observedAt: Timestamp

  enum CodingKeys: String, CodingKey {
    case id, role, label, reachability
    case capabilityEvidence = "capability_evidence"
    case batteryPercent = "battery_pct"
    case observedAt = "observed_at"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    role = try c.decode(Role.self, forKey: .role)
    label = try c.decode(String.self, forKey: .label)
    capabilityEvidence = try c.decode([String: Bool].self, forKey: .capabilityEvidence)
    batteryPercent = try c.decodeIfPresent(Int.self, forKey: .batteryPercent)
    reachability = try c.decode(Reachability.self, forKey: .reachability)
    observedAt = try c.decode(Timestamp.self, forKey: .observedAt)
    if let b = batteryPercent, !(0...100).contains(b) { throw invalid(decoder, "battery_pct out of range") }
    if id.isEmpty || id.count > 128 { throw invalid(decoder, "id length") }
  }
}

// MARK: Identities

public struct Identity: Codable, Sendable, Equatable {
  public enum SendAuthorization: String, Codable, Sendable {
    case authorized
    case receiveOnly = "receive_only"
    case deviceAbsent = "device_absent"
  }

  public struct Paths: Codable, Sendable, Equatable {
    public enum Backend: String, Codable, Sendable { case available, unavailable }
    public enum Direct: String, Codable, Sendable { case permitted, notPermitted = "not_permitted" }
    public var backend: Backend
    public var direct: Direct
  }

  public var id: String
  public var displayName: String
  public var publicKeyPrefix: String
  public var deviceID: String?
  public var canSend: Bool
  public var primary: Bool?
  public var sendAuthorization: SendAuthorization?
  public var paths: Paths?

  enum CodingKeys: String, CodingKey {
    case id, primary, paths
    case displayName = "display_name"
    case publicKeyPrefix = "public_key_prefix"
    case deviceID = "device_id"
    case canSend = "can_send"
    case sendAuthorization = "send_authorization"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    displayName = try c.decode(String.self, forKey: .displayName)
    publicKeyPrefix = try c.decode(String.self, forKey: .publicKeyPrefix)
    deviceID = try c.decode(String?.self, forKey: .deviceID)
    canSend = try c.decode(Bool.self, forKey: .canSend)
    primary = try c.decodeIfPresent(Bool.self, forKey: .primary)
    sendAuthorization = try c.decodeIfPresent(SendAuthorization.self, forKey: .sendAuthorization)
    paths = try c.decodeIfPresent(Paths.self, forKey: .paths)
    // pattern ^[0-9a-f]{2,16}$
    let hex = Set("0123456789abcdef")
    guard (2...16).contains(publicKeyPrefix.count), publicKeyPrefix.allSatisfy({ hex.contains($0) }) else {
      throw invalid(decoder, "public_key_prefix must match ^[0-9a-f]{2,16}$")
    }
  }
}

// MARK: Conversations and messages

public struct Target: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable { case contact, channel }
  public var kind: Kind
  public var id: String

  public init(kind: Kind, id: String) {
    self.kind = kind
    self.id = id
  }
}

public struct Conversation: Codable, Sendable, Equatable {
  public var id: String
  public var identityID: String
  public var target: Target
  public var title: String
  public var unreadCount: Int
  /// True when the Backend capped `unreadCount` and the true count is higher (Reader API draft 25):
  /// show it as "N+". False when absent.
  public var unreadCountCapped: Bool
  public var lastActivityAt: Timestamp

  enum CodingKeys: String, CodingKey {
    case id, target, title
    case identityID = "identity_id"
    case unreadCount = "unread_count"
    case unreadCountCapped = "unread_count_capped"
    case lastActivityAt = "last_activity_at"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    identityID = try c.decode(String.self, forKey: .identityID)
    target = try c.decode(Target.self, forKey: .target)
    title = try c.decode(String.self, forKey: .title)
    unreadCount = try c.decode(Int.self, forKey: .unreadCount)
    unreadCountCapped = try c.decodeIfPresent(Bool.self, forKey: .unreadCountCapped) ?? false
    lastActivityAt = try c.decode(Timestamp.self, forKey: .lastActivityAt)
    if unreadCount < 0 { throw invalid(decoder, "unread_count below 0") }
  }
}

public struct RelayOrigin: Codable, Sendable, Equatable {
  public var id: String
  public var label: String
}

public struct Message: Codable, Sendable, Equatable {
  public enum Direction: String, Codable, Sendable { case inbound, outbound }
  public enum SourcePath: String, Codable, Sendable { case backend, ble, unknown }
  public struct Content: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case text }
    public var kind: Kind
    public var text: String
  }

  public struct Heard: Codable, Sendable, Equatable {
    public var count: Int
    public var firstHeardAt: Timestamp?
    enum CodingKeys: String, CodingKey { case count; case firstHeardAt = "first_heard_at" }
    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      count = try c.decode(Int.self, forKey: .count)
      firstHeardAt = try c.decode(Timestamp?.self, forKey: .firstHeardAt)
      if count < 0 { throw invalid(decoder, "heard.count below 0") }
    }
  }

  public var messageID: String
  public var conversationID: String
  /// Nil on channel traffic; the key itself is required.
  public var identityID: String?
  public var direction: Direction
  public var senderLabel: String?
  public var sourcePath: SourcePath
  public var observedAt: Timestamp
  public var content: Content
  public var attemptID: String?
  public var packetHash: String?
  public var heard: Heard?
  public var relayOrigin: RelayOrigin?

  enum CodingKeys: String, CodingKey {
    case direction, content, heard
    case messageID = "message_id"
    case conversationID = "conversation_id"
    case identityID = "identity_id"
    case senderLabel = "sender_label"
    case sourcePath = "source_path"
    case observedAt = "observed_at"
    case attemptID = "attempt_id"
    case packetHash = "packet_hash"
    case relayOrigin = "relay_origin"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    messageID = try c.decode(String.self, forKey: .messageID)
    conversationID = try c.decode(String.self, forKey: .conversationID)
    identityID = try c.decode(String?.self, forKey: .identityID)
    direction = try c.decode(Direction.self, forKey: .direction)
    senderLabel = try c.decodeIfPresent(String.self, forKey: .senderLabel)
    sourcePath = try c.decode(SourcePath.self, forKey: .sourcePath)
    observedAt = try c.decode(Timestamp.self, forKey: .observedAt)
    content = try c.decode(Content.self, forKey: .content)
    attemptID = try c.decodeIfPresent(String.self, forKey: .attemptID)
    packetHash = try c.decodeIfPresent(String.self, forKey: .packetHash)
    heard = try c.decodeIfPresent(Heard.self, forKey: .heard)
    relayOrigin = try c.decodeIfPresent(RelayOrigin.self, forKey: .relayOrigin)
    // pattern ^[0-9A-F]{16}$
    if let hash = packetHash {
      let hex = Set("0123456789ABCDEF")
      guard hash.count == 16, hash.allSatisfy({ hex.contains($0) }) else {
        throw invalid(decoder, "packet_hash must match ^[0-9A-F]{16}$")
      }
    }
  }
}

// MARK: Contacts and channels

/// `Contact` (M2 draft). The label, favourite and revision are the caller's own.
public struct Contact: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable { case companion, repeater, roomServer = "room_server", unknown }
  public var id: String
  public var displayName: String
  public var publicKeyPrefix: String
  public var kind: Kind?
  public var favourite: Bool?
  public var label: String?
  public var revision: Int?
  public var lastHeardAt: Timestamp?

  enum CodingKeys: String, CodingKey {
    case id, kind, favourite, label, revision
    case displayName = "display_name"
    case publicKeyPrefix = "public_key_prefix"
    case lastHeardAt = "last_heard_at"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    displayName = try c.decode(String.self, forKey: .displayName)
    publicKeyPrefix = try c.decode(String.self, forKey: .publicKeyPrefix)
    // An unknown kind reads as `unknown`, so a newer Backend does not fail the list.
    if let raw = try c.decodeIfPresent(String.self, forKey: .kind) { kind = Kind(rawValue: raw) ?? .unknown } else { kind = nil }
    favourite = try c.decodeIfPresent(Bool.self, forKey: .favourite)
    label = try c.decodeIfPresent(String.self, forKey: .label)
    revision = try c.decodeIfPresent(Int.self, forKey: .revision)
    lastHeardAt = try c.decode(Timestamp?.self, forKey: .lastHeardAt)
    let hex = Set("0123456789abcdef")
    guard (2...16).contains(publicKeyPrefix.count), publicKeyPrefix.allSatisfy({ hex.contains($0) }) else {
      throw invalid(decoder, "public_key_prefix must match ^[0-9a-f]{2,16}$")
    }
    if let r = revision, r < 0 { throw invalid(decoder, "revision below 0") }
  }
}

/// `Channel` (M2 draft). The key is never part of any answer; `hash` is its first byte's hex.
public struct Channel: Codable, Sendable, Equatable {
  public enum Visibility: String, Codable, Sendable { case `public`, `private` }
  public var id: String
  public var name: String
  public var visibility: Visibility
  public var favourite: Bool?
  public var hash: String?
  public var canShare: Bool?

  enum CodingKeys: String, CodingKey {
    case id, name, visibility, favourite, hash
    case canShare = "can_share"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    visibility = try c.decode(Visibility.self, forKey: .visibility)
    favourite = try c.decodeIfPresent(Bool.self, forKey: .favourite)
    hash = try c.decodeIfPresent(String.self, forKey: .hash)
    canShare = try c.decodeIfPresent(Bool.self, forKey: .canShare)
    if let h = hash {
      let hex = Set("0123456789abcdef")
      guard h.count == 2, h.allSatisfy({ hex.contains($0) }) else { throw invalid(decoder, "hash must match ^[0-9a-f]{2}$") }
    }
  }
}

// MARK: Events

public enum EventKind: Sendable, Equatable, Hashable {
  case message, conversation, deviceStatus, attemptStatus
  case authorizationChanged, resyncRequired, sessionRevoked
  /// A kind this client does not know; never a decoding failure.
  case unknown(type: String)

  public init(wireValue: String) {
    switch wireValue {
    case "message": self = .message
    case "conversation": self = .conversation
    case "device_status": self = .deviceStatus
    case "attempt_status": self = .attemptStatus
    case "authorization_changed": self = .authorizationChanged
    case "resync_required": self = .resyncRequired
    case "session_revoked": self = .sessionRevoked
    default: self = .unknown(type: wireValue)
    }
  }

  public var wireValue: String {
    switch self {
    case .message: "message"
    case .conversation: "conversation"
    case .deviceStatus: "device_status"
    case .attemptStatus: "attempt_status"
    case .authorizationChanged: "authorization_changed"
    case .resyncRequired: "resync_required"
    case .sessionRevoked: "session_revoked"
    case let .unknown(type): type
    }
  }
}

public struct EventEnvelope: Codable, Sendable, Equatable {
  public var eventID: String
  public var kind: EventKind
  public var occurredAt: Timestamp
  /// Conversation id, attempt id or device id by kind; nil for control events.
  public var resourceID: String?
  public var version: Int

  enum CodingKeys: String, CodingKey {
    case kind, version
    case eventID = "event_id"
    case occurredAt = "occurred_at"
    case resourceID = "resource_id"
  }

  public init(eventID: String, kind: EventKind, occurredAt: Timestamp, resourceID: String?, version: Int) {
    self.eventID = eventID; self.kind = kind; self.occurredAt = occurredAt
    self.resourceID = resourceID; self.version = version
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    eventID = try c.decode(String.self, forKey: .eventID)
    kind = try EventKind(wireValue: c.decode(String.self, forKey: .kind))
    occurredAt = try c.decode(Timestamp.self, forKey: .occurredAt)
    resourceID = try c.decodeIfPresent(String.self, forKey: .resourceID)
    version = try c.decode(Int.self, forKey: .version)
    if version < 1 { throw invalid(decoder, "version below 1") }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(eventID, forKey: .eventID)
    try c.encode(kind.wireValue, forKey: .kind)
    try c.encode(occurredAt, forKey: .occurredAt)
    try c.encode(resourceID, forKey: .resourceID)
    try c.encode(version, forKey: .version)
  }
}

// MARK: Requests

struct ReadRequest: Codable, Sendable { var upTo: String; enum CodingKeys: String, CodingKey { case upTo = "up_to" } }

// MARK: Login

/// `LoginStarted`: the answer to `POST /login`, identical whether or not a mail was sent.
public struct LoginStarted: Codable, Sendable, Equatable {
  public var requestID: String
  /// Milliseconds to wait before the first poll (at least 500).
  public var pollAfterMs: Int
  public var expiresAt: Timestamp

  enum CodingKeys: String, CodingKey {
    case requestID = "request_id"
    case pollAfterMs = "poll_after_ms"
    case expiresAt = "expires_at"
  }

  public init(requestID: String, pollAfterMs: Int, expiresAt: Timestamp) {
    self.requestID = requestID
    self.pollAfterMs = pollAfterMs
    self.expiresAt = expiresAt
  }
}

/// `LoginState`: one poll of `GET /login/{request_id}`.
public struct LoginState: Codable, Sendable, Equatable {
  public enum State: String, Codable, Sendable {
    /// Not yet approved; poll again after `pollAfterMs`.
    case pending
    /// The link was confirmed. Since draft 19 no poll carries the session cookie: the user
    /// types the confirmation code, which `confirmLogin` sends. An older Backend (draft 17)
    /// still sets the cookie on this one poll.
    case approved
    /// Signed in already (or approved earlier and handed out); this client did not receive the session.
    case delivered
    /// The request ended without approval, or the id was malformed or unknown.
    case expired
  }

  public var state: State
  public var pollAfterMs: Int?

  enum CodingKeys: String, CodingKey {
    case state
    case pollAfterMs = "poll_after_ms"
  }

  public init(state: State, pollAfterMs: Int? = nil) {
    self.state = state
    self.pollAfterMs = pollAfterMs
  }
}

/// How a sign-in by magic link ended.
public enum LoginOutcome: Sendable, Equatable {
  /// Signed in; the session cookie is held by the transport and the session was read.
  /// Only an older Backend (draft 17) signs in on the poll.
  case signedIn(Session)
  /// The link was confirmed and the session is not there yet: ask the user for the
  /// confirmation code the link's page showed and send it with `confirmLogin`.
  case codeRequired
  /// The link was approved but the approval went to an earlier poll, so this client
  /// has no session. Start a new login.
  case approvalLost
  /// The request expired without approval.
  case expired
}
