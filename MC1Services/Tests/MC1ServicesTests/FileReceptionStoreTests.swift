import Foundation
@testable import MC1Services
import Testing

/// Synthetic records only. Each test works in its own temporary directory.
@Suite("FileReceptionStore")
struct FileReceptionStoreTests {
  static let epoch = UUID()

  /// Sequences 10...99 keep every encoded line the same length.
  static func record(_ sequence: UInt64) -> CapturedReception {
    CapturedReception(
      sequence: sequence,
      sessionEpoch: epoch,
      deviceKeyHex: String(repeating: "ab", count: 32),
      receivedAtMs: 1_700_000_000_000 + Int64(sequence),
      rawBytes: Data([0x09, 0x00, UInt8(truncatingIfNeeded: sequence)]),
      snrDb: 5.5,
      rssiDbm: -90,
      parsed: true,
      payloadType: 2,
      routeType: 1
    )
  }

  static func records(_ range: ClosedRange<UInt64>) -> [CapturedReception] {
    range.map { record($0) }
  }

  static func lineSize() throws -> Int {
    try JSONEncoder().encode(record(10)).count + 1
  }

  final class TempDirectory {
    let url: URL

    init() {
      url = FileManager.default.temporaryDirectory
        .appending(path: "FileReceptionStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    deinit {
      try? FileManager.default.removeItem(at: url)
    }
  }

  @Test
  func `records survive a restart unchanged`() async throws {
    let dir = TempDirectory()
    let written = Self.records(10...14)
    let first = FileReceptionStore(directory: dir.url)
    try await first.deliver(Array(written.prefix(2)))
    try await first.deliver(Array(written.dropFirst(2)))

    let second = FileReceptionStore(directory: dir.url)
    #expect(try await second.records() == written)
    let status = try await second.status()
    #expect(status.storedCount == 5)
    #expect(try status.storedBytes == 5 * Self.lineSize())
    #expect(status.droppedCount == 0)
    #expect(status.discardedCorruptCount == 0)
  }

  @Test
  func `the record bound drops the oldest and counts them`() async throws {
    let dir = TempDirectory()
    let store = FileReceptionStore(directory: dir.url, maxRecords: 10, compactionFraction: 1)
    try await store.deliver(Self.records(10...19))
    #expect(try await store.status().droppedCount == 0)
    try await store.deliver(Self.records(20...21))

    #expect(try await store.records().map(\.sequence) == Array(12...21))
    let status = try await store.status()
    #expect(status.storedCount == 10)
    #expect(status.droppedCount == 2)
  }

  @Test
  func `a full store compacts to the compaction fraction`() async throws {
    let dir = TempDirectory()
    let store = FileReceptionStore(directory: dir.url, maxRecords: 10, compactionFraction: 0.5)
    try await store.deliver(Self.records(10...20))
    #expect(try await store.records().map(\.sequence) == Array(16...20))
    #expect(try await store.status().droppedCount == 6)
  }

  @Test
  func `a batch larger than the bound keeps only its newest records`() async throws {
    let dir = TempDirectory()
    let store = FileReceptionStore(directory: dir.url, maxRecords: 10, compactionFraction: 1)
    try await store.deliver(Self.records(10...34))
    #expect(try await store.records().map(\.sequence) == Array(25...34))
    #expect(try await store.status().droppedCount == 15)
  }

  @Test
  func `the byte bound drops the oldest and counts them`() async throws {
    let dir = TempDirectory()
    let line = try Self.lineSize()
    let store = FileReceptionStore(directory: dir.url, maxBytes: line * 3 + line / 2, compactionFraction: 1)
    try await store.deliver(Self.records(10...14))

    let status = try await store.status()
    #expect(status.storedCount == 3)
    #expect(status.storedBytes == line * 3)
    #expect(status.droppedCount == 2)
    #expect(try await store.records().map(\.sequence) == [12, 13, 14])
    let onDisk = try Data(contentsOf: store.recordsURL).count
    #expect(onDisk == line * 3)
  }

  @Test
  func `the drop count survives a restart`() async throws {
    let dir = TempDirectory()
    let first = FileReceptionStore(directory: dir.url, maxRecords: 3, compactionFraction: 1)
    try await first.deliver(Self.records(10...14))
    #expect(try await first.status().droppedCount == 2)

    let second = FileReceptionStore(directory: dir.url, maxRecords: 3, compactionFraction: 1)
    #expect(try await second.status().droppedCount == 2)
    try await second.deliver([Self.record(15)])
    #expect(try await second.status().droppedCount == 3)
    #expect(try await second.records().map(\.sequence) == [13, 14, 15])
  }

  @Test
  func `a smaller bound at load trims the stored records`() async throws {
    let dir = TempDirectory()
    try await FileReceptionStore(directory: dir.url).deliver(Self.records(10...19))
    let smaller = FileReceptionStore(directory: dir.url, maxRecords: 4, compactionFraction: 1)
    #expect(try await smaller.records().map(\.sequence) == [16, 17, 18, 19])
    #expect(try await smaller.status().droppedCount == 6)
  }

  @Test
  func `clear deletes everything, survives a restart and leaves the store usable`() async throws {
    let dir = TempDirectory()
    let store = FileReceptionStore(directory: dir.url, maxRecords: 3, compactionFraction: 1)
    try await store.deliver(Self.records(10...14))
    try await store.clear()

    #expect(try await store.status() == ReceptionStoreStatus())
    #expect(try await store.records().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: store.recordsURL.path))
    #expect(!FileManager.default.fileExists(atPath: store.countersURL.path))
    #expect(try await FileReceptionStore(directory: dir.url).status() == ReceptionStoreStatus())

    try await store.deliver([Self.record(20)])
    #expect(try await FileReceptionStore(directory: dir.url).records().map(\.sequence) == [20])
  }

  @Test
  func `clearing an empty store is harmless`() async throws {
    let dir = TempDirectory()
    let store = FileReceptionStore(directory: dir.url)
    try await store.clear()
    #expect(try await store.status() == ReceptionStoreStatus())
  }

  @Test
  func `a corrupt file starts empty and counts the loss`() async throws {
    let dir = TempDirectory()
    try await FileReceptionStore(directory: dir.url).deliver(Self.records(10...12))
    let url = FileReceptionStore(directory: dir.url).recordsURL
    var data = try Data(contentsOf: url)
    data.append(Data("not json\n".utf8))
    try data.append(JSONEncoder().encode(Self.record(13)) + Data([0x0A]))
    try data.write(to: url)

    let store = FileReceptionStore(directory: dir.url)
    let status = try await store.status()
    #expect(status.storedCount == 0)
    #expect(status.storedBytes == 0)
    #expect(status.discardedCorruptCount == 5)
    #expect(try await store.records().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: url.path))

    try await store.deliver([Self.record(20)])
    let reopened = FileReceptionStore(directory: dir.url)
    #expect(try await reopened.records().map(\.sequence) == [20])
    #expect(try await reopened.status().discardedCorruptCount == 5)
  }

  @Test
  func `binary garbage starts empty without crashing`() async throws {
    let dir = TempDirectory()
    try FileManager.default.createDirectory(at: dir.url, withIntermediateDirectories: true)
    let store = FileReceptionStore(directory: dir.url)
    try Data([0xFF, 0x00, 0xFE, 0x0A, 0x7B, 0x0A]).write(to: store.recordsURL)

    let status = try await store.status()
    #expect(status.storedCount == 0)
    #expect(status.discardedCorruptCount == 2)
  }

  @Test
  func `a torn last line loses only that line`() async throws {
    let dir = TempDirectory()
    try await FileReceptionStore(directory: dir.url).deliver(Self.records(10...11))
    let url = FileReceptionStore(directory: dir.url).recordsURL
    var data = try Data(contentsOf: url)
    let whole = try JSONEncoder().encode(Self.record(12))
    data.append(whole.prefix(whole.count / 2))
    try data.write(to: url)

    let store = FileReceptionStore(directory: dir.url)
    let status = try await store.status()
    #expect(status.storedCount == 2)
    #expect(status.discardedCorruptCount == 1)
    #expect(try status.storedBytes == 2 * Self.lineSize())

    try await store.deliver([Self.record(13)])
    #expect(try await FileReceptionStore(directory: dir.url).records().map(\.sequence) == [10, 11, 13])
  }

  @Test
  func `corrupt counters start from zero and keep the records`() async throws {
    let dir = TempDirectory()
    let first = FileReceptionStore(directory: dir.url, maxRecords: 2, compactionFraction: 1)
    try await first.deliver(Self.records(10...13))
    try Data("{".utf8).write(to: first.countersURL)

    let second = FileReceptionStore(directory: dir.url, maxRecords: 2, compactionFraction: 1)
    let status = try await second.status()
    #expect(status.storedCount == 2)
    #expect(status.droppedCount == 0)
  }

  @Test
  func `an unreadable file is kept and the call throws`() async throws {
    let dir = TempDirectory()
    try await FileReceptionStore(directory: dir.url).deliver(Self.records(10...11))
    let url = FileReceptionStore(directory: dir.url).recordsURL
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
    // A process that can read the file anyway (running as root) cannot exercise this path.
    guard (try? Data(contentsOf: url)) == nil else { return }

    let store = FileReceptionStore(directory: dir.url)
    await #expect(throws: (any Error).self) { try await store.status() }
    await #expect(throws: (any Error).self) { try await store.deliver([Self.record(12)]) }
    #expect(FileManager.default.fileExists(atPath: url.path))

    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    #expect(try await store.records().map(\.sequence) == [10, 11])
  }
}
