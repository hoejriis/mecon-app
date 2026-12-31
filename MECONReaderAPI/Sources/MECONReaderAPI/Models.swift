import Foundation
import MECONReaderClient

// The app's models of the pinned openapi.yaml. What the generated client answers becomes one of them in its `init(_ answer:)`,
// which checks what the generated types do not: patterns, bounds and conditions between members.

/// RFC 3339 / ISO-8601 UTC timestamp (with or without fractional seconds).
public typealias Timestamp = ReaderTimestamp

private func invalid(_ decoder: Decoder, _ message: String) -> DecodingError {
  .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: message))
}

// MARK: Health

public struct Health: ReaderAPIAnswer, Sendable, Equatable {
  public enum Status: String, Codable, Sendable { case ok, degraded }
  public var status: Status
  /// Deployed commit, or nil for a local build. The key itself is required.
  public var commit: String?

  public init(status: Status, commit: String?) {
    self.status = status; self.commit = commit
  }

  public init(_ answer: Components.Schemas.Health) throws {
    try self.init(status: same(answer.status), commit: answer.commit)
  }
}

// MARK: Session

public enum CapabilityState: String, Codable, Sendable, Equatable {
  case available, unavailable, forbidden
}

/// Capability members by their wire name. The five M1/M2 members are required;
/// any further member (the contract allows them) is kept in `states`.
public struct SessionCapabilities: Sendable, Equatable {
  public static let required = ["devices", "messaging", "send", "events", "observations"]
  public var states: [String: CapabilityState]

  public init(states: [String: CapabilityState]) {
    self.states = states
  }

  init(_ answer: Components.Schemas.Session.CapabilitiesPayload) throws {
    // By wire name, the members this contract does not have yet included: the payload's own encoding is that dictionary.
    states = try JSONDecoder().decode([String: CapabilityState].self, from: JSONEncoder().encode(answer))
  }
}

public struct Session: ReaderAPIAnswer, Sendable, Equatable {
  public struct User: Sendable, Equatable {
    public var id: String
    public var displayName: String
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

  public init(_ answer: Components.Schemas.Session) throws {
    user = User(id: answer.user.id, displayName: answer.user.displayName)
    capabilities = try SessionCapabilities(answer.capabilities)
    contractVersion = answer.contractVersion
    csrfToken = answer.csrfToken
    credential = answer.credential?.rawValue
    expiresAt = answer.expiresAt
    // pattern ^1\.[0-9]+$
    let parts = contractVersion.split(separator: ".", omittingEmptySubsequences: false)
    try check(parts.count == 2 && parts[0] == "1" && !parts[1].isEmpty && parts[1].allSatisfy { $0.isASCII && $0.isNumber },
              "contract_version must match ^1\\.[0-9]+$: \(contractVersion)")
    // The cookie session has a CSRF token and no credential; an agent token session the reverse (draft 20).
    if credential == nil {
      try check(csrfToken != nil, "csrf_token is required for a cookie session")
      try check((csrfToken?.count ?? 0) >= 16, "csrf_token shorter than 16")
    } else {
      try check(csrfToken == nil, "an agent token session has no csrf_token")
    }
  }
}

// MARK: Lists

/// Paged list envelope (`ListMeta` plus `items`).
public struct Page<Item: Sendable & Equatable>: Sendable, Equatable {
  public var items: [Item]
  public var nextCursor: String?
  public var asOf: Timestamp

  public init(items: [Item], nextCursor: String?, asOf: Timestamp) {
    self.items = items; self.nextCursor = nextCursor; self.asOf = asOf
  }

  init(_ meta: Components.Schemas.ListMeta, _ items: [Item.Answer]) throws where Item: ReaderAPIAnswer {
    try self.init(items: items.map(Item.init), nextCursor: meta.nextCursor, asOf: meta.asOf)
  }
}

// MARK: Devices

public struct Device: ReaderAPIAnswer, Sendable, Equatable {
  public enum Role: String, Codable, Sendable { case companion, repeater, roomServer = "room_server", unknown }
  public enum Reachability: String, Codable, Sendable { case online, stale, offline, unknown }

  public var id: String
  public var role: Role
  public var label: String
  public var capabilityEvidence: [String: Bool]
  public var batteryPercent: Int?
  public var reachability: Reachability
  public var observedAt: Timestamp

  public init(_ answer: Components.Schemas.Device) throws {
    id = answer.id
    role = try same(answer.role)
    label = answer.label
    capabilityEvidence = answer.capabilityEvidence.additionalProperties
    batteryPercent = answer.batteryPct
    reachability = try same(answer.reachability)
    observedAt = answer.observedAt
    try check((1...128).contains(id.count), "id length")
    try check(batteryPercent.map((0...100).contains) ?? true, "battery_pct out of range")
  }
}

// MARK: Identities

public struct Identity: ReaderAPIAnswer, Sendable, Equatable {
  public enum SendAuthorization: String, Codable, Sendable {
    case authorized
    case receiveOnly = "receive_only"
    case deviceAbsent = "device_absent"
  }

  public struct Paths: Sendable, Equatable {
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

  public init(_ answer: Components.Schemas.Identity) throws {
    id = answer.id
    displayName = answer.displayName
    publicKeyPrefix = answer.publicKeyPrefix
    deviceID = answer.deviceId
    canSend = answer.canSend
    primary = answer.primary
    sendAuthorization = try answer.sendAuthorization.map(same)
    paths = try answer.paths.map { try Paths(backend: same($0.backend), direct: same($0.direct)) }
    try check((2...16).contains(publicKeyPrefix.count) && isLowerHex(publicKeyPrefix), "public_key_prefix must match ^[0-9a-f]{2,16}$")
  }
}

// MARK: Conversations and messages

public struct Target: ReaderAPIAnswer, Encodable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable { case contact, channel }
  public var kind: Kind
  public var id: String

  public init(kind: Kind, id: String) {
    self.kind = kind
    self.id = id
  }

  public init(_ answer: Components.Schemas.Target) throws {
    try self.init(kind: same(answer.kind), id: answer.id)
  }
}

public struct Conversation: ReaderAPIAnswer, Sendable, Equatable {
  public var id: String
  public var identityID: String
  public var target: Target
  public var title: String
  public var unreadCount: Int
  /// True when the Backend capped `unreadCount` and the true count is higher (Reader API draft 25):
  /// show it as "N+". False when absent.
  public var unreadCountCapped: Bool
  public var lastActivityAt: Timestamp

  public init(_ answer: Components.Schemas.Conversation) throws {
    id = answer.id
    identityID = answer.identityId
    target = try Target(answer.target)
    title = answer.title
    unreadCount = answer.unreadCount
    unreadCountCapped = answer.unreadCountCapped ?? false
    lastActivityAt = answer.lastActivityAt
    try check(unreadCount >= 0, "unread_count below 0")
  }
}

public struct RelayOrigin: ReaderAPIAnswer, Sendable, Equatable {
  public var id: String
  public var label: String

  public init(_ answer: Components.Schemas.RelayOrigin) {
    id = answer.id
    label = answer.label
  }
}

public struct Message: ReaderAPIAnswer, Sendable, Equatable {
  public enum Direction: String, Codable, Sendable { case inbound, outbound }
  public enum SourcePath: String, Codable, Sendable { case backend, ble, unknown }
  public struct Content: Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case text }
    public var kind: Kind
    public var text: String
  }

  public struct Heard: Sendable, Equatable {
    public var count: Int
    public var firstHeardAt: Timestamp?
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

  public init(_ answer: Components.Schemas.Message) throws {
    messageID = answer.messageId
    conversationID = answer.conversationId
    identityID = answer.identityId
    direction = try same(answer.direction)
    senderLabel = answer.senderLabel
    sourcePath = try same(answer.sourcePath)
    observedAt = answer.observedAt
    content = try Content(kind: same(answer.content.kind), text: answer.content.text)
    attemptID = answer.attemptId
    packetHash = answer.packetHash
    heard = answer.heard.map { Heard(count: $0.count, firstHeardAt: $0.firstHeardAt) }
    relayOrigin = answer.relayOrigin.map(RelayOrigin.init)
    let hex = Set("0123456789ABCDEF")
    try check(packetHash.map { $0.count == 16 && $0.allSatisfy(hex.contains) } ?? true, "packet_hash must match ^[0-9A-F]{16}$")
    try check((heard?.count ?? 0) >= 0, "heard.count below 0")
  }
}

// MARK: Contacts and channels

/// `Contact` (M2 draft). The label, favourite and revision are the caller's own.
public struct Contact: ReaderAPIAnswer, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable { case companion, repeater, roomServer = "room_server", unknown }
  public var id: String
  public var displayName: String
  public var publicKeyPrefix: String
  public var kind: Kind?
  public var favourite: Bool?
  public var label: String?
  public var revision: Int?
  public var lastHeardAt: Timestamp?

  public init(_ answer: Components.Schemas.Contact) throws {
    id = answer.id
    displayName = answer.displayName
    publicKeyPrefix = answer.publicKeyPrefix
    // An unknown kind reads as `unknown`, so a newer Backend does not fail the list.
    kind = answer.kind.map { Kind(rawValue: $0) ?? .unknown }
    favourite = answer.favourite
    label = answer.label
    revision = answer.revision
    lastHeardAt = answer.lastHeardAt
    try check((2...16).contains(publicKeyPrefix.count) && isLowerHex(publicKeyPrefix), "public_key_prefix must match ^[0-9a-f]{2,16}$")
    try check((revision ?? 0) >= 0, "revision below 0")
  }
}

/// `Channel` (M2 draft). The key is never part of any answer; `hash` is its first byte's hex.
public struct Channel: ReaderAPIAnswer, Sendable, Equatable {
  public enum Visibility: String, Codable, Sendable { case `public`, `private` }
  public var id: String
  public var name: String
  public var visibility: Visibility
  public var favourite: Bool?
  public var hash: String?
  public var canShare: Bool?

  public init(_ answer: Components.Schemas.Channel) throws {
    id = answer.id
    name = answer.name
    visibility = try same(answer.visibility)
    favourite = answer.favourite
    hash = answer.hash
    canShare = answer.canShare
    try check(hash.map { $0.count == 2 && isLowerHex($0) } ?? true, "hash must match ^[0-9a-f]{2}$")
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
public struct LoginState: ReaderAPIAnswer, Sendable, Equatable {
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

  public init(state: State, pollAfterMs: Int? = nil) {
    self.state = state
    self.pollAfterMs = pollAfterMs
  }

  public init(_ answer: Components.Schemas.LoginState) throws {
    try self.init(state: same(answer.state), pollAfterMs: answer.pollAfterMs)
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
