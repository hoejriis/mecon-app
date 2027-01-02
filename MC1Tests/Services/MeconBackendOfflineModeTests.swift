import CryptoKit
import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// A Backend that can be switched off (every request answers 503, as an unreachable one would
/// through a proxy), and that serves a lease signed with a real Ed25519 key. Everything else is
/// `FakeBackend`'s, except the identity, whose key prefix is long enough to match a Companion.
final class OfflineSwitchBackend: HTTPTransport, EventStreamTransport, @unchecked Sendable {
  static let identityPrefix = "ab12cd34"
  let inner = FakeBackend()
  private let lock = NSLock()
  private var offline = false
  private let signingKey = Curve25519.Signing.PrivateKey()
  let issuedAt: Date
  let expiresAt: Date

  init(now: Date = Date()) {
    issuedAt = Date(timeIntervalSince1970: (now.timeIntervalSince1970 - 60).rounded(.down))
    expiresAt = issuedAt.addingTimeInterval(86400)
  }

  func setOffline(_ value: Bool) {
    lock.withLock { offline = value }
  }

  private var isOffline: Bool {
    lock.withLock { offline }
  }

  private static func stamp(_ date: Date) -> String {
    date.formatted(Date.ISO8601FormatStyle())
  }

  private static func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  private static func json(_ object: Any) -> HTTPResponse {
    HTTPResponse(status: 200, headers: ["Content-Type": "application/json"],
                 body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
  }

  /// The lease: `ident_1` may receive and send direct messages through `dev_1`.
  var lease: String {
    let payload: [String: Any] = [
      "lease_id": "lease_synthetic_1", "user_id": "usr_synthetic_alice", "key_id": "key_synthetic_1",
      "issued_at": Self.stamp(issuedAt), "expires_at": Self.stamp(expiresAt), "contract_version": "1.0",
      "identities": [["identity_id": "ident_1", "operations": ["receive", "send.direct"]]],
      "devices": ["dev_1"], "channels": [String](),
    ]
    let bytes = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
    let message = Data("MECON-LEASE-1".utf8) + Data([0]) + bytes
    let signature = (try? signingKey.signature(for: message)) ?? Data()
    return Self.base64URL(bytes) + "." + Self.base64URL(signature)
  }

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    if isOffline { return HTTPResponse(status: 503) }
    let path = request.url.path
    if path.hasSuffix("/leases/keys") {
      return Self.json([
        "keys": [[
          "key_id": "key_synthetic_1", "algorithm": "Ed25519", "public_key": Self.base64URL(signingKey.publicKey.rawRepresentation),
          "status": "active", "not_before": Self.stamp(issuedAt.addingTimeInterval(-86400)), "not_after": NSNull(),
        ]],
        "as_of": Self.stamp(issuedAt),
      ])
    }
    if path.hasSuffix("/leases"), request.method == .post {
      return Self.json(["lease": lease, "expires_at": Self.stamp(expiresAt)])
    }
    if path.hasSuffix("/identities") {
      return Self.json(["items": [[
        "id": "ident_1", "display_name": "Alice primary", "public_key_prefix": Self.identityPrefix, "device_id": "dev_1",
        "can_send": true, "primary": true,
      ]], "next_cursor": NSNull(), "as_of": "2030-01-15T10:00:00Z"])
    }
    return try await inner.send(request)
  }

  func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    if isOffline {
      return HTTPStreamResponse(status: 503, bytes: AsyncThrowingStream { $0.finish() })
    }
    return try await inner.openStream(request)
  }
}

/// A settable clock for the offline cache.
final class OfflineTestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current = Date()

  var now: Date {
    get { lock.withLock { current } }
    set { lock.withLock { current = newValue } }
  }
}

/// Unlocks or refuses, as told; no real Face ID.
struct OfflineTestUnlocker: OfflineCacheUnlocker {
  let allow: Bool

  func unlock(reason _: String) async -> Bool {
    allow
  }
}

/// Counts radio transmissions and answers as told.
final class TransmitCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var texts: [String] = []
  let outcome: LocalSendOutcome

  init(_ outcome: LocalSendOutcome) {
    self.outcome = outcome
  }

  var sent: [String] {
    lock.withLock { texts }
  }

  var transmit: LocalTransmit {
    { [self] text, _ in
      lock.withLock { texts.append(text) }
      return outcome
    }
  }
}

@Suite("MECON Backend offline mode", .serialized)
@MainActor
struct MeconBackendOfflineModeTests {
  private static let host = "reader.example.invalid"
  private static let alice = OfflineCacheScope.host(host, userID: "usr_synthetic_alice")
  /// A Companion key whose hex starts with the identity's prefix, and one that does not.
  private static let companion = Data([0xAB, 0x12, 0xCD, 0x34] + [UInt8](repeating: 0x01, count: 28))
  private static let otherCompanion = Data([0xAB, 0x12, 0xCD, 0x35] + [UInt8](repeating: 0x02, count: 28))
  private static let destination = LocalDestination.contact(publicKey: Data(repeating: 0x0C, count: 32))

  /// One device's offline stores, opened by each "run" of the app with its own cache.
  private struct Device {
    let keys = InMemoryOfflineCacheKeyStore()
    let files = InMemoryOfflineCacheFileStorage()
    let clock = OfflineTestClock()

    func cache(unlocks: Bool = true) -> OfflineCache {
      let clock = clock
      return OfflineCache(keys: keys, files: files, cipher: AESGCMOfflineCacheCipher(),
                          unlocker: OfflineTestUnlocker(allow: unlocks), verifier: LeaseVerifier(), now: { clock.now })
    }
  }

  private func makeModel(_ backend: OfflineSwitchBackend, cache: OfflineCache,
                         integrations: BackendIntegrationStore = BackendIntegrationStore()) throws -> MeconBackendModel {
    let url = try #require(URL(string: "https://\(Self.host)/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: url),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    let model = MeconBackendModel(account: account, offlineCache: cache, integrations: integrations)
    model.draftSaveDelay = .zero
    return model
  }

  private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
    for _ in 0..<200 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  /// A first run online: the snapshot, the lease and a draft are kept. Returns the backend.
  private func firstRunOnline(_ device: Device, draft: String? = nil) async throws -> OfflineSwitchBackend {
    let backend = OfflineSwitchBackend()
    let cache = device.cache()
    let model = try makeModel(backend, cache: cache)
    await model.loadIfNeeded()
    try await waitUntil("history read") { model.snapshot?.isHistoryLoaded("conv_1") == true }
    try await waitUntil("lease renewed") { if case .renewed? = model.leaseRefresh { true } else { false } }
    if let draft {
      model.setDraft(draft, for: "conv_1")
      try await waitUntil("draft kept") { await ((try? cache.drafts(for: Self.alice)) ?? []).map(\.text) == [draft] }
    }
    await model.settleOfflineCache()
    #expect(model.isOffline == false)
    return backend
  }

  /// The next run starts with no Backend answering.
  private func offlineRun(_ device: Device, backend: OfflineSwitchBackend, unlocks: Bool = true) async throws -> MeconBackendModel {
    backend.setOffline(true)
    let model = try makeModel(backend, cache: device.cache(unlocks: unlocks))
    await model.loadIfNeeded()
    try await waitUntil("offline with the remembered account") { model.isOffline && model.offlineAccount == Self.alice }
    return model
  }

  @Test
  func `offline at launch: a shell until unlock, then the kept conversations and drafts`() async throws {
    let device = Device()
    let backend = try await firstRunOnline(device, draft: "Synthetic draft")
    let model = try await offlineRun(device, backend: backend)
    #expect(model.showsOfflineShell)
    // Before unlock: nothing of the account is listed.
    #expect(model.chats.isEmpty)
    #expect(model.draft(for: "conv_1").isEmpty)
    await model.unlockOffline(reason: "Synthetic reason")
    #expect(model.offlineRead.isUnlocked)
    #expect(model.chats.map(\.title) == ["Synthetic chat"])
    #expect(model.offlineHistory("conv_1").map(\.text) == ["Synthetic hello"])
    #expect(model.draft(for: "conv_1") == "Synthetic draft", "the draft survived the restart")
  }

  @Test
  func `a refused unlock shows nothing kept`() async throws {
    let device = Device()
    let backend = try await firstRunOnline(device)
    let model = try await offlineRun(device, backend: backend, unlocks: false)
    await model.unlockOffline(reason: "Synthetic reason")
    #expect(model.offlineRead == .refused)
    #expect(model.chats.isEmpty)
    let decision = await model.offlineDecision(.send, conversationID: "conv_1", companionPublicKey: Self.companion)
    #expect(decision == .blocked(.locked))
  }

  @Test
  func `offline sends go through the identity's own Companion once, and fail closed otherwise`() async throws {
    let device = Device()
    let backend = try await firstRunOnline(device)
    let model = try await offlineRun(device, backend: backend)
    await model.unlockOffline(reason: "Synthetic reason")

    // Another Companion: nothing is transmitted, and the text stays a draft.
    let radio = TransmitCounter(.notConfirmed)
    model.setDraft("Synthetic text", for: "conv_1")
    let other = await model.sendOffline(text: "Synthetic text", conversationID: "conv_1", destination: Self.destination,
                                        companionPublicKey: Self.otherCompanion, transmit: radio.transmit)
    #expect(other == .blocked(.companionNotIdentity))
    #expect(radio.sent.isEmpty)
    #expect(model.draft(for: "conv_1") == "Synthetic text")

    // The identity's own Companion under the lease: transmitted once, uncertain, never again.
    let sent = await model.sendOffline(text: "Synthetic text", conversationID: "conv_1", destination: Self.destination,
                                       companionPublicKey: Self.companion, transmit: radio.transmit)
    #expect(sent == .attempted(.notConfirmed))
    #expect(radio.sent == ["Synthetic text"])
    #expect(model.draft(for: "conv_1").isEmpty)
    #expect(model.offlineAttempts("conv_1").map(\.state) == [.notConfirmed])

    // The clock set back behind the trusted mark: refused, nothing transmitted.
    device.clock.now = Date().addingTimeInterval(-3600)
    let rolledBack = await model.sendOffline(text: "Later", conversationID: "conv_1", destination: Self.destination,
                                             companionPublicKey: Self.companion, transmit: radio.transmit)
    #expect(rolledBack == .blocked(.lease(.invalidLease(.clockRolledBack))))

    // After the lease expires: the history still reads, nothing sends.
    device.clock.now = backend.expiresAt.addingTimeInterval(60)
    let expired = await model.sendOffline(text: "Later", conversationID: "conv_1", destination: Self.destination,
                                          companionPublicKey: Self.companion, transmit: radio.transmit)
    #expect(expired == .blocked(.lease(.invalidLease(.expired))))
    #expect(model.chats.map(\.title) == ["Synthetic chat"])
    #expect(radio.sent == ["Synthetic text"])
    #expect(model.draft(for: "conv_1") == "Later", "a refused send stays a draft")
  }

  @Test
  func `back online: offline ends, drafts stay, and nothing is sent by itself`() async throws {
    let device = Device()
    let backend = try await firstRunOnline(device)
    let model = try await offlineRun(device, backend: backend)
    await model.unlockOffline(reason: "Synthetic reason")
    let radio = TransmitCounter(.notConfirmed)
    _ = await model.sendOffline(text: "Uncertain", conversationID: "conv_1", destination: Self.destination,
                                companionPublicKey: Self.companion, transmit: radio.transmit)
    model.setDraft("Written offline", for: "conv_1")
    // Still unreachable: trying again keeps offline mode and its unlock.
    await model.reconnectIfOffline()
    #expect(model.isOffline)
    #expect(model.offlineRead.isUnlocked)

    backend.setOffline(false)
    await model.reconnectIfOffline()
    try await waitUntil("online again") { !model.isOffline && model.snapshot != nil }
    #expect(model.offlineRead == .locked)
    #expect(model.offlineAccount == nil)
    try await waitUntil("draft restored") { model.draft(for: "conv_1") == "Written offline" }
    await model.settleOfflineCache()
    // Nothing was posted, reported or transmitted again by itself.
    #expect(backend.inner.sendRequests.isEmpty)
    #expect(backend.inner.reportRequests.isEmpty)
    #expect(radio.sent == ["Uncertain"])
  }

  @Test
  func `the network returning ends offline mode by itself and keeps the draft`() async throws {
    let device = Device()
    let backend = try await firstRunOnline(device)
    let model = try await offlineRun(device, backend: backend)
    await model.unlockOffline(reason: "Synthetic reason")
    model.setDraft("Written offline", for: "conv_1")
    model.reconnectDelays = [.zero]
    let (paths, input) = AsyncStream<Bool>.makeStream()
    model.startNetworkMonitoring(paths)

    // The path drops, and comes back before the Backend answers: still offline.
    input.yield(false)
    input.yield(true)
    try await Task.sleep(for: .milliseconds(200))
    #expect(model.isOffline)
    #expect(model.showsOfflineShell)

    // The Backend answers again; the next return of the path ends offline mode.
    backend.setOffline(false)
    input.yield(false)
    input.yield(true)
    try await waitUntil("online again") { !model.isOffline && model.snapshot != nil }
    #expect(model.showsOfflineShell == false)
    #expect(model.offlineRead == .locked)
    try await waitUntil("draft restored") { model.draft(for: "conv_1") == "Written offline" }
    // Nothing kept was sent by itself.
    #expect(backend.inner.sendRequests.isEmpty)
    input.finish()
  }

  @Test
  func `signing out while offline purges the kept account`() async throws {
    let device = Device()
    let backend = try await firstRunOnline(device)
    let model = try await offlineRun(device, backend: backend)
    await model.unlockOffline(reason: "Synthetic reason")
    await model.signOut()
    await model.settleOfflineCache()
    #expect(model.offlineAccount == nil)
    #expect(model.chats.isEmpty)
    #expect(try device.files.names().isEmpty)
    #expect(try device.keys.names().isEmpty)
  }

  @Test(arguments: ["session_revoked", "credential_revoked"])
  func `a session found revoked at launch purges the remembered account and its link time`(code: String) async throws {
    let device = Device()
    let defaults = try #require(UserDefaults(suiteName: "mecon-revoked-launch-\(UUID().uuidString)"))
    let integrations = BackendIntegrationStore(defaults: defaults)
    let backend = OfflineSwitchBackend()
    let first = try makeModel(backend, cache: device.cache(), integrations: integrations)
    await first.loadIfNeeded()
    try await waitUntil("history read") { first.snapshot?.isHistoryLoaded("conv_1") == true }
    await first.settleOfflineCache()
    #expect(integrations.integratedAt(Self.alice) != nil)
    #expect(try await device.cache().rememberedAccount(namespace: Self.alice.namespace) == Self.alice)

    // The next launch: the Backend answers, and the stored session was revoked meanwhile. Nothing
    // is signed in or unlocked, so only the remembered account names what to purge.
    backend.inner.endSession(code: code)
    let model = try makeModel(backend, cache: device.cache(), integrations: integrations)
    await model.loadIfNeeded()
    #expect(model.state == .ended(.revoked))
    await model.settleOfflineCache()
    #expect(try await device.cache().rememberedAccount(namespace: Self.alice.namespace) == nil)
    #expect(try device.files.names().isEmpty)
    #expect(try device.keys.names().isEmpty)
    #expect(integrations.integratedAt(Self.alice) == nil)
  }

  /// A model over `account`, as a second run on the device.
  private func revokedAccount(_ backend: OfflineSwitchBackend) throws -> ReaderAccount {
    let url = try #require(URL(string: "https://\(Self.host)/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    return ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: url), cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
  }

  @Test
  func `a revocation followed by a second session read before the model syncs still purges`() async throws {
    let device = Device()
    let backend = try await firstRunOnline(device)
    backend.inner.endSession(code: "session_revoked")
    let account = try revokedAccount(backend)
    await account.restore()
    #expect(await account.state == .ended(.revoked))

    // The model's own read comes second: with the cookie gone it is a plain 401.
    backend.inner.endSession(code: "unauthenticated")
    let model = MeconBackendModel(account: account, offlineCache: device.cache())
    await model.loadIfNeeded()
    #expect(model.state == .signedOut)
    await model.settleOfflineCache()
    #expect(try device.files.names().isEmpty)
    #expect(try device.keys.names().isEmpty)
  }

  @Test
  func `a revocation whose purge was lost with the app runs at the next launch`() async throws {
    let device = Device()
    let defaults = try #require(UserDefaults(suiteName: "mecon-lost-purge-\(UUID().uuidString)"))
    let integrations = BackendIntegrationStore(defaults: defaults)
    let backend = try await firstRunOnline(device)
    integrations.recordIfFirst(Self.alice, now: .now)
    // Marked as the account's read marks it, and nothing after that.
    try await device.cache().markRevoked(namespace: Self.alice.namespace)
    backend.inner.endSession(code: "unauthenticated")

    let model = try makeModel(backend, cache: device.cache(), integrations: integrations)
    await model.loadIfNeeded()
    await model.settleOfflineCache()
    #expect(try device.files.names().isEmpty)
    #expect(try device.keys.names().isEmpty)
    #expect(integrations.integratedAt(Self.alice) == nil)
  }

  @Test
  func `the model marks a revocation before the account forgets its cookie`() async throws {
    let device = Device()
    let backend = try await firstRunOnline(device)
    backend.inner.endSession(code: "session_revoked")
    let account = try revokedAccount(backend)
    let model = MeconBackendModel(account: account, offlineCache: device.cache())
    await model.loadIfNeeded()
    await model.settleOfflineCache()
    #expect(try device.keys.names().isEmpty)
    // A read the model does not follow: only the mark tells the next launch.
    await account.refreshSession()
    #expect(try await device.cache().isPurgePending(namespace: Self.alice.namespace))
  }

  @Test
  func `leaving a Deployment marks the manual account's revocation too`() async throws {
    let device = Device()
    let backend = try await firstRunOnline(device)
    backend.inner.endSession(code: "session_revoked")
    let account = try revokedAccount(backend)
    let model = MeconBackendModel(account: account, offlineCache: device.cache())
    // Launched in a Deployment with no endpoint chosen: the manual account is first read on leaving.
    await model.followDiscovery(deploymentID: "0123456789abcdef0123456789abcdef", endpoint: nil)
    await model.leaveDiscovery()
    #expect(model.state == .ended(.revoked))
    await model.settleOfflineCache()
    #expect(try device.keys.names().isEmpty)
    // A read the model does not follow: only the mark tells the next launch.
    await account.refreshSession()
    #expect(try await device.cache().isPurgePending(namespace: Self.alice.namespace))
  }

  @Test
  func `a revoked answer to the offline reconnect try ends offline use`() async throws {
    let device = Device()
    let backend = try await firstRunOnline(device)
    let model = try await offlineRun(device, backend: backend)
    await model.unlockOffline(reason: "Synthetic reason")
    #expect(model.chats.map(\.title) == ["Synthetic chat"])

    backend.inner.endSession(code: "session_revoked")
    backend.setOffline(false)
    await model.reconnectIfOffline()
    #expect(model.state == .ended(.revoked))
    await model.settleOfflineCache()
    #expect(model.isOffline == false)
    #expect(model.offlineAccount == nil)
    #expect(model.chats.isEmpty)
    #expect(model.snapshot == nil)
    #expect(try device.files.names().isEmpty)
    #expect(try device.keys.names().isEmpty)
  }

  // MARK: A joined Deployment whose discovery chooses no endpoint

  private static let deployment = "dep_00112233445566778899aabbccddeeff"
  private static let onReader = DiscoveredEndpoint(
    deploymentId: deployment, endpointId: "ep-reader", instanceId: "i-reader", origin: "https://\(host)",
    kind: .cloud, idScope: "deployment", sessionId: "synthetic", sessionExpires: 2_000_000_000
  )

  /// A model in discovery mode, signed in through the endpoint `onReader` and live there.
  private func liveOnDiscovery(_ backend: OfflineSwitchBackend, device: Device) async throws -> MeconBackendModel {
    let manual = ReaderAccount(endpointStore: InMemoryEndpointStore(), cookieStores: { _ in InMemorySessionCookieStore() })
    let model = MeconBackendModel(account: manual, discoveredAccount: { endpoint, url in
      let cookies = InMemorySessionCookieStore(initial: endpoint.sessionId.map { SessionCookie(value: $0) })
      return ReaderAccount(
        endpointStore: InMemoryEndpointStore(initial: url), cookieStores: { _ in cookies },
        makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
      )
    }, offlineCache: device.cache())
    model.draftSaveDelay = .zero
    await model.followDiscovery(deploymentID: Self.deployment, endpoint: Self.onReader)
    try await waitUntil("snapshot") { model.snapshot?.isHistoryLoaded("conv_1") == true }
    try await waitUntil("live") { if case .live = model.syncStatus { true } else { false } }
    await model.settleOfflineCache()
    #expect(model.isOffline == false)
    return model
  }

  @Test
  func `no endpoint left while a snapshot is shown is offline, and offers the unlock`() async throws {
    let device = Device()
    let model = try await liveOnDiscovery(OfflineSwitchBackend(), device: device)
    let scope = try #require(model.offlineScope)

    await model.followDiscovery(deploymentID: Self.deployment, endpoint: nil)
    #expect(model.snapshot != nil, "the snapshot stays on screen")
    #expect(model.isOffline)
    #expect(model.offlineAccount == scope)
    #expect(model.showsOfflineShell)
    await model.unlockOffline(reason: "Synthetic reason")
    #expect(model.offlineRead.isUnlocked)
    #expect(model.chats.map(\.title) == ["Synthetic chat"])
  }

  @Test
  func `offline after failed reconnects stays offline when no endpoint is left`() async throws {
    let device = Device()
    let backend = OfflineSwitchBackend()
    let model = try await liveOnDiscovery(backend, device: device)
    backend.setOffline(true)
    backend.inner.dropStream()
    try await waitUntil("offline after reconnects") { model.isOffline }

    await model.followDiscovery(deploymentID: Self.deployment, endpoint: nil)
    #expect(model.isOffline, "a paused sync does not end offline mode")
    #expect(model.showsOfflineShell)
  }

  @Test
  func `an endpoint chosen again leaves offline mode`() async throws {
    let device = Device()
    let model = try await liveOnDiscovery(OfflineSwitchBackend(), device: device)
    await model.followDiscovery(deploymentID: Self.deployment, endpoint: nil)
    #expect(model.isOffline)
    await model.unlockOffline(reason: "Synthetic reason")
    #expect(model.offlineRead.isUnlocked)

    await model.followDiscovery(deploymentID: Self.deployment, endpoint: Self.onReader)
    try await waitUntil("live again") { if case .live = model.syncStatus { true } else { false } }
    #expect(model.isOffline == false)
    #expect(model.showsOfflineShell == false)
    #expect(model.offlineRead == .locked)
  }

  @Test
  func `standalone use is never offline`() async {
    let device = Device()
    let account = ReaderAccount(endpointStore: InMemoryEndpointStore(), cookieStores: { _ in InMemorySessionCookieStore() })
    let model = MeconBackendModel(account: account, offlineCache: device.cache())
    await model.loadIfNeeded()
    await model.settleOfflineCache()
    #expect(model.state == .noEndpoint)
    #expect(model.isOffline == false)
    #expect(model.showsOfflineShell == false)
    await model.reconnectIfOffline()
    #expect(model.isOffline == false)
  }
}
