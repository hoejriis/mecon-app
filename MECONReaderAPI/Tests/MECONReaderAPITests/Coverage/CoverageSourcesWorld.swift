import Foundation
@testable import MECONReaderAPI

/// A synthetic Backend for the `native-coverage` world of `cases/native.json`: accounts, cookie and agent-token
/// sessions, sources, credentials, consent and the native upload route, with the refusals and their order that the
/// contract states. It serves the Reader API as bytes, so the client under test is the real one.
final class CoverageSourcesWorld: @unchecked Sendable {
  struct Credential {
    var id: String
    var value: String
    var revoked = false
    var createdSeq: Int
  }

  struct Consent {
    var grantedBy: String
    var grantedAt: Int
    var noticeVersion: String
    var withdrawnAt: Int?
    var withdrawnWithDeletion: Bool?
  }

  struct Source {
    var id: String
    var owner: String
    var label: String?
    var createdSeq: Int
    var retired = false
    var consent: Consent?
    /// Oldest first; answers list them newest first.
    var credentials: [Credential] = []
  }

  struct Principal {
    var user: String
    var agentToken: Bool
    var active = true
    var csrf: String
  }

  struct IdempotencyRecord {
    var fingerprint: String
    var sourceID: String
    var credentialID: String
  }

  static let origin = "https://reader.example.invalid"

  private let lock = NSLock()
  private var capabilityOn = true
  private var principals: [String: Principal] = [:]
  private var sources: [String: Source] = [:]
  private var keys: [String: IdempotencyRecord] = [:]
  private var counter = 0
  private var clock = 1_893_456_000
  private(set) var uploads: [[String: Any]] = []
  private(set) var retiredLog: [[String: Any]] = []
  /// Every request that reached the server: method, path.
  private(set) var seen: [(method: String, path: String)] = []

  // MARK: Harness actions

  func setCapability(_ on: Bool) {
    locked { capabilityOn = on }
  }

  func signIn(client: String, user: String, agentToken: Bool = false) {
    locked {
      principals[client] = Principal(user: user, agentToken: agentToken, csrf: "csrf_synthetic_\(client)_0123456789abcdef")
    }
  }

  func endSession(client: String) {
    locked { principals[client]?.active = false }
  }

  func deleteAccount(user: String) {
    locked {
      for id in sources.keys where sources[id]?.owner == user {
        retire(id)
      }
      for name in principals.keys where principals[name]?.user == user {
        principals[name]?.active = false
      }
    }
  }

  /// A request to the native upload route with this credential value. Recorded for the case to observe.
  func nativeUpload(value: String) {
    locked {
      var status = 200
      var code: Any = NSNull()
      var stored = 1
      if let (source, credential) = find(value: value) {
        if credential.revoked {
          (status, code, stored) = (401, "credential_revoked", 0)
        } else if source.consent == nil {
          (status, code, stored) = (403, "consent_required", 0)
        } else if source.consent?.withdrawnAt != nil {
          (status, code, stored) = (403, "consent_withdrawn", 0)
        }
      } else {
        (status, code, stored) = (401, "unauthenticated", 0)
      }
      uploads.append(["credential": value, "status": status, "code": code, "stored": stored])
    }
  }

  func credentialState(sourceID: String) -> [Bool] {
    locked { (sources[sourceID]?.credentials ?? []).map(\.revoked) }
  }

  var requestsSeen: [(method: String, path: String)] {
    locked { seen }
  }

  // MARK: The Reader API

  func handle(client: String, _ request: HTTPRequest) -> HTTPResponse {
    locked { serve(client: client, request) }
  }

  private func serve(client: String, _ request: HTTPRequest) -> HTTPResponse {
    let prefix = "/api/reader/v1"
    let path = String(request.url.path.dropFirst(prefix.count))
    seen.append((request.method.rawValue, path))
    guard let principal = principals[client], principal.active else { return error(401, "unauthenticated") }
    let parts = path.split(separator: "/").map(String.init)
    let write = request.method != .get

    if parts == ["session"], request.method == .get { return session(principal) }
    if parts == ["logout"], request.method == .post {
      guard !principal.agentToken else { return error(403, "forbidden") }
      if let refusal = guardWrite(principal, request) { return refusal }
      principals[client]?.active = false
      return HTTPResponse(status: 204)
    }
    guard parts.first == "coverage-sources" else { return error(404, "not_found") }
    guard capabilityOn else { return error(404, "not_found") }
    if write {
      if principal.agentToken { return error(403, "forbidden") }
      if let refusal = guardWrite(principal, request) { return refusal }
    }
    switch (request.method, parts.count) {
    case (.get, 1): return list(principal)
    case (.post, 1): return create(principal, request)
    case (.get, 2): return get(principal, parts[1])
    case (.post, 3) where parts[2] == "credentials": return rotate(principal, parts[1], request)
    case (.post, 3) where parts[2] == "consent": return recordConsent(principal, parts[1], request)
    case (.post, 4) where parts[2] == "consent" && parts[3] == "withdraw": return withdraw(principal, parts[1], request)
    case (.post, 5) where parts[2] == "credentials" && parts[4] == "revoke": return revoke(principal, parts[1], parts[3])
    default: return error(404, "not_found")
    }
  }

  private func guardWrite(_ principal: Principal, _ request: HTTPRequest) -> HTTPResponse? {
    guard request.header("Origin") == Self.origin else { return error(403, "origin_rejected") }
    guard request.header("X-CSRF-Token") == principal.csrf else { return error(403, "csrf_failed") }
    return nil
  }

  private func session(_ principal: Principal) -> HTTPResponse {
    var caps: [String: String] = [
      "devices": "available", "messaging": "available", "send": "unavailable", "events": "available", "observations": "unavailable",
    ]
    caps["coverage_sources"] = capabilityOn ? "available" : "unavailable"
    var body: [String: Any] = [
      "user": ["id": "usr_synthetic_\(principal.user)", "display_name": "\(principal.user) (synthetic)"],
      "capabilities": caps, "contract_version": "1.0", "expires_at": "2030-01-31T00:00:00Z",
    ]
    if principal.agentToken { body["credential"] = "agent_token" } else { body["csrf_token"] = principal.csrf }
    return json(200, body)
  }

  private func userID(_ principal: Principal) -> String {
    "usr_synthetic_\(principal.user)"
  }

  // MARK: Operations

  private func list(_ principal: Principal) -> HTTPResponse {
    let own = sources.values.filter { $0.owner == principal.user }.sorted { $0.createdSeq > $1.createdSeq }
    return json(200, ["items": own.map(sourceJSON), "next_cursor": NSNull(), "as_of": "2030-01-02T00:00:01Z"])
  }

  private func get(_ principal: Principal, _ id: String) -> HTTPResponse {
    guard let source = own(principal, id) else { return error(404, "not_found") }
    return json(200, sourceJSON(source))
  }

  private func create(_ principal: Principal, _ request: HTTPRequest) -> HTTPResponse {
    guard let body = object(request.body), Set(body.keys).isSubset(of: ["label"]) else { return error(422, "invalid") }
    var label: String?
    if let raw = body["label"] {
      guard let text = raw as? String, (1...64).contains(text.unicodeScalars.count) else { return error(422, "invalid") }
      label = text
    }
    guard let key = request.header("Idempotency-Key"), (1...128).contains(key.count) else { return error(422, "invalid") }
    let scopedKey = principal.user + "\u{0}" + key
    let fingerprint = "create|" + (label ?? "\u{0}")
    if let known = keys[scopedKey] {
      guard known.fingerprint == fingerprint else { return error(409, "conflict") }
      return replay(known)
    }
    counter += 1
    let id = "src_" + String(format: "%016x", counter)
    var source = Source(id: id, owner: principal.user, label: label, createdSeq: counter)
    let credential = newCredential()
    source.credentials = [credential]
    sources[id] = source
    keys[scopedKey] = IdempotencyRecord(fingerprint: fingerprint, sourceID: id, credentialID: credential.id)
    return json(201, issued(id, credential))
  }

  private func rotate(_ principal: Principal, _ id: String, _ request: HTTPRequest) -> HTTPResponse {
    guard var source = own(principal, id) else { return error(404, "not_found") }
    guard let key = request.header("Idempotency-Key"), (1...128).contains(key.count) else { return error(422, "invalid") }
    let scopedKey = principal.user + "\u{0}" + key
    let fingerprint = "rotate|" + id
    if let known = keys[scopedKey] {
      guard known.fingerprint == fingerprint else { return error(409, "conflict") }
      return replay(known)
    }
    if source.retired { return error(409, "source_retired") }
    for index in source.credentials.indices {
      source.credentials[index].revoked = true
    }
    let credential = newCredential()
    source.credentials.append(credential)
    sources[id] = source
    keys[scopedKey] = IdempotencyRecord(fingerprint: fingerprint, sourceID: id, credentialID: credential.id)
    return json(201, issued(id, credential))
  }

  private func recordConsent(_ principal: Principal, _ id: String, _ request: HTTPRequest) -> HTTPResponse {
    guard var source = own(principal, id) else { return error(404, "not_found") }
    guard let body = object(request.body), Set(body.keys) == ["notice_version", "scope"],
          let notice = body["notice_version"] as? String, (1...64).contains(notice.unicodeScalars.count),
          body["scope"] as? String == "deployment_storage" else { return error(422, "invalid") }
    if source.retired { return error(409, "source_retired") }
    if let consent = source.consent, consent.withdrawnAt == nil { return json(200, consentJSON(id, consent)) }
    clock += 1
    let consent = Consent(grantedBy: userID(principal), grantedAt: clock, noticeVersion: notice)
    source.consent = consent
    sources[id] = source
    return json(201, consentJSON(id, consent))
  }

  private func withdraw(_ principal: Principal, _ id: String, _ request: HTTPRequest) -> HTTPResponse {
    guard var source = own(principal, id) else { return error(404, "not_found") }
    guard let body = object(request.body), Set(body.keys) == ["with_deletion"], let deletion = body["with_deletion"] as? Bool
    else { return error(422, "invalid") }
    guard var consent = source.consent else { return error(409, "consent_not_recorded") }
    if source.retired { return json(200, consentJSON(id, consent)) }
    clock += 1
    if consent.withdrawnAt == nil {
      consent.withdrawnAt = clock
      consent.withdrawnWithDeletion = deletion
    } else if deletion, consent.withdrawnWithDeletion == false {
      consent.withdrawnWithDeletion = true
    }
    source.consent = consent
    sources[id] = source
    if consent.withdrawnWithDeletion == true { retire(id) }
    return json(200, consentJSON(id, consent))
  }

  private func revoke(_ principal: Principal, _ id: String, _ credentialID: String) -> HTTPResponse {
    guard var source = own(principal, id), let index = source.credentials.firstIndex(where: { $0.id == credentialID })
    else { return error(404, "not_found") }
    source.credentials[index].revoked = true
    sources[id] = source
    return json(200, credentialJSON(source.credentials[index]))
  }

  // MARK: State

  private func retire(_ id: String) {
    guard var source = sources[id], !source.retired else { return }
    source.retired = true
    for index in source.credentials.indices {
      source.credentials[index].revoked = true
    }
    if var consent = source.consent {
      if consent.withdrawnAt == nil { consent.withdrawnAt = clock }
      consent.withdrawnWithDeletion = true
      source.consent = consent
    }
    sources[id] = source
    retiredLog.append(["source_id": id])
  }

  private func own(_ principal: Principal, _ id: String) -> Source? {
    guard let source = sources[id], source.owner == principal.user else { return nil }
    return source
  }

  private func find(value: String) -> (Source, Credential)? {
    for source in sources.values {
      if let credential = source.credentials.first(where: { $0.value == value }) { return (source, credential) }
    }
    return nil
  }

  private func newCredential() -> Credential {
    counter += 1
    return Credential(id: "ccr_synthetic_\(counter)", value: "mcc_synthetic_" + String(format: "%032x", counter &* 7919), createdSeq: counter)
  }

  private func replay(_ record: IdempotencyRecord) -> HTTPResponse {
    guard let credential = sources[record.sourceID]?.credentials.first(where: { $0.id == record.credentialID }) else {
      return error(500, "internal")
    }
    return json(200, ["source_id": record.sourceID, "credential": credentialJSON(credential)])
  }

  // MARK: JSON

  private func issued(_ sourceID: String, _ credential: Credential) -> [String: Any] {
    [
      "source_id": sourceID,
      "credential": [
        "id": credential.id, "kind": "native", "created_at": "2030-01-01T00:00:00Z", "expires_at": NSNull(), "value": credential.value,
      ] as [String: Any],
    ]
  }

  private func credentialJSON(_ credential: Credential) -> [String: Any] {
    [
      "id": credential.id, "kind": "native", "created_at": "2030-01-01T00:00:00Z", "expires_at": NSNull(),
      "state": credential.revoked ? "revoked" : "active", "revoked_at": credential.revoked ? "2030-01-02T00:00:00Z" : NSNull(),
    ]
  }

  private func consentJSON(_ id: String, _ consent: Consent) -> [String: Any] {
    var out: [String: Any] = [
      "source_id": id, "granted_by": consent.grantedBy, "granted_at": consent.grantedAt,
      "notice_version": consent.noticeVersion, "scope": "deployment_storage",
    ]
    if let at = consent.withdrawnAt { out["withdrawn_at"] = at }
    if let deleted = consent.withdrawnWithDeletion { out["withdrawn_with_deletion"] = deleted }
    return out
  }

  private func sourceJSON(_ source: Source) -> [String: Any] {
    [
      "source_id": source.id, "scope": "user", "label": orNull(source.label), "created_at": "2030-01-01T00:00:00Z",
      "state": source.retired ? "retired" : "active",
      "consent": orNull(source.consent.map { consentJSON(source.id, $0) }),
      "credentials": source.credentials.sorted { $0.createdSeq > $1.createdSeq }.map(credentialJSON),
    ]
  }

  private func object(_ data: Data?) -> [String: Any]? {
    guard let data, let value = try? JSONSerialization.jsonObject(with: data) else { return nil }
    return value as? [String: Any]
  }

  private func json(_ status: Int, _ body: [String: Any]) -> HTTPResponse {
    HTTPResponse(status: status, body: jsonData(body))
  }

  private func error(_ status: Int, _ code: String) -> HTTPResponse {
    HTTPResponse(status: status, body: errorBody(code))
  }

  private func locked<T>(_ body: () -> T) -> T {
    lock.lock(); defer { lock.unlock() }
    return body()
  }
}
