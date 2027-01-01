import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// An offline cache over in-memory stores with the real AES-GCM cipher, for the app's tests.
/// No Keychain item or file is written.
struct OfflineCacheTestWorld {
  let keys = InMemoryOfflineCacheKeyStore()
  let files = InMemoryOfflineCacheFileStorage()
  let cache: OfflineCache

  init() {
    cache = OfflineCache(keys: keys, files: files, cipher: AESGCMOfflineCacheCipher(), verifier: LeaseVerifier())
  }

  /// Whether the scope's file or its key is still held.
  func holds(_ scope: OfflineCacheScope) throws -> Bool {
    let name = cache.storageName(for: scope)
    return try files.read(name: name) != nil || keys.read(name: name) != nil
  }

  /// Waits until the scope's store exists, letting the model's queued cache work run.
  @MainActor
  func waitUntilHeld(_ scope: OfflineCacheScope, model: MeconBackendModel) async throws {
    for _ in 0..<200 {
      await model.settleOfflineCache()
      if try holds(scope) { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out waiting for the offline store")
    throw CancellationError()
  }
}

@Suite("MECON Backend offline cache", .serialized)
@MainActor
struct MeconBackendOfflineCacheTests {
  private static let host = "reader.example.invalid"
  private static let alice = OfflineCacheScope.host(host, userID: "usr_synthetic_alice")
  private static let bob = OfflineCacheScope.host(host, userID: "usr_synthetic_bob")

  private func makeModel(_ backend: FakeBackend, cache: OfflineCacheTestWorld) throws -> MeconBackendModel {
    let url = try #require(URL(string: "https://\(Self.host)/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: url),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    return MeconBackendModel(account: account, offlineCache: cache.cache)
  }

  private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  @Test
  func `a signed-in account's history is kept encrypted, and sign-out deletes it with its key`() async throws {
    let world = OfflineCacheTestWorld()
    let model = try makeModel(FakeBackend(), cache: world)
    await model.loadIfNeeded()
    try await waitUntil("history read") { model.snapshot?.isHistoryLoaded("conv_1") == true }
    #expect(model.offlineScope == Self.alice)
    try await world.waitUntilHeld(Self.alice, model: model)
    let sealed = try world.files.read(name: world.cache.storageName(for: Self.alice))
    let stored = try #require(sealed)
    #expect(stored.range(of: Data("Synthetic hello".utf8)) == nil, "the file is sealed, not plain text")
    let unlocked = OfflineCache(keys: world.keys, files: world.files, cipher: AESGCMOfflineCacheCipher(),
                                unlocker: AlwaysUnlocks(), verifier: LeaseVerifier())
    let read = try await unlocked.readForOffline(Self.alice, reason: "Synthetic")
    let contents = try #require(read)
    #expect(contents.history.map(\.text) == ["Synthetic hello"])
    #expect(contents.conversations.map(\.title) == ["Synthetic chat"])
    // Renewal ran once signed in; this synthetic Backend serves no lease keys.
    try await waitUntil("lease refresh recorded") { model.leaseRefresh != nil }

    await model.signOut()
    await model.settleOfflineCache()
    #expect(try world.holds(Self.alice) == false)
    #expect(model.offlineScope == nil)
  }

  @Test
  func `another user on the same Backend purges the previous user's store`() async throws {
    let world = OfflineCacheTestWorld()
    try await world.cache.setDraft("Bob's draft", conversationID: "conv_b", for: Self.bob)
    #expect(try world.holds(Self.bob))
    let model = try makeModel(FakeBackend(), cache: world)
    await model.loadIfNeeded()
    try await world.waitUntilHeld(Self.alice, model: model)
    #expect(try world.holds(Self.bob) == false)
  }

  @Test
  func `a revoked session purges the store and its key`() async throws {
    let world = OfflineCacheTestWorld()
    let revoked = #"{"event_id":"e1","kind":"session_revoked","occurred_at":"2030-01-15T10:00:00Z","resource_id":null,"version":1}"#
    let backend = FakeBackend(streamFrames: ["id: e1\ndata: \(revoked)\n\n"], revokeAfterStream: true)
    let model = try makeModel(backend, cache: world)
    await model.loadIfNeeded()
    try await waitUntil("signed out after revocation") {
      if case .ended(.sessionExpired) = model.state { true } else { false }
    }
    await model.settleOfflineCache()
    #expect(try world.holds(Self.alice) == false)
  }

  @Test(arguments: ["session_revoked", "credential_revoked"])
  func `a session read that answers revoked purges the store, its key and the remembered account`(code: String) async throws {
    let world = OfflineCacheTestWorld()
    let backend = FakeBackend()
    let model = try makeModel(backend, cache: world)
    await model.loadIfNeeded()
    try await world.waitUntilHeld(Self.alice, model: model)
    #expect(try await world.cache.rememberedAccount(namespace: Self.alice.namespace) == Self.alice)

    // Seen at launch, on return to the foreground or on a reconnect try: a session read, not the stream.
    backend.endSession(code: code)
    await model.refresh()
    #expect(model.state == .ended(.revoked))
    await model.settleOfflineCache()
    #expect(try world.holds(Self.alice) == false)
    #expect(model.offlineScope == nil)
    // Offline entry reads the remembered account: there is none left to unlock.
    #expect(try await world.cache.rememberedAccount(namespace: Self.alice.namespace) == nil)
  }

  @Test
  func `a plain 401 on a session read keeps the store for the next sign-in`() async throws {
    let world = OfflineCacheTestWorld()
    let backend = FakeBackend()
    let model = try makeModel(backend, cache: world)
    await model.loadIfNeeded()
    try await world.waitUntilHeld(Self.alice, model: model)

    backend.endSession(code: "unauthenticated")
    await model.refresh()
    #expect(model.state == .ended(.sessionExpired))
    await model.settleOfflineCache()
    #expect(try world.holds(Self.alice))
    #expect(try await world.cache.rememberedAccount(namespace: Self.alice.namespace) == Self.alice)
  }

  @Test
  func `removing the endpoint purges its store`() async throws {
    let world = OfflineCacheTestWorld()
    let model = try makeModel(FakeBackend(), cache: world)
    await model.loadIfNeeded()
    try await world.waitUntilHeld(Self.alice, model: model)
    await model.removeEndpoint()
    await model.settleOfflineCache()
    #expect(try world.holds(Self.alice) == false)
  }

  @Test
  func `standalone, with no endpoint, nothing is kept`() async throws {
    let world = OfflineCacheTestWorld()
    let account = ReaderAccount(endpointStore: InMemoryEndpointStore(), cookieStores: { _ in InMemorySessionCookieStore() })
    let model = MeconBackendModel(account: account, offlineCache: world.cache)
    await model.loadIfNeeded()
    await model.settleOfflineCache()
    #expect(model.state == .noEndpoint)
    #expect(model.offlineScope == nil)
    #expect(try world.files.names().isEmpty)
    #expect(try world.keys.names().isEmpty)
  }
}

private struct AlwaysUnlocks: OfflineCacheUnlocker {
  func unlock(reason _: String) async -> Bool {
    true
  }
}
