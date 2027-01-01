import Foundation

// The Reader API's M10 routes (native coverage credentials): issue a source with a native credential, record and
// withdraw consent, list, revoke and rotate. Every operation needs the cookie session and `capabilities.coverage_sources`;
// an agent token never writes here. Nothing is retried beyond the one CSRF retry every write makes.

/// What a creation or a rotation answered.
public enum CoverageCredentialIssue: Sendable, Equatable {
  /// 201: a new credential, with its value. This is the only time the value is ever shown: store it before anything else.
  case issued(IssuedCoverageCredential)
  /// 200: the same `Idempotency-Key` again. The credential as it stands now, never the value.
  case replayed(CoverageCredentialRef)

  public var sourceID: String {
    switch self {
    case let .issued(issued): issued.sourceID
    case let .replayed(ref): ref.sourceID
    }
  }
}

/// What recording consent answered.
public enum CoverageConsentRecording: Sendable, Equatable {
  /// 201: consent is on record now (the first time, or again after a withdrawal without deletion).
  case recorded(CoverageConsent)
  /// 200: consent was already granted. The record that stands keeps its first notice.
  case alreadyGranted(CoverageConsent)

  public var consent: CoverageConsent {
    switch self {
    case let .recorded(consent), let .alreadyGranted(consent): consent
    }
  }
}

private struct CoverageSourceCreateBody: Encodable {
  var label: String?
}

private struct CoverageConsentBody: Encodable {
  var noticeVersion: String
  var scope: String

  enum CodingKeys: String, CodingKey {
    case scope
    case noticeVersion = "notice_version"
  }
}

private struct CoverageWithdrawBody: Encodable {
  var withDeletion: Bool

  enum CodingKeys: String, CodingKey { case withDeletion = "with_deletion" }
}

public extension ReaderAPIClient {
  /// `GET /coverage-sources`: the caller's own sources, newest first, with credentials and consent. No answer carries a value.
  func coverageSources() async throws -> CoverageSourceList {
    try await require(.coverageSources, "coverageSources")
    return try await read(CoverageSourceList.init) { try await $0.listCoverageSources().ok.body.json }
  }

  /// `GET /coverage-sources/{source_id}`: another account's source and an unknown one are both `.notFound`.
  func coverageSource(id: String) async throws -> CoverageSource {
    try Self.checkOpaqueID(id, "source_id")
    try await require(.coverageSources, "coverageSource")
    let source = try await read(CoverageSource.init) { try await $0.getCoverageSource(path: .init(sourceId: id)).ok.body.json }
    guard source.sourceID == id else { throw ReaderAPIError.decoding("answer is another source") }
    return source
  }

  /// `POST /coverage-sources`: a source of scope `user` for this app install and its native credential. The value is in
  /// the 201 answer only: keep it at once (`StoredCoverageCredentialProvider.adopt`). The same `idempotencyKey` with the
  /// same label replays as `.replayed`, without the value; with another label it is `.conflict`. A client that lost the
  /// value rotates. The source takes no upload until consent is recorded.
  func createCoverageSource(label: String? = nil, idempotencyKey: String) async throws -> CoverageCredentialIssue {
    try Self.checkOpaqueID(idempotencyKey, "Idempotency-Key")
    if let label { try Self.checkBoundedText(label, "label") }
    try await require(.coverageSources, "createCoverageSource")
    let body = try Self.stableEncoder.encode(CoverageSourceCreateBody(label: label))
    let response = try await write(segments: ["coverage-sources"], body: body, headers: ["Idempotency-Key": idempotencyKey])
    return try decodeIssue(response)
  }

  /// `POST /coverage-sources/{source_id}/consent`: records the holder's consent to storage in this Deployment.
  /// `noticeVersion` names the notice the holder was shown (1 to 64 characters).
  func recordCoverageConsent(sourceID: String, noticeVersion: String) async throws -> CoverageConsentRecording {
    try Self.checkOpaqueID(sourceID, "source_id")
    try Self.checkBoundedText(noticeVersion, "notice_version")
    try await require(.coverageSources, "recordCoverageConsent")
    let body = try Self.stableEncoder.encode(CoverageConsentBody(noticeVersion: noticeVersion, scope: CoverageConsent.requiredScope))
    let response = try await write(segments: ["coverage-sources", sourceID, "consent"], body: body)
    let consent = try decode(CoverageConsent.self, from: response)
    guard consent.sourceID == sourceID else { throw ReaderAPIError.decoding("answer is another source") }
    switch response.status {
    case 201: return .recorded(consent)
    case 200: return .alreadyGranted(consent)
    default: throw ReaderAPIError.unexpectedStatus(response.status, nil)
    }
  }

  /// `POST /coverage-sources/{source_id}/consent/withdraw`. Without deletion, uploads stop and the source stays; with
  /// deletion the source is retired for good and every credential of it is revoked. Repeating it is safe.
  func withdrawCoverageConsent(sourceID: String, withDeletion: Bool) async throws -> CoverageConsent {
    try Self.checkOpaqueID(sourceID, "source_id")
    try await require(.coverageSources, "withdrawCoverageConsent")
    let body = try Self.stableEncoder.encode(CoverageWithdrawBody(withDeletion: withDeletion))
    let response = try await write(segments: ["coverage-sources", sourceID, "consent", "withdraw"], body: body)
    let consent = try decode(CoverageConsent.self, from: response)
    guard consent.sourceID == sourceID else { throw ReaderAPIError.decoding("answer is another source") }
    return consent
  }

  /// `POST /coverage-sources/{source_id}/credentials`: a new credential for the same source. In the same operation the
  /// source's previous credential is revoked; consent is unchanged. The value is in a 201 answer only. A retired source
  /// is `.conflict` (`source_retired`).
  func rotateCoverageCredential(sourceID: String, idempotencyKey: String) async throws -> CoverageCredentialIssue {
    try Self.checkOpaqueID(sourceID, "source_id")
    try Self.checkOpaqueID(idempotencyKey, "Idempotency-Key")
    try await require(.coverageSources, "rotateCoverageCredential")
    let response = try await write(segments: ["coverage-sources", sourceID, "credentials"], body: nil,
                                   headers: ["Idempotency-Key": idempotencyKey])
    let issue = try decodeIssue(response)
    guard issue.sourceID == sourceID else { throw ReaderAPIError.decoding("answer is another source") }
    return issue
  }

  /// `POST /coverage-sources/{source_id}/credentials/{credential_id}/revoke`: effective at once; revoking a revoked
  /// credential answers the same. The source and its consent stay. An app calls this for its own credential on sign-out,
  /// because neither sign-out nor session revocation revokes it.
  @discardableResult
  func revokeCoverageCredential(sourceID: String, credentialID: String) async throws -> CoverageCredential {
    try Self.checkOpaqueID(sourceID, "source_id")
    try Self.checkOpaqueID(credentialID, "credential_id")
    try await require(.coverageSources, "revokeCoverageCredential")
    let response = try await write(segments: ["coverage-sources", sourceID, "credentials", credentialID, "revoke"], body: nil)
    let credential = try decode(CoverageCredential.self, from: response)
    guard credential.id == credentialID else { throw ReaderAPIError.decoding("answer is another credential") }
    return credential
  }

  private func decodeIssue(_ response: HTTPResponse) throws -> CoverageCredentialIssue {
    switch response.status {
    case 201: try .issued(decode(IssuedCoverageCredential.self, from: response))
    case 200: try .replayed(decode(CoverageCredentialRef.self, from: response))
    default: throw ReaderAPIError.unexpectedStatus(response.status, nil)
    }
  }

  /// A label or a notice identifier: 1 to 64 characters (code points, as the schema counts).
  static func checkBoundedText(_ value: String, _ name: String) throws {
    guard (1...64).contains(value.unicodeScalars.count) else {
      throw ReaderAPIError.invalidArgument("\(name) must be 1 to 64 characters")
    }
  }
}

/// What the client needs of the Reader API to revoke a credential; `ReaderAPIClient` is it.
public protocol CoverageCredentialRevoking: Sendable {
  func revokeCoverageCredential(sourceID: String, credentialID: String) async throws -> CoverageCredential
}

extension ReaderAPIClient: CoverageCredentialRevoking {}
