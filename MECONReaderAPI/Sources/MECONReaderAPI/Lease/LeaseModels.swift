import Foundation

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
public struct LeasePayload: Codable, Sendable, Equatable {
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
}

/// `LeaseIssued`: the answer to `POST /leases`. `expiresAt` is a convenience copy and is never
/// trusted; only the signed payload counts.
public struct LeaseIssued: Codable, Sendable, Equatable {
  public var lease: String
  public var expiresAt: Timestamp

  enum CodingKeys: String, CodingKey {
    case lease
    case expiresAt = "expires_at"
  }

  public init(lease: String, expiresAt: Timestamp) {
    self.lease = lease
    self.expiresAt = expiresAt
  }
}

/// `LeaseKey`: one public key that verifies leases.
public struct LeaseKey: Codable, Sendable, Equatable {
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

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    keyID = try c.decode(String.self, forKey: .keyID)
    algorithm = try c.decode(String.self, forKey: .algorithm)
    publicKey = try c.decode(String.self, forKey: .publicKey)
    status = try c.decode(String.self, forKey: .status)
    notBefore = try c.decode(Timestamp.self, forKey: .notBefore)
    // Required, but may be null.
    guard c.contains(.notAfter) else {
      throw DecodingError.keyNotFound(CodingKeys.notAfter, .init(codingPath: c.codingPath, debugDescription: "not_after is required"))
    }
    notAfter = try c.decodeIfPresent(Timestamp.self, forKey: .notAfter)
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
public struct LeaseKeyList: Codable, Sendable, Equatable {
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
}
