import Foundation
import MECONReaderAPI
import Observation

/// What the coordinator needs of the Reader API; `ReaderAPIClient` is it, and tests use a fake.
protocol CoverageSourceAPI: CoverageCredentialRevoking {
  func createCoverageSource(label: String?, idempotencyKey: String) async throws -> CoverageCredentialIssue
  func rotateCoverageCredential(sourceID: String, idempotencyKey: String) async throws -> CoverageCredentialIssue
  func recordCoverageConsent(sourceID: String, noticeVersion: String) async throws -> CoverageConsentRecording
  func withdrawCoverageConsent(sourceID: String, withDeletion: Bool) async throws -> CoverageConsent
}

extension ReaderAPIClient: CoverageSourceAPI {}

/// A credential that was removed from this device while the Backend could not be told. It holds ids only, never the value.
struct PendingCoverageRevoke: Codable, Equatable, Sendable {
  var scope: OfflineCacheScope
  var sourceID: String
  var credentialID: String
  /// The Backend also still has to be told that consent was withdrawn.
  var withdrawConsent: Bool
}

/// The revokes still to do, in `UserDefaults`.
struct PendingCoverageRevokeStore: Sendable {
  private static let key = "mecon.coverage.pendingRevoke"
  private let defaults: UserDefaultsBox

  init(defaults: UserDefaults) {
    self.defaults = UserDefaultsBox(defaults)
  }

  func all() -> [PendingCoverageRevoke] {
    guard let data = defaults.value.data(forKey: Self.key) else { return [] }
    return (try? JSONDecoder().decode([PendingCoverageRevoke].self, from: data)) ?? []
  }

  func pending(for scope: OfflineCacheScope) -> [PendingCoverageRevoke] {
    all().filter { $0.scope == scope }
  }

  func add(_ record: PendingCoverageRevoke) {
    var records = all().filter { $0 != record }
    records.append(record)
    save(records)
  }

  func remove(_ record: PendingCoverageRevoke) {
    save(all().filter { $0 != record })
  }

  private func save(_ records: [PendingCoverageRevoke]) {
    defaults.value.set(try? JSONEncoder().encode(records), forKey: Self.key)
  }
}

private struct UserDefaultsBox: @unchecked Sendable {
  let value: UserDefaults
  init(_ value: UserDefaults) {
    self.value = value
  }
}

/// The provider the uploader holds for the life of the app: it reads the credential of whichever account is signed in,
/// and none when no account is.
final class ScopedCoverageCredentialProvider: CoverageCredentialProvider, @unchecked Sendable {
  private let lock = NSLock()
  private var inner: StoredCoverageCredentialProvider?
  private var onRevoked: (@Sendable () -> Void)?

  init() {}

  func setOnRevoked(_ handler: @escaping @Sendable () -> Void) {
    lock.lock(); defer { lock.unlock() }
    onRevoked = handler
  }

  func use(_ provider: StoredCoverageCredentialProvider?) {
    lock.lock(); defer { lock.unlock() }
    inner = provider
  }

  private var current: StoredCoverageCredentialProvider? {
    lock.lock(); defer { lock.unlock() }
    return inner
  }

  func credential(for endpoint: URL) async -> String? {
    await current?.credential(for: endpoint)
  }

  func credentialWasRevoked(_ credential: String) async {
    await current?.credentialWasRevoked(credential)
    let handler = lock.withLock { onRevoked }
    handler?()
  }
}

/// Keeps the native coverage credential of the signed-in account: issues it when the user turns coverage on, revokes it
/// when they turn it off or sign out, and remembers (ids only) a revoke that could not be made until the next sign-in of
/// the same account. Nothing is retried by itself: a failure leaves `failure` set until the user acts again.
@Observable
@MainActor
final class CoverageCredentialCoordinator {
  enum Status: Equatable { case none, held, revoked, pendingRevoke }
  enum Failure: Equatable { case unavailable, issue, store, consent, withdraw, revoke }
  enum EnableResult: Equatable {
    /// Signed out, or the session does not offer `coverage_sources`: no request was made.
    case notApplicable
    case ready
    case failed
  }

  /// The notice the holder is shown on the consent sheet.
  static let noticeVersion = "coverage-consent-1"

  private(set) var status: Status = .none
  private(set) var failure: Failure?
  /// Signed in, and the session offers `coverage_sources`: a credential can be requested.
  private(set) var canIssue = false

  @ObservationIgnored let provider: ScopedCoverageCredentialProvider
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let makeStore: (OfflineCacheScope) -> any CoverageCredentialStore
  @ObservationIgnored private let pending: PendingCoverageRevokeStore
  @ObservationIgnored private var bound: Bound?
  @ObservationIgnored private var statusScope: OfflineCacheScope?
  @ObservationIgnored private var sawRevoked = false

  private struct Bound {
    var scope: OfflineCacheScope
    var api: any CoverageSourceAPI
    var offered: Bool
    var held: StoredCoverageCredentialProvider
  }

  private struct IssueKey: Codable {
    var scope: OfflineCacheScope
    var key: String
  }

  private static let lastScopeKey = "mecon.coverage.credentialScope"
  private static let issueKeyKey = "mecon.coverage.issueKey"

  init(
    defaults: UserDefaults = .standard,
    makeStore: @escaping (OfflineCacheScope) -> any CoverageCredentialStore = { KeychainCoverageCredentialStore(scope: $0) }
  ) {
    self.defaults = defaults
    self.makeStore = makeStore
    pending = PendingCoverageRevokeStore(defaults: defaults)
    provider = ScopedCoverageCredentialProvider()
    provider.setOnRevoked { [weak self] in Task { @MainActor in self?.credentialWasRevoked() } }
  }

  // MARK: Account

  /// The account in use, with what its session offers. Called on every session read: a change of account deletes the
  /// previous one's credential here (keeping its revoke pending), and a first bind to an account settles what was left.
  func accountSignedIn(scope: OfflineCacheScope, api: any CoverageSourceAPI, offered: Bool) async {
    if let known = bound?.scope ?? lastScope(), known != scope {
      dropLocally(known)
    }
    let isNew = bound?.scope != scope
    let held = isNew ? StoredCoverageCredentialProvider(store: makeStore(scope)) : bound!.held
    bound = Bound(scope: scope, api: api, offered: offered, held: held)
    canIssue = offered
    statusScope = scope
    setLastScope(scope)
    provider.use(held)
    if isNew {
      sawRevoked = false
      failure = nil
      await settlePending()
    }
    refreshStatus()
  }

  /// The session ended without a sign-out here (revoked, expired, endpoint removed): the value is deleted and a revoke is kept.
  func sessionEnded() async {
    guard let scope = bound?.scope ?? lastScope() else { return }
    dropLocally(scope)
    unbind(scope)
  }

  /// Sign-out, before the session ends: the Backend does not revoke the credential when a session ends.
  func signOut() async {
    guard let scope = bound?.scope ?? lastScope() else { return }
    if let bound, bound.scope == scope, let held = try? bound.held.current() {
      await revokeOrKeepPending(bound, held: held, withdrawConsent: false)
    } else {
      dropLocally(scope)
    }
    unbind(scope)
  }

  // MARK: Coverage on and off

  /// Coverage is being turned on: makes sure this account holds a credential (issuing one, adopting it before anything else)
  /// and that the Backend has the consent on record.
  func enable() async -> EnableResult {
    guard let bound, bound.offered else {
      failure = bound == nil ? nil : .unavailable
      return .notApplicable
    }
    failure = nil
    sawRevoked = false
    defer { refreshStatus() }
    do {
      if try bound.held.current() == nil {
        guard await issue(bound) else { return .failed }
      }
      guard let held = try bound.held.current() else {
        failure = .store
        return .failed
      }
      do {
        _ = try await bound.api.recordCoverageConsent(sourceID: held.sourceID, noticeVersion: Self.noticeVersion)
      } catch {
        failure = .consent
        return .failed
      }
      return .ready
    } catch {
      failure = .store
      return .failed
    }
  }

  /// Coverage is being turned off: the Backend is told, then the credential is revoked and deleted.
  func disable() async {
    guard let bound, let held = try? bound.held.current() else {
      refreshStatus()
      return
    }
    failure = nil
    var withdrawn = true
    if bound.offered {
      do {
        _ = try await bound.api.withdrawCoverageConsent(sourceID: held.sourceID, withDeletion: false)
      } catch ReaderAPIError.notFound {
        // Nothing to withdraw there.
      } catch {
        withdrawn = false
      }
    }
    await revokeOrKeepPending(bound, held: held, withdrawConsent: !withdrawn)
    if !withdrawn, failure == nil { failure = .withdraw }
  }

  // MARK: Private

  private func issue(_ bound: Bound) async -> Bool {
    let key = issueKey(for: bound.scope)
    let issued: IssuedCoverageCredential
    do {
      switch try await bound.api.createCoverageSource(label: nil, idempotencyKey: key) {
      case let .issued(value):
        issued = value
      case let .replayed(ref):
        // The same key again: an earlier answer carried the value and did not reach this device. Rotating replaces it.
        switch try await bound.api.rotateCoverageCredential(sourceID: ref.sourceID, idempotencyKey: Self.newKey("rot")) {
        case let .issued(value): issued = value
        case .replayed:
          failure = .issue
          return false
        }
      }
    } catch {
      failure = .issue
      return false
    }
    // The value is shown once: keep it before anything else.
    do {
      try bound.held.adopt(issued)
    } catch {
      pending.add(PendingCoverageRevoke(
        scope: bound.scope, sourceID: issued.sourceID, credentialID: issued.credential.id, withdrawConsent: false
      ))
      defaults.removeObject(forKey: Self.issueKeyKey)
      failure = .store
      await settlePending()
      return false
    }
    defaults.removeObject(forKey: Self.issueKeyKey)
    return true
  }

  /// Revokes on the Backend and deletes here. When the revoke cannot be made, the value is deleted here anyway and the
  /// ids are kept to revoke after the next sign-in of the same account.
  private func revokeOrKeepPending(_ bound: Bound, held: StoredCoverageCredential, withdrawConsent: Bool) async {
    var revoked = false
    if bound.offered {
      revoked = await (try? bound.held.revokeAndForget(using: bound.api)) != nil
    }
    if !revoked {
      try? bound.held.forget()
      pending.add(PendingCoverageRevoke(
        scope: bound.scope, sourceID: held.sourceID, credentialID: held.credentialID, withdrawConsent: withdrawConsent
      ))
      failure = .revoke
    } else if withdrawConsent {
      pending.add(PendingCoverageRevoke(
        scope: bound.scope, sourceID: held.sourceID, credentialID: held.credentialID, withdrawConsent: true
      ))
    }
    refreshStatus()
  }

  /// Deletes what an account's slot holds, without a request, and keeps its revoke.
  private func dropLocally(_ scope: OfflineCacheScope) {
    let slot = bound?.scope == scope ? bound!.held : StoredCoverageCredentialProvider(store: makeStore(scope))
    if let held = try? slot.current() {
      pending.add(PendingCoverageRevoke(
        scope: scope, sourceID: held.sourceID, credentialID: held.credentialID, withdrawConsent: false
      ))
    }
    try? slot.forget()
    statusScope = scope
  }

  private func unbind(_ scope: OfflineCacheScope) {
    bound = nil
    canIssue = false
    provider.use(nil)
    defaults.removeObject(forKey: Self.lastScopeKey)
    statusScope = scope
    sawRevoked = false
    refreshStatus()
  }

  /// The revokes kept for the account now bound. A refusal keeps the record; the user is not asked again by the app.
  private func settlePending() async {
    guard let bound, bound.offered else { return }
    for record in pending.pending(for: bound.scope) {
      do {
        if record.withdrawConsent {
          do {
            _ = try await bound.api.withdrawCoverageConsent(sourceID: record.sourceID, withDeletion: false)
          } catch ReaderAPIError.notFound {}
        }
        do {
          _ = try await bound.api.revokeCoverageCredential(sourceID: record.sourceID, credentialID: record.credentialID)
        } catch ReaderAPIError.notFound {}
        pending.remove(record)
      } catch {
        failure = .revoke
      }
    }
  }

  private func credentialWasRevoked() {
    sawRevoked = true
    refreshStatus()
  }

  private func refreshStatus() {
    let hasPending = statusScope.map { !pending.pending(for: $0).isEmpty } ?? false
    if let held = bound?.held, (try? held.current()) != nil {
      status = .held
    } else if hasPending {
      status = .pendingRevoke
    } else {
      status = sawRevoked ? .revoked : .none
    }
  }

  private func issueKey(for scope: OfflineCacheScope) -> String {
    if let data = defaults.data(forKey: Self.issueKeyKey), let stored = try? JSONDecoder().decode(IssueKey.self, from: data),
       stored.scope == scope {
      return stored.key
    }
    let key = Self.newKey("src")
    defaults.set(try? JSONEncoder().encode(IssueKey(scope: scope, key: key)), forKey: Self.issueKeyKey)
    return key
  }

  private static func newKey(_ prefix: String) -> String {
    prefix + "-" + UUID().uuidString.lowercased()
  }

  private func lastScope() -> OfflineCacheScope? {
    defaults.data(forKey: Self.lastScopeKey).flatMap { try? JSONDecoder().decode(OfflineCacheScope.self, from: $0) }
  }

  private func setLastScope(_ scope: OfflineCacheScope) {
    defaults.set(try? JSONEncoder().encode(scope), forKey: Self.lastScopeKey)
  }
}
