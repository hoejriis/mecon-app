import Foundation
@testable import MECONReaderAPI
import Testing

// A revocation's purge that is owed (Issue 238): marked before anything else, kept until it
// succeeds, and run by a later launch. Synthetic data only.

private typealias C = CacheWorld

/// Files whose deletion fails while told to.
private final class StuckFiles: OfflineCacheFileStorage, Sendable {
  let inner = InMemoryOfflineCacheFileStorage()
  let stuck = Lock(true)

  func read(name: String) throws -> Data? {
    try inner.read(name: name)
  }

  func write(_ data: Data, name: String) throws {
    try inner.write(data, name: name)
  }

  func remove(name: String) throws {
    if stuck.with({ $0 }) { throw OfflineCacheError.storeFailed(operation: "delete", status: 1) }
    try inner.remove(name: name)
  }

  func names() throws -> [String] {
    try inner.names()
  }
}

@Suite(.timeLimit(.minutes(1))) struct PendingPurgeTests {
  /// Alice's store on the Deployment, remembered, and her store on a host of its own.
  private func seed(_ cache: OfflineCache) async throws {
    for scope in [C.alice, C.aliceElsewhere] {
      try await cache.activate(scope)
      try await cache.setDraft("Synthetic draft", conversationID: "conv_1", for: scope)
    }
  }

  private func cache(_ keys: InMemoryOfflineCacheKeyStore, _ files: any OfflineCacheFileStorage) -> OfflineCache {
    OfflineCache(keys: keys, files: files, cipher: testCipher(), unlocker: ScriptedUnlocker(allow: true), verifier: LeaseWorld.verifier)
  }

  @Test func `a marked account is not read offline, and the next launch purges it and nothing else`() async throws {
    let world = C()
    try await seed(world.cache)
    try await world.cache.markRevoked(namespace: C.alice.namespace)
    let hidden = try await world.cache.rememberedAccount(namespace: C.alice.namespace)
    expectNil(hidden)
    let read = try await world.cache.readForOffline(C.alice, reason: "Synthetic reason")
    expectNil(read)

    let next = cache(world.keys, world.files)
    let purged = await next.runPendingPurges()
    expectEqual(purged, [C.alice])
    try expectTrue(world.holds(C.alice) == (false, false))
    try expectTrue(world.holds(C.aliceElsewhere) == (true, true))
    let pending = try await next.isPurgePending(namespace: C.alice.namespace)
    expectFalse(pending)
    let elsewhere = try await next.rememberedAccount(namespace: C.aliceElsewhere.namespace)
    expectEqual(elsewhere, C.aliceElsewhere)
    let again = await next.runPendingPurges()
    expectEqual(again, [])
  }

  @Test func `a purge that fails stays owed until one succeeds`() async throws {
    let keys = InMemoryOfflineCacheKeyStore()
    let files = StuckFiles()
    let first = cache(keys, files)
    files.stuck.with { $0 = false }
    try await seed(first)
    files.stuck.with { $0 = true }
    let revoked = ReaderAPIError.unauthenticated(APIErrorBody(code: "session_revoked", message: "synthetic", requestID: "req_1", retryable: false))
    let handled = await first.handle(revoked, for: C.alice)
    expectTrue(handled)
    let name = first.storageName(for: C.alice)
    try expectNotNil(files.read(name: name), "the purge failed")

    let second = cache(keys, files)
    let failed = await second.runPendingPurges()
    expectEqual(failed, [])
    let owed = try await second.isPurgePending(namespace: C.alice.namespace)
    expectTrue(owed)
    do {
      try await second.activate(C.alice)
      failTest("activated over a purge still owed")
    } catch {}

    files.stuck.with { $0 = false }
    let purged = await second.runPendingPurges()
    expectEqual(purged, [C.alice], "the account is still known for its link time")
    try expectNil(files.read(name: name))
    try expectNil(keys.read(name: name))
  }

  @Test func `signing in again runs the owed purge first, and is then not purged`() async throws {
    let world = C()
    try await seed(world.cache)
    try await world.cache.markRevoked(namespace: C.alice.namespace)
    try await world.cache.activate(C.alice)
    try expectTrue(world.holds(C.alice) == (false, false))
    try await world.cache.setDraft("New draft", conversationID: "conv_1", for: C.alice)
    let purged = await world.cache.runPendingPurges()
    expectEqual(purged, [])
    try expectTrue(world.holds(C.alice) == (true, true))
    let account = try await world.cache.rememberedAccount(namespace: C.alice.namespace)
    expectEqual(account, C.alice)
  }

  @Test func `a late revocation of the previous user leaves the account signed in now`() async throws {
    let world = C()
    try await world.cache.activate(C.bob)
    try await world.cache.setDraft("Bob's draft", conversationID: "conv_1", for: C.bob)
    try await world.cache.setDraft("Alice's draft", conversationID: "conv_1", for: C.alice)
    try await world.cache.purgeRevoked(C.alice)
    try expectTrue(world.holds(C.alice) == (false, false))
    try expectTrue(world.holds(C.bob) == (true, true))
    let account = try await world.cache.rememberedAccount(namespace: C.bob.namespace)
    expectEqual(account, C.bob)
  }

  @Test func `a sign-out's purge clears the mark`() async throws {
    let world = C()
    try await seed(world.cache)
    try await world.cache.markRevoked(namespace: C.alice.namespace)
    try await world.cache.purgeNamespace(C.alice.namespace)
    let pending = try await world.cache.isPurgePending(namespace: C.alice.namespace)
    expectFalse(pending)
  }
}
