import Foundation
import MECONReaderClient

// Offline lease (Reader API v1, M3 draft): `POST /leases` and `GET /leases/keys`.
//
// A lease is a Backend-signed statement of what the signed-in user may do through a locally
// connected device while no trusted Backend is reachable. Online, rights never come from a
// lease: every request is authorized by the server as usual.

/// An operation a lease can grant. The contract's closed set; a lease naming anything else
/// grants nothing for it (see `VerifiedLease.permits(operationNamed:identity:)`).
public enum LeaseOperation: String, Sendable, Hashable, CaseIterable {
  /// Show incoming traffic a locally connected device exposes.
  case receive
  /// Send a direct message through a local device.
  case sendDirect = "send.direct"
  /// Send a channel message through a local device.
  case sendChannel = "send.channel"

  /// Whether the operation transmits.
  public var isSend: Bool {
    self != .receive
  }
}

/// One identity a lease covers, with the operation names exactly as signed.
public struct LeaseIdentityGrant: Codable, Sendable, Equatable {
  public var identityID: String
  /// The names as signed, unknown ones included; only `LeaseOperation` names are ever permitted.
  public var operations: [String]

  enum CodingKeys: String, CodingKey {
    case identityID = "identity_id"
    case operations
  }

  public init(identityID: String, operations: [String]) {
    self.identityID = identityID
    self.operations = operations
  }
}

/// `LeasePayload`: the signed content of a lease. Decoded only after its signature verified.
public struct LeasePayload: ReaderAPIAnswer, Encodable, Sendable, Equatable {
  public var leaseID: String
  public var userID: String
  public var issuedAt: Timestamp
  public var expiresAt: Timestamp
  public var keyID: String
  public var contractVersion: String
  public var identities: [LeaseIdentityGrant]
  public var devices: [String]
  public var channels: [String]

  enum CodingKeys: String, CodingKey {
    case leaseID = "lease_id"
    case userID = "user_id"
    case issuedAt = "issued_at"
    case expiresAt = "expires_at"
    case keyID = "key_id"
    case contractVersion = "contract_version"
    case identities, devices, channels
  }

  public init(_ answer: Components.Schemas.LeasePayload) {
    leaseID = answer.leaseId
    userID = answer.userId
    issuedAt = answer.issuedAt
    expiresAt = answer.expiresAt
    keyID = answer.keyId
    contractVersion = answer.contractVersion
    identities = answer.identities.map { LeaseIdentityGrant(identityID: $0.identityId, operations: $0.operations) }
    devices = answer.devices
    channels = answer.channels
  }
}

/// `LeaseIssued`: the answer to `POST /leases`. `expiresAt` is a convenience copy and is never
/// trusted; only the signed payload counts.
public struct LeaseIssued: ReaderAPIAnswer, Sendable, Equatable {
  public var lease: String
  public var expiresAt: Timestamp

  public init(lease: String, expiresAt: Timestamp) {
    self.lease = lease
    self.expiresAt = expiresAt
  }

  public init(_ answer: Components.Schemas.LeaseIssued) {
    self.init(lease: answer.lease, expiresAt: answer.expiresAt)
  }
}

/// `LeaseKey`: one public key that verifies leases.
public struct LeaseKey: ReaderAPIAnswer, Encodable, Sendable, Equatable {
  public var keyID: String
  /// `Ed25519` in this contract; a key with another value never verifies anything.
  public var algorithm: String
  /// The raw 32-byte public key, base64url without padding (43 characters).
  public var publicKey: String
  /// `active` or `retired` (both verify). Any other value never verifies anything.
  public var status: String
  public var notBefore: Timestamp
  /// Null while the key still signs leases.
  public var notAfter: Timestamp?

  enum CodingKeys: String, CodingKey {
    case keyID = "key_id"
    case algorithm
    case publicKey = "public_key"
    case status
    case notBefore = "not_before"
    case notAfter = "not_after"
  }

  public init(keyID: String, algorithm: String = "Ed25519", publicKey: String, status: String,
              notBefore: Timestamp, notAfter: Timestamp?) {
    self.keyID = keyID
    self.algorithm = algorithm
    self.publicKey = publicKey
    self.status = status
    self.notBefore = notBefore
    self.notAfter = notAfter
  }

  public init(_ answer: Components.Schemas.LeaseKey) {
    self.init(keyID: answer.keyId, algorithm: answer.algorithm, publicKey: answer.publicKey, status: answer.status,
              notBefore: answer.notBefore, notAfter: answer.notAfter.value)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(keyID, forKey: .keyID)
    try c.encode(algorithm, forKey: .algorithm)
    try c.encode(publicKey, forKey: .publicKey)
    try c.encode(status, forKey: .status)
    try c.encode(notBefore, forKey: .notBefore)
    try c.encode(notAfter, forKey: .notAfter)
  }

  /// Whether the key may verify a lease at all: Ed25519, and `active` or `retired`.
  var isUsable: Bool {
    algorithm == "Ed25519" && (status == "active" || status == "retired")
  }
}

/// `LeaseKeyList`: the answer to `GET /leases/keys`. Revoked keys are absent.
public struct LeaseKeyList: ReaderAPIAnswer, Encodable, Sendable, Equatable {
  public var keys: [LeaseKey]
  public var asOf: Timestamp

  enum CodingKeys: String, CodingKey {
    case keys
    case asOf = "as_of"
  }

  public init(keys: [LeaseKey], asOf: Timestamp) {
    self.keys = keys
    self.asOf = asOf
  }

  public init(_ answer: Components.Schemas.LeaseKeyList) {
    self.init(keys: answer.keys.map(LeaseKey.init), asOf: answer.asOf)
  }
}
