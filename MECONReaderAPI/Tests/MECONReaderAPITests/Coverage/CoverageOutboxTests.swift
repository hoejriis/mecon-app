import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct CoverageOutboxTests {
  private func tempFile() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("coverage-outbox-\(UUID().uuidString)").appendingPathComponent("outbox.bin")
  }

  @Test func `the outbox survives a restart in order`() async throws {
    let url = tempFile()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let first = try await CoverageOutbox(storage: FileCoverageOutboxStorage(url: url), sealer: TestSealer())
    for n in 1...5 {
      try await first.enqueue(rx(n))
    }
    try await first.remove(ids: [obsID(2)])
    let second = try await CoverageOutbox(storage: FileCoverageOutboxStorage(url: url), sealer: TestSealer())
    await check(second.observationIDs, [obsID(1), obsID(3), obsID(4), obsID(5)])
    await check(second.head(limit: 2), [rx(1), rx(3)])
    await check(second.byteSize, first.byteSize)
  }

  @Test func `the count bound drops the oldest and counts them`() async throws {
    let outbox = try await CoverageOutbox(storage: MemoryStorage(), sealer: TestSealer(), limits: CoverageOutboxLimits(maxCount: 3, maxBytes: 1_000_000))
    for n in 1...5 {
      try await outbox.enqueue(rx(n))
    }
    await check(outbox.observationIDs, [obsID(3), obsID(4), obsID(5)])
    await check(outbox.droppedOverflow, 2)
  }

  @Test func `the byte bound drops the oldest and counts them`() async throws {
    let one = try CoverageOutbox.encodedSize(rx(1))
    let outbox = try await CoverageOutbox(storage: MemoryStorage(), sealer: TestSealer(), limits: CoverageOutboxLimits(maxCount: 1000, maxBytes: one * 2 + one / 2))
    for n in 1...4 {
      try await outbox.enqueue(rx(n))
    }
    await check(outbox.observationIDs, [obsID(3), obsID(4)])
    await check(outbox.droppedOverflow, 2)
    let size = await outbox.byteSize
    expectTrue(size <= one * 2 + one / 2)
  }

  @Test func `a record larger than the byte bound is dropped and counted`() async throws {
    let outbox = try await CoverageOutbox(storage: MemoryStorage(), sealer: TestSealer(), limits: CoverageOutboxLimits(maxCount: 10, maxBytes: 20))
    try await check(outbox.enqueue(rx(1)), .tooLarge)
    await check(outbox.count, 0)
    await check(outbox.droppedOverflow, 1)
  }

  @Test func `shrunken bounds apply when an older file is opened`() async throws {
    let storage = MemoryStorage()
    let big = try await CoverageOutbox(storage: storage, sealer: TestSealer())
    for n in 1...6 {
      try await big.enqueue(rx(n))
    }
    let small = try await CoverageOutbox(storage: storage, sealer: TestSealer(), limits: CoverageOutboxLimits(maxCount: 2, maxBytes: 1_000_000))
    await check(small.observationIDs, [obsID(5), obsID(6)])
    await check(small.droppedOverflow, 4)
  }

  @Test func `the same identifier is queued once`() async throws {
    let outbox = try await CoverageOutbox(storage: MemoryStorage(), sealer: TestSealer())
    try await check(outbox.enqueue(rx(1)), .queued)
    try await check(outbox.enqueue(rx(1)), .alreadyQueued)
    await check(outbox.count, 1)
  }

  @Test func `the stored file holds no plaintext field`() async throws {
    let url = tempFile()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let outbox = try await CoverageOutbox(storage: FileCoverageOutboxStorage(url: url), sealer: TestSealer())
    try await outbox.enqueue(rx(7))
    try await outbox.drop([CoverageDroppedRecord(observationID: obsID(7), reason: "bad_position", at: 1)])
    try await outbox.enqueue(rx(8))
    let raw = try Data(contentsOf: url)
    expectTrue(raw.count > 50)
    for needle in ["observation_id", "n_0000", obsID(8), "captured_at", "position", "heard", "repeater_id", "lat", "bad_position", "entries"] {
      expectNil(raw.range(of: Data(needle.utf8)), "plaintext \(needle) found in the file")
    }
  }

  #if canImport(CryptoKit)
    @Test func `AES GCM seals the outbox with a fresh nonce and refuses a wrong key or a flipped bit`() throws {
      let keyData = Data((0..<32).map { UInt8($0) })
      let sealer = try unwrap(AESGCMCoverageSealer(keyData: keyData))
      expectNil(AESGCMCoverageSealer(keyData: Data(count: 16)))
      let plain = Data("{\"observation_id\":\"n_00\"}".utf8)
      let a = try sealer.seal(plain)
      let b = try sealer.seal(plain)
      expectTrue(a != b, "two seals of the same bytes must differ (nonce)")
      expectNil(a.range(of: Data("observation_id".utf8)))
      try check(sealer.open(a), plain)
      let other = try unwrap(AESGCMCoverageSealer(keyData: Data(repeating: 9, count: 32)))
      try expectThrows(other.open(a))
      var flipped = a
      flipped[flipped.count - 1] ^= 1
      try expectThrows(sealer.open(flipped))
    }

    @Test func `an outbox on disk sealed with AES GCM restarts and shows no plaintext`() async throws {
      let url = tempFile()
      defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
      let sealer = try unwrap(AESGCMCoverageSealer(keyData: Data(repeating: 3, count: 32)))
      let first = try await CoverageOutbox(storage: FileCoverageOutboxStorage(url: url), sealer: sealer)
      try await first.enqueue(rx(1))
      let raw = try Data(contentsOf: url)
      expectNil(raw.range(of: Data("captured_at".utf8)))
      expectNil(raw.range(of: Data(obsID(1).utf8)))
      let second = try await CoverageOutbox(storage: FileCoverageOutboxStorage(url: url), sealer: sealer)
      await check(second.observationIDs, [obsID(1)])
    }
  #endif

  @Test func `a file that cannot be opened is discarded and reported`() async throws {
    let storage = MemoryStorage()
    let first = try await CoverageOutbox(storage: storage, sealer: TestSealer(key: 1))
    try await first.enqueue(rx(1))
    let second = try await CoverageOutbox(storage: storage, sealer: TestSealer(key: 2))
    await check(second.count, 0)
    await check(second.discardedUnreadableFile, true)
    try expectNil(storage.load())
  }

  @Test func `purge empties memory and storage and resets the counters`() async throws {
    let storage = MemoryStorage()
    let outbox = try await CoverageOutbox(storage: storage, sealer: TestSealer(), limits: CoverageOutboxLimits(maxCount: 2, maxBytes: 1_000_000))
    for n in 1...4 {
      try await outbox.enqueue(rx(n))
    }
    try await outbox.drop([CoverageDroppedRecord(observationID: obsID(3), reason: "bad_time", at: 1)])
    try expectNotNil(storage.load())
    try await outbox.purge()
    try expectNil(storage.load())
    await check(outbox.count, 0)
    await check(outbox.droppedOverflow, 0)
    await check(outbox.rejections.count, 0)
    await check(outbox.byteSize, 0)
    // And it works again afterwards.
    try await check(outbox.enqueue(rx(3)), .queued)
  }

  @Test func `dropping a record after a purge writes nothing back`() async throws {
    let storage = MemoryStorage()
    let outbox = try await CoverageOutbox(storage: storage, sealer: TestSealer())
    try await outbox.enqueue(rx(1))
    try await outbox.purge()
    try await outbox.drop([CoverageDroppedRecord(observationID: obsID(1), reason: "bad_time", at: 1)])
    await check(outbox.rejections.count, 0)
    try expectNil(storage.load())
  }
}
