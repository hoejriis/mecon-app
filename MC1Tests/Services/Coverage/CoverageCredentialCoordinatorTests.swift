import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// A scripted Backend: what each call does and what it was asked, in order. Never a real server.
final class FakeCoverageSourceAPI: CoverageSourceAPI, @unchecked Sendable {
  enum Call: Equatable {
    case create(key: String)
    case rotate(sourceID: String, key: String)
    case consent(sourceID: String)
    case withdraw(sourceID: String)
    case revoke(sourceID: String, credentialID: String)
  }

  struct Refused: Error {}

  private let lock = NSLock()
  private var recorded: [Call] = []
  private var issuedCount = 0
  /// Whether a credential was held when consent was recorded.
  var heldWhenConsentRecorded: (@Sendable () -> Bool)?
  private(set) var consentSawCredential: Bool?

  var failCreate = false
  var failConsent = false
  var failWithdraw = false
  var failRevoke = false
  /// The next create answers 200 (the value was shown to an earlier try).
  var replayOnCreate = false

  static let value = "v-" + String(repeating: "a", count: 40)

  var calls: [Call] {
    lock.withLock { recorded }
  }

  private func log(_ call: Call) {
    lock.withLock { recorded.append(call) }
  }

  private static func object(_ json: String) -> Data {
    Data(json.utf8)
  }

  func issued(sourceID: String? = nil, value: String = FakeCoverageSourceAPI.value) throws -> IssuedCoverageCredential {
    let n = lock.withLock { () -> Int in issuedCount += 1; return issuedCount }
    let source = sourceID ?? "src_" + String(format: "%016x", n)
    let json = """
    {"source_id":"\(source)","credential":{"id":"cred-\(n)","kind":"native","created_at":"2030-01-01T00:00:00Z",\
    "expires_at":null,"value":"\(value)"}}
    """
    return try JSONDecoder().decode(IssuedCoverageCredential.self, from: Self.object(json))
  }

  func ref(sourceID: String) throws -> CoverageCredentialRef {
    let json = """
    {"source_id":"\(sourceID)","credential":{"id":"cred-old","kind":"native","created_at":"2030-01-01T00:00:00Z",\
    "expires_at":null,"state":"active","revoked_at":null}}
    """
    return try JSONDecoder().decode(CoverageCredentialRef.self, from: Self.object(json))
  }

  func consent(sourceID: String) throws -> CoverageConsent {
    let json = """
    {"source_id":"\(sourceID)","granted_by":"user","granted_at":1900000000,"notice_version":"v","scope":"deployment_storage"}
    """
    return try JSONDecoder().decode(CoverageConsent.self, from: Self.object(json))
  }

  func createCoverageSource(label: String?, idempotencyKey: String) async throws -> CoverageCredentialIssue {
    log(.create(key: idempotencyKey))
    if failCreate { throw Refused() }
    if replayOnCreate { return try .replayed(ref(sourceID: "src_00000000000000ff")) }
    return try .issued(issued())
  }

  func rotateCoverageCredential(sourceID: String, idempotencyKey: String) async throws -> CoverageCredentialIssue {
    log(.rotate(sourceID: sourceID, key: idempotencyKey))
    return try .issued(issued(sourceID: sourceID))
  }

  func recordCoverageConsent(sourceID: String, noticeVersion: String) async throws -> CoverageConsentRecording {
    consentSawCredential = heldWhenConsentRecorded?()
    log(.consent(sourceID: sourceID))
    if failConsent { throw Refused() }
    return try .recorded(consent(sourceID: sourceID))
  }

  func withdrawCoverageConsent(sourceID: String, withDeletion: Bool) async throws -> CoverageConsent {
    log(.withdraw(sourceID: sourceID))
    if failWithdraw { throw Refused() }
    return try consent(sourceID: sourceID)
  }

  func revokeCoverageCredential(sourceID: String, credentialID: String) async throws -> CoverageCredential {
    log(.revoke(sourceID: sourceID, credentialID: credentialID))
    if failRevoke { throw Refused() }
    let json = """
    {"id":"\(credentialID)","kind":"native","created_at":"2030-01-01T00:00:00Z","expires_at":null,"state":"revoked",\
    "revoked_at":"2030-01-02T00:00:00Z"}
    """
    return try JSONDecoder().decode(CoverageCredential.self, from: Self.object(json))
  }
}

/// A slot whose writes fail, as when the Keychain refuses.
private struct RefusingStore: CoverageCredentialStore {
  func load() throws -> StoredCoverageCredential? {
    nil
  }

  func save(_ credential: StoredCoverageCredential) throws {
    throw CoverageCredentialStoreError.storeFailed(operation: "write", status: -1)
  }

  func delete() throws {}
}

@Suite("Coverage credential coordinator")
@MainActor
struct CoverageCredentialCoordinatorTests {
  let scopeA = OfflineCacheScope.host("backend.example", userID: "user-a")
  let scopeB = OfflineCacheScope.host("backend.example", userID: "user-b")

  @MainActor private final class Rig {
    let defaults: UserDefaults
    let shelf = InMemoryCoverageCredentialShelf()
    let api = FakeCoverageSourceAPI()
    let coordinator: CoverageCredentialCoordinator

    init(defaults: UserDefaults? = nil, shelf: InMemoryCoverageCredentialShelf? = nil) {
      let name = "coverage-credential-tests-\(UUID().uuidString)"
      let store = defaults ?? UserDefaults(suiteName: name)!
      self.defaults = store
      let used = shelf ?? self.shelf
      coordinator = CoverageCredentialCoordinator(defaults: store) { InMemoryCoverageCredentialStore(scope: $0, shelf: used) }
    }

    func slot(_ scope: OfflineCacheScope) -> InMemoryCoverageCredentialStore {
      InMemoryCoverageCredentialStore(scope: scope, shelf: shelf)
    }

    var pending: [PendingCoverageRevoke] {
      PendingCoverageRevokeStore(defaults: defaults).all()
    }
  }

  private func revokes(_ api: FakeCoverageSourceAPI) -> [FakeCoverageSourceAPI.Call] {
    api.calls.filter { if case .revoke = $0 { true } else { false } }
  }

  // MARK: Enable

  @Test
  func `enable issues, keeps the value, then records consent`() async throws {
    let rig = Rig()
    let slot = rig.slot(scopeA)
    rig.api.heldWhenConsentRecorded = { (try? slot.load()) != nil }
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    #expect(await rig.coordinator.enable() == .ready)
    #expect(rig.api.consentSawCredential == true)
    let held = try #require(try slot.load())
    #expect(held.reveal() == FakeCoverageSourceAPI.value)
    #expect(rig.coordinator.status == .held)
    #expect(try await rig.coordinator.provider.credential(for: #require(URL(string: "https://backend.example"))) == FakeCoverageSourceAPI.value)
  }

  @Test
  func `a failed issue leaves a status and a retry reuses the same key`() async throws {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    rig.api.failCreate = true
    #expect(await rig.coordinator.enable() == .failed)
    #expect(rig.coordinator.failure == .issue)
    #expect(try rig.slot(scopeA).load() == nil)
    rig.api.failCreate = false
    #expect(await rig.coordinator.enable() == .ready)
    let keys = rig.api.calls.compactMap { if case let .create(key) = $0 { key } else { nil } }
    #expect(keys.count == 2)
    #expect(keys[0] == keys[1])
    // After success the key is spent: the next issue uses another.
    await rig.coordinator.disable()
    _ = await rig.coordinator.enable()
    let all = rig.api.calls.compactMap { if case let .create(key) = $0 { key } else { nil } }
    #expect(all.count == 3)
    #expect(all[2] != all[0])
  }

  @Test
  func `a replayed create rotates and keeps the new value`() async throws {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    rig.api.replayOnCreate = true
    #expect(await rig.coordinator.enable() == .ready)
    let rotated = rig.api.calls.contains { if case .rotate(sourceID: "src_00000000000000ff", _) = $0 { true } else { false } }
    #expect(rotated)
    #expect(try rig.slot(scopeA).load()?.sourceID == "src_00000000000000ff")
  }

  @Test
  func `a failed consent keeps the credential, shows the failure and does not retry by itself`() async throws {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    rig.api.failConsent = true
    #expect(await rig.coordinator.enable() == .failed)
    #expect(rig.coordinator.failure == .consent)
    #expect(try rig.slot(scopeA).load() != nil)
    let before = rig.api.calls.count
    await Task.yield()
    #expect(rig.api.calls.count == before)
    // A second try by the user does not issue again.
    rig.api.failConsent = false
    #expect(await rig.coordinator.enable() == .ready)
    #expect(rig.api.calls.filter { if case .create = $0 { true } else { false } }.count == 1)
  }

  @Test
  func `without the capability or a session nothing is requested`() async throws {
    let rig = Rig()
    #expect(await rig.coordinator.enable() == .notApplicable)
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: false)
    #expect(await rig.coordinator.enable() == .notApplicable)
    #expect(rig.coordinator.failure == .unavailable)
    await rig.coordinator.disable()
    #expect(rig.api.calls.isEmpty)
    #expect(try await rig.coordinator.provider.credential(for: #require(URL(string: "https://backend.example"))) == nil)
  }

  @Test
  func `a credential can be requested only while signed in with the capability offered`() async throws {
    let rig = Rig()
    #expect(!rig.coordinator.canIssue)
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: false)
    #expect(!rig.coordinator.canIssue)
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    #expect(rig.coordinator.canIssue)
    await rig.coordinator.signOut()
    #expect(!rig.coordinator.canIssue)
  }

  @Test
  func `a credential that cannot be stored is revoked, not lost`() async throws {
    let api = FakeCoverageSourceAPI()
    let defaults = try #require(UserDefaults(suiteName: "coverage-credential-tests-\(UUID().uuidString)"))
    let coordinator = CoverageCredentialCoordinator(defaults: defaults) { _ in RefusingStore() }
    await coordinator.accountSignedIn(scope: scopeA, api: api, offered: true)
    #expect(await coordinator.enable() == .failed)
    #expect(coordinator.failure == .store)
    #expect(api.calls.contains(.revoke(sourceID: "src_0000000000000001", credentialID: "cred-1")))
    #expect(!api.calls.contains { if case .consent = $0 { true } else { false } })
  }

  // MARK: Withdraw

  @Test
  func `turning off withdraws consent, revokes and deletes`() async throws {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    _ = await rig.coordinator.enable()
    await rig.coordinator.disable()
    let tail = Array(rig.api.calls.suffix(2))
    #expect(tail == [.withdraw(sourceID: "src_0000000000000001"), .revoke(sourceID: "src_0000000000000001", credentialID: "cred-1")])
    #expect(try rig.slot(scopeA).load() == nil)
    #expect(rig.coordinator.status == .none)
    #expect(rig.pending.isEmpty)
  }

  @Test
  func `turning off with the Backend refusing deletes locally and keeps ids only`() async throws {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    _ = await rig.coordinator.enable()
    rig.api.failRevoke = true
    rig.api.failWithdraw = true
    await rig.coordinator.disable()
    #expect(try rig.slot(scopeA).load() == nil)
    #expect(rig.coordinator.status == .pendingRevoke)
    let record = try #require(rig.pending.first)
    #expect(record.sourceID == "src_0000000000000001" && record.credentialID == "cred-1" && record.withdrawConsent)
    let stored = String(decoding: rig.defaults.data(forKey: "mecon.coverage.pendingRevoke") ?? Data(), as: UTF8.self)
    #expect(!stored.contains(FakeCoverageSourceAPI.value))
  }

  // MARK: Sign-out

  @Test
  func `sign-out revokes before the session ends`() async throws {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    _ = await rig.coordinator.enable()
    await rig.coordinator.signOut()
    #expect(revokes(rig.api) == [.revoke(sourceID: "src_0000000000000001", credentialID: "cred-1")])
    #expect(try rig.slot(scopeA).load() == nil)
    #expect(rig.pending.isEmpty)
    #expect(try await rig.coordinator.provider.credential(for: #require(URL(string: "https://backend.example"))) == nil)
  }

  @Test
  func `sign-out with the revoke failing deletes the value and keeps a pending revoke`() async throws {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    _ = await rig.coordinator.enable()
    rig.api.failRevoke = true
    await rig.coordinator.signOut()
    #expect(try rig.slot(scopeA).load() == nil)
    #expect(rig.pending.map(\.credentialID) == ["cred-1"])
    #expect(rig.coordinator.status == .pendingRevoke)
    #expect(try await rig.coordinator.provider.credential(for: #require(URL(string: "https://backend.example"))) == nil)
    let stored = String(decoding: rig.defaults.data(forKey: "mecon.coverage.pendingRevoke") ?? Data(), as: UTF8.self)
    #expect(!stored.contains(FakeCoverageSourceAPI.value))
  }

  @Test
  func `a pending revoke is made at the next sign-in of the same account only`() async {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    _ = await rig.coordinator.enable()
    rig.api.failRevoke = true
    await rig.coordinator.signOut()
    rig.api.failRevoke = false
    let before = revokes(rig.api).count
    // Another account signs in: nothing of the first account's is touched.
    await rig.coordinator.accountSignedIn(scope: scopeB, api: rig.api, offered: true)
    #expect(revokes(rig.api).count == before)
    #expect(rig.pending.count == 1)
    await rig.coordinator.signOut()
    // The same account again: the revoke goes out and the record is gone.
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    #expect(revokes(rig.api).count == before + 1)
    #expect(revokes(rig.api).last == .revoke(sourceID: "src_0000000000000001", credentialID: "cred-1"))
    #expect(rig.pending.isEmpty)
    #expect(rig.coordinator.status == .none)
  }

  @Test
  func `a pending revoke waits while the session does not offer the capability`() async {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    _ = await rig.coordinator.enable()
    rig.api.failRevoke = true
    await rig.coordinator.signOut()
    rig.api.failRevoke = false
    let before = rig.api.calls.count
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: false)
    #expect(rig.api.calls.count == before)
    #expect(rig.pending.count == 1)
  }

  // MARK: Session ended, account change

  @Test
  func `a revoked session deletes the value and keeps a pending revoke`() async throws {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    _ = await rig.coordinator.enable()
    let before = rig.api.calls.count
    await rig.coordinator.sessionEnded()
    #expect(rig.api.calls.count == before)
    #expect(try rig.slot(scopeA).load() == nil)
    #expect(rig.pending.map(\.sourceID) == ["src_0000000000000001"])
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    #expect(revokes(rig.api).count == 1)
    #expect(rig.pending.isEmpty)
  }

  @Test
  func `a session that ended while the app was closed is handled from the remembered account`() async throws {
    let first = Rig()
    await first.coordinator.accountSignedIn(scope: scopeA, api: first.api, offered: true)
    _ = await first.coordinator.enable()
    // A new launch: nothing bound, the same stores.
    let second = Rig(defaults: first.defaults, shelf: first.shelf)
    await second.coordinator.sessionEnded()
    #expect(try second.slot(scopeA).load() == nil)
    #expect(second.pending.count == 1)
    #expect(second.api.calls.isEmpty)
  }

  @Test
  func `another account signing in deletes the previous value without a request`() async throws {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    _ = await rig.coordinator.enable()
    let before = rig.api.calls.count
    await rig.coordinator.accountSignedIn(scope: scopeB, api: rig.api, offered: true)
    #expect(rig.api.calls.count == before)
    #expect(try rig.slot(scopeA).load() == nil)
    #expect(rig.pending.first?.scope == scopeA)
    #expect(rig.coordinator.status == .none)
  }

  @Test
  func `the upload route revoking the credential deletes it and shows revoked`() async throws {
    let rig = Rig()
    await rig.coordinator.accountSignedIn(scope: scopeA, api: rig.api, offered: true)
    _ = await rig.coordinator.enable()
    await rig.coordinator.provider.credentialWasRevoked(FakeCoverageSourceAPI.value)
    for _ in 0..<20 where rig.coordinator.status != .revoked {
      await Task.yield()
    }
    #expect(try rig.slot(scopeA).load() == nil)
    #expect(rig.coordinator.status == .revoked)
  }
}
