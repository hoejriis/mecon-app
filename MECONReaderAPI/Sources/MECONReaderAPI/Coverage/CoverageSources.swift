import Foundation

// Models of the Reader API's M10 draft (native coverage credentials): the schemas `CoverageSource`,
// `CoverageCredential`, `IssuedCoverageCredential`, `CoverageCredentialRef` and `CoverageConsent`.
// Members are mapped exactly; a missing required member, a wrong type or a value outside a closed enum or a
// stated bound fails decoding.

private func invalid(_ decoder: Decoder, _ message: String) -> DecodingError {
  .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: message))
}

/// A credential value: the bearer secret of the native upload route. It prints as nothing, in every form.
public struct CoverageCredentialSecret: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  private let text: String

  public init(_ text: String) {
    self.text = text
  }

  /// The value itself. Call it only to hand the value to the store that keeps it or to the upload transport.
  public func reveal() -> String {
    text
  }

  public var description: String {
    "<credential value withheld>"
  }

  public var debugDescription: String {
    description
  }

  public var customMirror: Mirror {
    Mirror(self, children: [])
  }
}

/// `CoverageSourceId`: `src_` and 16 lower-case hex digits.
enum CoverageSourceIDPattern {
  static func isValid(_ text: String) -> Bool {
    guard text.hasPrefix("src_") else { return false }
    let hex = text.dropFirst(4)
    return hex.count == 16 && hex.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

/// One credential of a source, as every answer but the issuing one shows it: never with the value.
public struct CoverageCredential: Decodable, Sendable, Equatable {
  public enum State: String, Decodable, Sendable { case active, revoked, expired }

  public var id: String
  /// Always `native` here.
  public var kind: String
  public var createdAt: Timestamp
  /// Nil when the credential has no expiry.
  public var expiresAt: Timestamp?
  public var state: State
  public var revokedAt: Timestamp?

  enum CodingKeys: String, CodingKey {
    case id, kind, state
    case createdAt = "created_at"
    case expiresAt = "expires_at"
    case revokedAt = "revoked_at"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    kind = try c.decode(String.self, forKey: .kind)
    createdAt = try c.decode(Timestamp.self, forKey: .createdAt)
    // Both are required members that may be null.
    expiresAt = try c.decode(Timestamp?.self, forKey: .expiresAt)
    state = try c.decode(State.self, forKey: .state)
    revokedAt = try c.decode(Timestamp?.self, forKey: .revokedAt)
    guard (1...128).contains(id.count) else { throw invalid(decoder, "credential id must be 1 to 128 characters") }
    guard kind == "native" else { throw invalid(decoder, "credential kind must be native: \(kind)") }
  }
}

/// `IssuedCoverageCredential`: the one answer that carries a credential's value.
public struct IssuedCoverageCredential: Decodable, Sendable, Equatable {
  public struct Credential: Decodable, Sendable, Equatable {
    public var id: String
    public var kind: String
    public var createdAt: Timestamp
    public var expiresAt: Timestamp?
    public var value: CoverageCredentialSecret

    enum CodingKeys: String, CodingKey {
      case id, kind, value
      case createdAt = "created_at"
      case expiresAt = "expires_at"
    }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      id = try c.decode(String.self, forKey: .id)
      kind = try c.decode(String.self, forKey: .kind)
      createdAt = try c.decode(Timestamp.self, forKey: .createdAt)
      expiresAt = try c.decode(Timestamp?.self, forKey: .expiresAt)
      let text = try c.decode(String.self, forKey: .value)
      value = CoverageCredentialSecret(text)
      guard (1...128).contains(id.count) else { throw invalid(decoder, "credential id must be 1 to 128 characters") }
      guard kind == "native" else { throw invalid(decoder, "credential kind must be native: \(kind)") }
      guard (32...512).contains(text.count) else { throw invalid(decoder, "credential value must be 32 to 512 characters") }
    }
  }

  public var sourceID: String
  public var credential: Credential

  enum CodingKeys: String, CodingKey {
    case sourceID = "source_id"
    case credential
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    sourceID = try c.decode(String.self, forKey: .sourceID)
    credential = try c.decode(Credential.self, forKey: .credential)
    guard CoverageSourceIDPattern.isValid(sourceID) else { throw invalid(decoder, "source_id must match ^src_[0-9a-f]{16}$") }
  }
}

/// `CoverageCredentialRef`: the replay of an issuing request. The value is gone for good.
public struct CoverageCredentialRef: Decodable, Sendable, Equatable {
  public var sourceID: String
  public var credential: CoverageCredential

  enum CodingKeys: String, CodingKey {
    case sourceID = "source_id"
    case credential
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    sourceID = try c.decode(String.self, forKey: .sourceID)
    credential = try c.decode(CoverageCredential.self, forKey: .credential)
    guard CoverageSourceIDPattern.isValid(sourceID) else { throw invalid(decoder, "source_id must match ^src_[0-9a-f]{16}$") }
  }
}

/// `CoverageConsent`: the coverage ingestion contract's consent record. Times are Unix seconds.
public struct CoverageConsent: Decodable, Sendable, Equatable {
  public var sourceID: String
  public var grantedBy: String
  public var grantedAt: Int
  public var noticeVersion: String
  /// Always `deployment_storage`.
  public var scope: String
  public var withdrawnAt: Int?
  public var withdrawnWithDeletion: Bool?

  /// Consent was withdrawn (with or without deletion) and not recorded again.
  public var isWithdrawn: Bool {
    withdrawnAt != nil
  }

  enum CodingKeys: String, CodingKey {
    case scope
    case sourceID = "source_id"
    case grantedBy = "granted_by"
    case grantedAt = "granted_at"
    case noticeVersion = "notice_version"
    case withdrawnAt = "withdrawn_at"
    case withdrawnWithDeletion = "withdrawn_with_deletion"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    sourceID = try c.decode(String.self, forKey: .sourceID)
    grantedBy = try c.decode(String.self, forKey: .grantedBy)
    grantedAt = try c.decode(Int.self, forKey: .grantedAt)
    noticeVersion = try c.decode(String.self, forKey: .noticeVersion)
    scope = try c.decode(String.self, forKey: .scope)
    withdrawnAt = try c.decodeIfPresent(Int.self, forKey: .withdrawnAt)
    withdrawnWithDeletion = try c.decodeIfPresent(Bool.self, forKey: .withdrawnWithDeletion)
    guard CoverageSourceIDPattern.isValid(sourceID) else { throw invalid(decoder, "source_id must match ^src_[0-9a-f]{16}$") }
    guard (1...64).contains(grantedBy.count) else { throw invalid(decoder, "granted_by must be 1 to 64 characters") }
    guard (1...64).contains(noticeVersion.count) else { throw invalid(decoder, "notice_version must be 1 to 64 characters") }
    guard scope == CoverageConsent.requiredScope else { throw invalid(decoder, "scope must be deployment_storage: \(scope)") }
    guard grantedAt >= 1_577_836_800, withdrawnAt.map({ $0 >= 1_577_836_800 }) ?? true else { throw invalid(decoder, "time before 2020") }
  }

  /// The only scope a consent covers: storage in this Deployment.
  public static let requiredScope = "deployment_storage"
}

/// `CoverageSource`: one of the caller's own sources.
public struct CoverageSource: Decodable, Sendable, Equatable {
  public enum State: String, Decodable, Sendable { case active, retired }

  public var sourceID: String
  /// Always `user` here.
  public var scope: String
  public var label: String?
  public var createdAt: Timestamp
  public var state: State
  /// Nil until consent is first recorded.
  public var consent: CoverageConsent?
  /// Newest first, the revoked ones included. At most one is active.
  public var credentials: [CoverageCredential]

  /// The credential that works now, if any.
  public var activeCredential: CoverageCredential? {
    credentials.first { $0.state == .active }
  }

  enum CodingKeys: String, CodingKey {
    case scope, label, state, consent, credentials
    case sourceID = "source_id"
    case createdAt = "created_at"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    sourceID = try c.decode(String.self, forKey: .sourceID)
    scope = try c.decode(String.self, forKey: .scope)
    label = try c.decode(String?.self, forKey: .label)
    createdAt = try c.decode(Timestamp.self, forKey: .createdAt)
    state = try c.decode(State.self, forKey: .state)
    consent = try c.decode(CoverageConsent?.self, forKey: .consent)
    credentials = try c.decode([CoverageCredential].self, forKey: .credentials)
    guard CoverageSourceIDPattern.isValid(sourceID) else { throw invalid(decoder, "source_id must match ^src_[0-9a-f]{16}$") }
    guard scope == "user" else { throw invalid(decoder, "scope must be user: \(scope)") }
    guard (label?.count ?? 0) <= 64 else { throw invalid(decoder, "label longer than 64") }
  }
}

/// `CoverageSourceList`: not paged; newest first.
public struct CoverageSourceList: Decodable, Sendable, Equatable {
  public var items: [CoverageSource]
  public var nextCursor: String?
  public var asOf: Timestamp

  enum CodingKeys: String, CodingKey {
    case items
    case nextCursor = "next_cursor"
    case asOf = "as_of"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    items = try c.decode([CoverageSource].self, forKey: .items)
    nextCursor = try c.decode(String?.self, forKey: .nextCursor)
    asOf = try c.decode(Timestamp.self, forKey: .asOf)
  }
}
