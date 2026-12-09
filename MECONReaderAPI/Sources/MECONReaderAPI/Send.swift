import Foundation

// Models for the Backend-path send and the local-send report (contract `messaging`:
// `GET /send-options`, `POST /send-attempts`, `GET /send-attempts/{id}`,
// `POST /local-send-reports`). Sending is never retried automatically: see
// `ReaderAPIError.isDefiniteSendRefusal`.

/// The state of one send, as the contract's `SendStatus`.
///
/// `unknown` and `timed_out` do not prove that nothing was transmitted: never show them as
/// failed and never resend because of them. A value this package does not know decodes as
/// `unknown`, the reading that never invites a resend.
public enum SendStatus: String, Sendable, Equatable, Codable {
  case queued
  case dutyHeld = "duty_held"
  case transmitted, acked
  case timedOut = "timed_out"
  case failed, unknown

  public init(from decoder: Decoder) throws {
    let raw = try decoder.singleValueContainer().decode(String.self)
    self = SendStatus(rawValue: raw) ?? .unknown
  }

  /// The status to show for a send to `targetKind`. A channel send has no
  /// per-recipient ACK, so an `acked` channel attempt reads as transmitted.
  public func shown(for targetKind: Target.Kind) -> SendStatus {
    self == .acked && targetKind == .channel ? .transmitted : self
  }

  /// Whether the send has definitely ended. `unknown` and `timed_out` are final in
  /// the sense that nothing more is expected, but they are not failures.
  public var isFinal: Bool {
    switch self {
    case .queued, .dutyHeld: false
    case .transmitted, .acked, .timedOut, .failed, .unknown: true
    }
  }
}

/// `POST /send-attempts` body. `Idempotency-Key` is always `clientAttemptID`.
public struct SendRequest: Sendable, Equatable {
  public var clientDraftID: String
  public var clientAttemptID: String
  public var identityID: String
  public var target: Target
  public var text: String
  /// A scope listed by `GET /send-options`; nil sends in the default scope.
  public var scopeID: String?

  public init(clientDraftID: String, clientAttemptID: String, identityID: String, target: Target,
              text: String, scopeID: String? = nil) {
    self.clientDraftID = clientDraftID
    self.clientAttemptID = clientAttemptID
    self.identityID = identityID
    self.target = target
    self.text = text
    self.scopeID = scopeID
  }
}

/// One Backend-path send and what the Backend has seen of it.
public struct SendAttempt: Codable, Sendable, Equatable {
  public struct Evidence: Codable, Sendable, Equatable {
    public enum Source: String, Codable, Sendable { case device, unsupported }
    public var acceptedAt: Timestamp
    public var firstTransmittedAt: Timestamp?
    public var transmissions: Int?
    public var ackedAt: Timestamp?
    public var relayOrigin: RelayOrigin?
    /// For a failed or held attempt: the reason code, a colon, and words.
    public var detail: String?
    public var source: Source

    /// The reason code that starts `detail` (for example `contact_not_held`), if any.
    public var reasonCode: String? {
      guard let detail, let colon = detail.firstIndex(of: ":") else { return nil }
      let code = detail[..<colon]
      return code.isEmpty || code.contains(" ") ? nil : String(code)
    }

    enum CodingKeys: String, CodingKey {
      case acceptedAt = "accepted_at"
      case firstTransmittedAt = "first_transmitted_at"
      case transmissions
      case ackedAt = "acked_at"
      case relayOrigin = "relay_origin"
      case detail, source
    }
  }

  public var id: String
  public var clientAttemptID: String
  public var identityID: String
  public var status: SendStatus
  public var statusEvidence: Evidence
  /// While held for a repeater (`duty_held`): when the hold ends.
  public var expiresAt: Timestamp?
  public var scopeID: String?
  public var createdAt: Timestamp
  public var updatedAt: Timestamp

  enum CodingKeys: String, CodingKey {
    case id
    case clientAttemptID = "client_attempt_id"
    case path
    case identityID = "identity_id"
    case status
    case statusEvidence = "status_evidence"
    case expiresAt = "expires_at"
    case scopeID = "scope_id"
    case createdAt = "created_at"
    case updatedAt = "updated_at"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    // The contract fixes `path` to `backend`; anything else is not a Backend-path attempt.
    let path = try c.decode(String.self, forKey: .path)
    guard path == "backend" else {
      throw DecodingError.dataCorruptedError(forKey: .path, in: c, debugDescription: "path must be backend")
    }
    id = try c.decode(String.self, forKey: .id)
    clientAttemptID = try c.decode(String.self, forKey: .clientAttemptID)
    identityID = try c.decode(String.self, forKey: .identityID)
    status = try c.decode(SendStatus.self, forKey: .status)
    statusEvidence = try c.decode(Evidence.self, forKey: .statusEvidence)
    expiresAt = try c.decodeIfPresent(Timestamp.self, forKey: .expiresAt)
    scopeID = try c.decodeIfPresent(String.self, forKey: .scopeID)
    createdAt = try c.decode(Timestamp.self, forKey: .createdAt)
    updatedAt = try c.decode(Timestamp.self, forKey: .updatedAt)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(clientAttemptID, forKey: .clientAttemptID)
    try c.encode("backend", forKey: .path)
    try c.encode(identityID, forKey: .identityID)
    try c.encode(status, forKey: .status)
    try c.encode(statusEvidence, forKey: .statusEvidence)
    try c.encodeIfPresent(expiresAt, forKey: .expiresAt)
    try c.encodeIfPresent(scopeID, forKey: .scopeID)
    try c.encode(createdAt, forKey: .createdAt)
    try c.encode(updatedAt, forKey: .updatedAt)
  }
}

/// A region scope a send may use, narrowest `breadth` first.
public struct RegionScope: Codable, Sendable, Equatable {
  public var id: String
  public var label: String
  public var breadth: Int
  public var isDefault: Bool
  /// Broader than the default: ask the user before sending in it.
  public var widerThanDefault: Bool

  enum CodingKeys: String, CodingKey {
    case id, label, breadth
    case isDefault = "default"
    case widerThanDefault = "wider_than_default"
  }
}

/// How many UTF-8 bytes of text one send may carry. Count bytes, never characters.
public struct SendBudget: Codable, Sendable, Equatable {
  public struct Overhead: Codable, Sendable, Equatable {
    public var senderLabelBytes: Int
    public var scopeBytes: Int
    public var framingBytes: Int

    enum CodingKeys: String, CodingKey {
      case senderLabelBytes = "sender_label_bytes"
      case scopeBytes = "scope_bytes"
      case framingBytes = "framing_bytes"
    }
  }

  public var maxBytes: Int
  public var nativePayloadBytes: Int
  public var overhead: Overhead

  /// Bytes left for `text`; negative when it is over the budget.
  public func remaining(for text: String) -> Int {
    maxBytes - text.utf8.count
  }

  /// Whether `text` fits. An over-budget text is refused, never split or cut.
  public func fits(_ text: String) -> Bool {
    !text.isEmpty && remaining(for: text) >= 0
  }

  enum CodingKeys: String, CodingKey {
    case unit, encoding
    case maxBytes = "max_bytes"
    case nativePayloadBytes = "native_payload_bytes"
    case overhead
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    guard try c.decode(String.self, forKey: .unit) == "bytes",
          try c.decode(String.self, forKey: .encoding) == "utf-8"
    else {
      throw DecodingError.dataCorruptedError(forKey: .unit, in: c, debugDescription: "budget must count UTF-8 bytes")
    }
    maxBytes = try c.decode(Int.self, forKey: .maxBytes)
    nativePayloadBytes = try c.decode(Int.self, forKey: .nativePayloadBytes)
    overhead = try c.decode(Overhead.self, forKey: .overhead)
    guard maxBytes >= 1 else {
      throw DecodingError.dataCorruptedError(forKey: .maxBytes, in: c, debugDescription: "max_bytes must be at least 1")
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode("bytes", forKey: .unit)
    try c.encode("utf-8", forKey: .encoding)
    try c.encode(maxBytes, forKey: .maxBytes)
    try c.encode(nativePayloadBytes, forKey: .nativePayloadBytes)
    try c.encode(overhead, forKey: .overhead)
  }
}

/// `GET /send-options`: what a send as one identity to one target can carry.
public struct SendOptions: Codable, Sendable, Equatable {
  public enum Authorization: String, Codable, Sendable {
    case authorized
    case receiveOnly = "receive_only"
    case deviceAbsent = "device_absent"
  }

  public struct PathState: Codable, Sendable, Equatable {
    public var state: String
    public var reason: String?
    public var isAvailable: Bool {
      state == "available"
    }
  }

  public struct DirectPath: Codable, Sendable, Equatable {
    public var state: String
    public var deviceID: String?
    public var reason: String?
    public var isPermitted: Bool {
      state == "permitted"
    }

    enum CodingKeys: String, CodingKey {
      case state
      case deviceID = "device_id"
      case reason
    }
  }

  public struct Paths: Codable, Sendable, Equatable {
    public var backend: PathState
    /// Absent on a Backend without the relay path: read as unavailable.
    public var relay: PathState?
    public var direct: DirectPath
  }

  public var identityID: String
  public var target: Target
  public var sendAuthorization: Authorization
  public var scopeID: String?
  public var scopes: [RegionScope]
  /// Nil when the identity is not authorized.
  public var budget: SendBudget?
  public var paths: Paths
  public var asOf: Timestamp

  /// The scope the budget is for.
  public var defaultScope: RegionScope? {
    scopes.first(where: \.isDefault)
  }

  enum CodingKeys: String, CodingKey {
    case identityID = "identity_id"
    case target
    case sendAuthorization = "send_authorization"
    case scopeID = "scope_id"
    case scopes, budget, paths
    case asOf = "as_of"
  }
}

/// `POST /local-send-reports` body: a send the Reader's own device made over Bluetooth or
/// USB. A report is a record, never a send, so repeating it is always safe.
public struct LocalSendReport: Sendable, Equatable {
  public enum LocalPath: String, Codable, Sendable { case ble, usb }
  /// What the device reported. `unknown` is never shown as failed.
  public enum Status: String, Codable, Sendable {
    case transmitted, acked
    case timedOut = "timed_out"
    case failed, unknown
  }

  public var clientDraftID: String
  public var clientAttemptID: String
  public var identityID: String
  public var target: Target
  public var text: String
  public var scopeID: String?
  /// The native packet hash, 16 hex digits.
  public var packetHash: String?
  public var localPath: LocalPath
  public var status: Status
  public var sentAt: Date

  public init(clientDraftID: String, clientAttemptID: String, identityID: String, target: Target, text: String,
              scopeID: String? = nil, packetHash: String? = nil, localPath: LocalPath, status: Status, sentAt: Date) {
    self.clientDraftID = clientDraftID
    self.clientAttemptID = clientAttemptID
    self.identityID = identityID
    self.target = target
    self.text = text
    self.scopeID = scopeID
    self.packetHash = packetHash
    self.localPath = localPath
    self.status = status
    self.sentAt = sentAt
  }
}

/// The Backend's record of a local-send report.
public struct LocalSendRecord: Codable, Sendable, Equatable {
  public var id: String
  public var clientAttemptID: String
  public var path: LocalSendReport.LocalPath
  public var identityID: String
  public var status: SendStatus
  /// The Backend already held its own observation of this transmission.
  public var matched: Bool
  public var messageID: String?
  public var createdAt: Timestamp
  public var updatedAt: Timestamp

  enum CodingKeys: String, CodingKey {
    case id
    case clientAttemptID = "client_attempt_id"
    case path
    case identityID = "identity_id"
    case status, matched
    case messageID = "message_id"
    case backendTransmissions = "backend_transmissions"
    case createdAt = "created_at"
    case updatedAt = "updated_at"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    // A report never transmits; a record claiming otherwise is not one this package trusts.
    guard try c.decode(Int.self, forKey: .backendTransmissions) == 0 else {
      throw DecodingError.dataCorruptedError(forKey: .backendTransmissions, in: c,
                                             debugDescription: "a local-send record never transmits")
    }
    id = try c.decode(String.self, forKey: .id)
    clientAttemptID = try c.decode(String.self, forKey: .clientAttemptID)
    path = try c.decode(LocalSendReport.LocalPath.self, forKey: .path)
    identityID = try c.decode(String.self, forKey: .identityID)
    status = try c.decode(SendStatus.self, forKey: .status)
    matched = try c.decode(Bool.self, forKey: .matched)
    messageID = try c.decodeIfPresent(String.self, forKey: .messageID)
    createdAt = try c.decode(Timestamp.self, forKey: .createdAt)
    updatedAt = try c.decode(Timestamp.self, forKey: .updatedAt)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(clientAttemptID, forKey: .clientAttemptID)
    try c.encode(path, forKey: .path)
    try c.encode(identityID, forKey: .identityID)
    try c.encode(status, forKey: .status)
    try c.encode(matched, forKey: .matched)
    try c.encode(messageID, forKey: .messageID)
    try c.encode(0, forKey: .backendTransmissions)
    try c.encode(createdAt, forKey: .createdAt)
    try c.encode(updatedAt, forKey: .updatedAt)
  }
}

/// The optional members of a refused send's error body (`SendRefusal`).
public struct SendRefusalDetail: Codable, Sendable, Equatable {
  public var budget: SendBudget?
  public var usedBytes: Int?

  enum CodingKeys: String, CodingKey {
    case budget
    case usedBytes = "used_bytes"
  }
}

// MARK: Wire bodies

struct SendRequestBody: Encodable {
  let request: SendRequest

  enum CodingKeys: String, CodingKey {
    case clientDraftID = "client_draft_id"
    case clientAttemptID = "client_attempt_id"
    case identityID = "identity_id"
    case target, content
    case scopeID = "scope_id"
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(request.clientDraftID, forKey: .clientDraftID)
    try c.encode(request.clientAttemptID, forKey: .clientAttemptID)
    try c.encode(request.identityID, forKey: .identityID)
    try c.encode(request.target, forKey: .target)
    try c.encode(["kind": "text", "text": request.text], forKey: .content)
    try c.encodeIfPresent(request.scopeID, forKey: .scopeID)
  }
}

struct LocalSendReportBody: Encodable {
  let report: LocalSendReport

  enum CodingKeys: String, CodingKey {
    case clientDraftID = "client_draft_id"
    case clientAttemptID = "client_attempt_id"
    case identityID = "identity_id"
    case target, content
    case scopeID = "scope_id"
    case packetHash = "packet_hash"
    case localPath = "local_path"
    case status
    case sentAt = "sent_at"
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(report.clientDraftID, forKey: .clientDraftID)
    try c.encode(report.clientAttemptID, forKey: .clientAttemptID)
    try c.encode(report.identityID, forKey: .identityID)
    try c.encode(report.target, forKey: .target)
    try c.encode(["kind": "text", "text": report.text], forKey: .content)
    try c.encodeIfPresent(report.scopeID, forKey: .scopeID)
    try c.encodeIfPresent(report.packetHash, forKey: .packetHash)
    try c.encode(report.localPath, forKey: .localPath)
    try c.encode(report.status, forKey: .status)
    try c.encode(Timestamp(report.sentAt), forKey: .sentAt)
  }
}

public extension ReaderAPIError {
  /// Whether a failed `POST /send-attempts` definitely created no attempt.
  ///
  /// Only the contract's 4xx answers (400, 401, 403, 404, 409, 422, and 429) and errors
  /// raised before anything was sent are definite. Everything else (any 5xx, a timeout, a lost or
  /// unreadable answer) is ambiguous: the attempt may exist. Answer an ambiguous result by
  /// posting the same `SendRequest` again, which the Backend deduplicates, never by
  /// creating a new attempt.
  var isDefiniteSendRefusal: Bool {
    switch self {
    case .unauthenticated, .forbidden, .notFound, .conflict, .invalidRequest, .overBudget, .rateLimited: true
    case let .unexpectedStatus(status, _): status == 400
    case .invalidArgument, .unsupportedOperation, .insecureBaseURL: true
    case .gone, .server, .decoding, .timeout, .transport, .limitExceeded: false
    }
  }
}
