import Foundation
import MECONReaderClient

// Models of the Reader API's M10 draft (native coverage credentials): the schemas `CoverageSource`,
// `CoverageCredential`, `IssuedCoverageCredential`, `CoverageCredentialRef` and `CoverageConsent`.
// Members are mapped exactly; a missing required member, a wrong type or a value outside a closed enum or a
// stated bound fails decoding.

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
public struct CoverageCredential: ReaderAPIAnswer, Sendable, Equatable {
  public enum State: String, Decodable, Sendable { case active, revoked, expired }

  public var id: String
  /// Always `native` here.
  public var kind: String
  public var createdAt: Timestamp
  /// Nil when the credential has no expiry.
  public var expiresAt: Timestamp?
  public var state: State
  public var revokedAt: Timestamp?

  public init(_ answer: Components.Schemas.CoverageCredential) throws {
    id = answer.id
    kind = answer.kind.rawValue
    createdAt = answer.createdAt
    expiresAt = answer.expiresAt.value
    state = try same(answer.state)
    revokedAt = answer.revokedAt.value
    try check((1...128).contains(id.count), "credential id must be 1 to 128 characters")
  }
}

/// `IssuedCoverageCredential`: the one answer that carries a credential's value.
public struct IssuedCoverageCredential: ReaderAPIAnswer, Sendable, Equatable {
  public struct Credential: Sendable, Equatable {
    public var id: String
    public var kind: String
    public var createdAt: Timestamp
    public var expiresAt: Timestamp?
    public var value: CoverageCredentialSecret

    init(_ answer: Components.Schemas.IssuedCoverageCredential.CredentialPayload) throws {
      id = answer.id
      kind = answer.kind.rawValue
      createdAt = answer.createdAt
      expiresAt = answer.expiresAt.value
      value = CoverageCredentialSecret(answer.value)
      try check((1...128).contains(id.count), "credential id must be 1 to 128 characters")
      try check((32...512).contains(answer.value.count), "credential value must be 32 to 512 characters")
    }
  }

  public var sourceID: String
  public var credential: Credential

  public init(_ answer: Components.Schemas.IssuedCoverageCredential) throws {
    sourceID = answer.sourceId
    credential = try Credential(answer.credential)
    try check(CoverageSourceIDPattern.isValid(sourceID), "source_id must match ^src_[0-9a-f]{16}$")
  }
}

/// `CoverageCredentialRef`: the replay of an issuing request. The value is gone for good.
public struct CoverageCredentialRef: ReaderAPIAnswer, Sendable, Equatable {
  public var sourceID: String
  public var credential: CoverageCredential

  public init(_ answer: Components.Schemas.CoverageCredentialRef) throws {
    sourceID = answer.sourceId
    credential = try CoverageCredential(answer.credential)
    try check(CoverageSourceIDPattern.isValid(sourceID), "source_id must match ^src_[0-9a-f]{16}$")
  }
}

/// `CoverageConsent`: the coverage ingestion contract's consent record. Times are Unix seconds.
public struct CoverageConsent: ReaderAPIAnswer, Sendable, Equatable {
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

  public init(_ answer: Components.Schemas.CoverageConsent) throws {
    sourceID = answer.sourceId
    grantedBy = answer.grantedBy
    grantedAt = answer.grantedAt
    noticeVersion = answer.noticeVersion
    scope = answer.scope.rawValue
    withdrawnAt = answer.withdrawnAt
    withdrawnWithDeletion = answer.withdrawnWithDeletion
    try check(CoverageSourceIDPattern.isValid(sourceID), "source_id must match ^src_[0-9a-f]{16}$")
    try check((1...64).contains(grantedBy.count), "granted_by must be 1 to 64 characters")
    try check((1...64).contains(noticeVersion.count), "notice_version must be 1 to 64 characters")
    try check(grantedAt >= 1_577_836_800 && withdrawnAt.map { $0 >= 1_577_836_800 } ?? true, "time before 2020")
  }

  /// The only scope a consent covers: storage in this Deployment.
  public static let requiredScope = "deployment_storage"
}

/// `CoverageSource`: one of the caller's own sources.
public struct CoverageSource: ReaderAPIAnswer, Sendable, Equatable {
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

  public init(_ answer: Components.Schemas.CoverageSource) throws {
    sourceID = answer.sourceId
    scope = answer.scope.rawValue
    label = answer.label.value
    createdAt = answer.createdAt
    state = try same(answer.state)
    consent = try answer.consent.value.map(CoverageConsent.init)
    credentials = try answer.credentials.map(CoverageCredential.init)
    try check(CoverageSourceIDPattern.isValid(sourceID), "source_id must match ^src_[0-9a-f]{16}$")
    try check((label?.count ?? 0) <= 64, "label longer than 64")
  }
}

/// `CoverageSourceList`: not paged; newest first.
public struct CoverageSourceList: ReaderAPIAnswer, Sendable, Equatable {
  public var items: [CoverageSource]
  public var nextCursor: String?
  public var asOf: Timestamp

  public init(_ answer: Components.Schemas.CoverageSourceList) throws {
    items = try answer.value2.items.map(CoverageSource.init)
    nextCursor = answer.value1.nextCursor.value
    asOf = answer.value1.asOf
  }
}
