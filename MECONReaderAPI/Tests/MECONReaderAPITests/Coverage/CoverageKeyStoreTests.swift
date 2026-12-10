import Foundation
@testable import MECONReaderAPI
import Testing

/// A secret item held in memory, with switches for the failures a real store has.
final class FakeSecretItem: CoverageSecretItem {
  let value = Lock<Data?>(nil)
  let adds = Lock(0)
  let removes = Lock(0)
  /// Makes the next add lose a race: another writer stored `winner` first.
  let raceWinner = Lock<Data?>(nil)
  let failRemove = Lock(false)

  func read() throws -> Data? {
    value.with { $0 }
  }

  func addIfAbsent(_ data: Data) throws -> Bool {
    adds.with { $0 += 1 }
    if let winner = raceWinner.with({ w in defer { w = nil }; return w }) {
      value.with { $0 = winner }
      return false
    }
    return value.with { current in
      if current != nil { return false }
      current = data
      return true
    }
  }

  func remove() throws {
    removes.with { $0 += 1 }
    if failRemove.with({ $0 }) { throw CoverageKeyStoreError.storeFailed(operation: "delete", status: -1) }
    value.with { $0 = nil }
  }
}

@Suite(.timeLimit(.minutes(1))) struct CoverageKeyStoreTests {
  @Test func `a key is made once, is 32 bytes and is the same afterwards`() throws {
    let item = FakeSecretItem()
    let store = CoverageItemKeyStore(item: item)
    try expectNil(store.existingKey())
    let key = try store.loadOrCreateKey()
    expectEqual(key.count, 32)
    try expectEqual(store.loadOrCreateKey(), key)
    expectEqual(item.adds.with { $0 }, 1)
    try expectEqual(store.existingKey(), key)
  }

  @Test func `two stores make different keys`() throws {
    try expectTrue(CoverageItemKeyStore(item: FakeSecretItem()).loadOrCreateKey() != CoverageItemKeyStore(item: FakeSecretItem()).loadOrCreateKey())
  }

  @Test func `a lost race uses the winner's key`() throws {
    let item = FakeSecretItem()
    let winner = Data(repeating: 7, count: 32)
    item.raceWinner.with { $0 = winner }
    try expectEqual(CoverageItemKeyStore(item: item).loadOrCreateKey(), winner)
  }

  @Test func `a stored value of the wrong size is replaced, not used`() throws {
    let item = FakeSecretItem()
    item.value.with { $0 = Data(repeating: 1, count: 5) }
    let store = CoverageItemKeyStore(item: item)
    try expectNil(store.existingKey())
    let key = try store.loadOrCreateKey()
    expectEqual(key.count, 32)
    try expectEqual(item.read(), key)
  }

  @Test func `deleting the key removes it and a later key is a new one`() throws {
    let store = CoverageItemKeyStore(item: FakeSecretItem())
    let first = try store.loadOrCreateKey()
    try store.deleteKey()
    try expectNil(store.existingKey())
    try expectTrue(store.loadOrCreateKey() != first)
    try store.deleteKey()
    try store.deleteKey()
  }

  @Test func `the in-memory store behaves the same`() throws {
    let store = InMemoryCoverageKeyStore()
    try expectNil(store.existingKey())
    let key = try store.loadOrCreateKey()
    expectEqual(key.count, 32)
    try expectEqual(store.loadOrCreateKey(), key)
    try store.deleteKey()
    try expectNil(store.existingKey())
  }

  // MARK: Withdrawal

  @Test func `purge deletes the sealing key`() async throws {
    let keys = InMemoryCoverageKeyStore(key: Data(repeating: 9, count: 32))
    let outbox = try await CoverageOutbox(storage: MemoryStorage(), sealer: TestSealer(), keyStore: keys)
    try await outbox.enqueue(rx(1))
    try await outbox.purge()
    try expectNil(keys.existingKey())
  }

  @Test func `withdrawing consent through the uploader deletes the key`() async throws {
    let keys = InMemoryCoverageKeyStore()
    let storage = MemoryStorage()
    let outbox = try await CoverageOutbox(storage: storage, sealer: TestSealer(), keyStore: keys)
    let uploader = CoverageUploader(
      outbox: outbox, transport: ScriptedTransport(script: [CoverageHTTPResponse(status: 500)]), credentials: FakeCredentials([:]), consent: FakeConsent(),
      clock: FakeClock(), random: FakeRandom(), configuration: CoverageUploaderConfiguration(endpoints: [endpointA])
    )
    _ = try keys.loadOrCreateKey()
    _ = try await uploader.record(rx(1))
    try await uploader.withdrawConsent()
    try expectNil(keys.existingKey())
    expectNil(storage.blob.with { $0 })
  }

  @Test func `the key is deleted even when the file cannot be removed, and the failure is reported`() async throws {
    struct Stuck: CoverageOutboxStorage {
      func load() throws -> Data? {
        nil
      }

      func save(_ data: Data) throws {}
      func delete() throws {
        throw CoverageOutboxError.sealFailed
      }
    }
    let keys = InMemoryCoverageKeyStore(key: Data(repeating: 9, count: 32))
    let outbox = try await CoverageOutbox(storage: Stuck(), sealer: TestSealer(), keyStore: keys)
    await #expect(throws: CoverageOutboxError.self) { try await outbox.purge() }
    try expectNil(keys.existingKey())
  }

  @Test func `a failing key deletion is reported after the file is gone`() async throws {
    let item = FakeSecretItem()
    item.failRemove.with { $0 = true }
    let storage = MemoryStorage()
    let outbox = try await CoverageOutbox(storage: storage, sealer: TestSealer(), keyStore: CoverageItemKeyStore(item: item))
    try await outbox.enqueue(rx(1))
    await #expect(throws: CoverageKeyStoreError.self) { try await outbox.purge() }
    expectNil(storage.blob.with { $0 })
  }

  #if canImport(CryptoKit)
    @Test func `sealed data cannot be opened after the key is deleted`() async throws {
      let keys = InMemoryCoverageKeyStore()
      let sealer = KeyStoreCoverageSealer(keyStore: keys)
      let storage = MemoryStorage()
      let outbox = try await CoverageOutbox(storage: storage, sealer: sealer, keyStore: keys)
      try await outbox.enqueue(rx(1))
      let leftover = try unwrap(storage.blob.with { $0 })
      try expectEqual(sealer.open(leftover).isEmpty, false)
      try await outbox.purge()
      try expectThrows(sealer.open(leftover))
      // A copy of the old file opens as unreadable and is discarded, never read with a new key.
      let copy = MemoryStorage()
      copy.blob.with { $0 = leftover }
      let reopened = try await CoverageOutbox(storage: copy, sealer: sealer, keyStore: keys)
      await check(reopened.count, 0)
      await check(reopened.discardedUnreadableFile, true)
    }

    @Test func `an outbox restarts with the same key and keeps its records`() async throws {
      let keys = InMemoryCoverageKeyStore()
      let storage = MemoryStorage()
      let first = try await CoverageOutbox(storage: storage, sealer: KeyStoreCoverageSealer(keyStore: keys), keyStore: keys)
      try await first.enqueue(rx(1))
      let second = try await CoverageOutbox(storage: storage, sealer: KeyStoreCoverageSealer(keyStore: keys), keyStore: keys)
      await check(second.observationIDs, [obsID(1)])
    }
  #endif
}

#if canImport(Security)
  /// Real Keychain. Off by default: an unsigned test host or simulator can fail or hang on it.
  /// Run with MECON_KEYCHAIN_TESTS=1.
  @Suite(.serialized, .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["MECON_KEYCHAIN_TESTS"] == "1"))
  struct KeychainCoverageKeyStoreTests {
    @Test func `the Keychain store makes, keeps and deletes a key`() throws {
      let store = KeychainCoverageKeyStore(service: "mecon.coverage-outbox.test-\(UUID().uuidString)", account: "sealing-key")
      defer { try? store.deleteKey() }
      try expectNil(store.existingKey())
      let key = try store.loadOrCreateKey()
      expectEqual(key.count, 32)
      try expectEqual(store.loadOrCreateKey(), key)
      try store.deleteKey()
      try expectNil(store.existingKey())
    }
  }
#endif
