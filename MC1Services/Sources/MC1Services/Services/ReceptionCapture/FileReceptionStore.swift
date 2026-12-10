import Foundation

/// Counters of the on-device reception store, for a status surface or a test.
public struct ReceptionStoreStatus: Sendable, Equatable {
  /// Records currently held on disk.
  public var storedCount: Int
  /// Bytes of the records file.
  public var storedBytes: Int
  /// Oldest records removed to keep the store within its bounds.
  public var droppedCount: Int
  /// Records lost because the file could not be decoded when it was loaded.
  public var discardedCorruptCount: Int

  public init(storedCount: Int = 0, storedBytes: Int = 0, droppedCount: Int = 0, discardedCorruptCount: Int = 0) {
    self.storedCount = storedCount
    self.storedBytes = storedBytes
    self.droppedCount = droppedCount
    self.discardedCorruptCount = discardedCorruptCount
  }
}

/// Keeps captured receptions on the device, as JSON Lines in one file, bounded by record count and bytes.
///
/// Local only: it never sends anything. When a bound is exceeded the oldest records are removed until
/// the store is at `compactionFraction` of each bound, so a full store rewrites its file once per slice
/// of new data rather than on every batch; every removed record is counted in `droppedCount`.
///
/// A file that cannot be read (for example while the device is locked before first unlock) is left
/// untouched and the call throws, so the capture keeps its buffer and retries. A file that reads but
/// does not decode is discarded and the store starts empty, counting the lost records; a torn last
/// line (a write cut short) loses only that line.
public actor FileReceptionStore: ReceptionSink {
  public static let defaultMaxRecords = 20000
  public static let defaultMaxBytes = 16 * 1024 * 1024

  /// The directory used in the app: `Application Support/ReceptionCapture`.
  public static var defaultDirectory: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appending(path: "ReceptionCapture", directoryHint: .isDirectory)
  }

  private struct Counters: Codable {
    var dropped = 0
    var discardedCorrupt = 0
  }

  public nonisolated let directory: URL
  private let maxRecords: Int
  private let maxBytes: Int
  private let compactionFraction: Double

  private var loaded = false
  /// Byte length of each stored line, newline included, oldest first.
  private var lineSizes: [Int] = []
  private var totalBytes = 0
  private var counters = Counters()

  public init(
    directory: URL = FileReceptionStore.defaultDirectory,
    maxRecords: Int = FileReceptionStore.defaultMaxRecords,
    maxBytes: Int = FileReceptionStore.defaultMaxBytes,
    compactionFraction: Double = 0.9
  ) {
    self.directory = directory
    self.maxRecords = max(1, maxRecords)
    self.maxBytes = max(1, maxBytes)
    self.compactionFraction = min(1, max(0, compactionFraction))
  }

  nonisolated var recordsURL: URL {
    directory.appending(path: "receptions.jsonl")
  }

  nonisolated var countersURL: URL {
    directory.appending(path: "receptions-state.json")
  }

  // MARK: - Public API

  public func status() throws -> ReceptionStoreStatus {
    try loadIfNeeded()
    return ReceptionStoreStatus(
      storedCount: lineSizes.count,
      storedBytes: totalBytes,
      droppedCount: counters.dropped,
      discardedCorruptCount: counters.discardedCorrupt
    )
  }

  /// Every stored record, oldest first.
  public func records() throws -> [CapturedReception] {
    try loadIfNeeded()
    guard let data = try readRecordsFile() else { return [] }
    let decoder = JSONDecoder()
    return try Self.lines(of: data).map { try decoder.decode(CapturedReception.self, from: data[$0]) }
  }

  public func deliver(_ batch: [CapturedReception]) async throws {
    guard !batch.isEmpty else { return }
    try loadIfNeeded()
    let encoder = JSONEncoder()
    var chunk = Data()
    var sizes: [Int] = []
    sizes.reserveCapacity(batch.count)
    for record in batch {
      var line = try encoder.encode(record)
      line.append(0x0A)
      sizes.append(line.count)
      chunk.append(line)
    }
    try append(chunk)
    lineSizes.append(contentsOf: sizes)
    totalBytes += chunk.count
    try enforceBounds()
  }

  /// Deletes every stored record and resets the counters.
  public func clear() throws {
    let fileManager = FileManager.default
    for url in [recordsURL, countersURL] where fileManager.fileExists(atPath: url.path) {
      try fileManager.removeItem(at: url)
    }
    lineSizes = []
    totalBytes = 0
    counters = Counters()
    loaded = true
  }

  // MARK: - Loading

  private func loadIfNeeded() throws {
    guard !loaded else { return }
    counters = Self.readCounters(at: countersURL)
    lineSizes = []
    totalBytes = 0
    if let data = try readRecordsFile() {
      try recover(from: data)
    }
    loaded = true
    try enforceBounds()
  }

  /// Rebuilds the line index from `data`, discarding what does not decode.
  private func recover(from data: Data) throws {
    let ranges = Self.lines(of: data)
    let decoder = JSONDecoder()
    let firstBad = ranges.firstIndex { (try? decoder.decode(CapturedReception.self, from: data[$0])) == nil }
    guard let firstBad else {
      lineSizes = ranges.map { $0.count + 1 }
      totalBytes = data.count
      return
    }
    let tornTail = firstBad == ranges.count - 1 && data.last != 0x0A
    if tornTail {
      let kept = ranges.dropLast()
      lineSizes = kept.map { $0.count + 1 }
      totalBytes = lineSizes.reduce(0, +)
      counters.discardedCorrupt += 1
      try writeRecordsFile(data.prefix(totalBytes))
    } else {
      counters.discardedCorrupt += ranges.count
      try FileManager.default.removeItem(at: recordsURL)
    }
    try writeCounters()
  }

  /// Byte ranges of the non-empty lines in `data`, without their newlines.
  private static func lines(of data: Data) -> [Range<Data.Index>] {
    var ranges: [Range<Data.Index>] = []
    var start = data.startIndex
    while start < data.endIndex {
      let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
      if end > start { ranges.append(start..<end) }
      start = end < data.endIndex ? data.index(after: end) : end
    }
    return ranges
  }

  // MARK: - Bounds

  private func enforceBounds() throws {
    guard lineSizes.count > maxRecords || totalBytes > maxBytes else { return }
    let recordTarget = Int(Double(maxRecords) * compactionFraction)
    let byteTarget = Int(Double(maxBytes) * compactionFraction)
    var dropCount = 0
    var dropBytes = 0
    while dropCount < lineSizes.count,
          lineSizes.count - dropCount > recordTarget || totalBytes - dropBytes > byteTarget {
      dropBytes += lineSizes[dropCount]
      dropCount += 1
    }
    guard let data = try readRecordsFile() else {
      lineSizes = []
      totalBytes = 0
      return
    }
    try writeRecordsFile(data.dropFirst(dropBytes))
    lineSizes.removeFirst(dropCount)
    totalBytes -= dropBytes
    counters.dropped += dropCount
    try writeCounters()
  }

  // MARK: - Files

  private func readRecordsFile() throws -> Data? {
    do {
      return try Data(contentsOf: recordsURL)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  private func prepareDirectory() throws {
    let fileManager = FileManager.default
    guard !fileManager.fileExists(atPath: directory.path) else { return }
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: Self.protectionAttributes)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var url = directory
    try? url.setResourceValues(values)
  }

  private func append(_ chunk: Data) throws {
    try prepareDirectory()
    let fileManager = FileManager.default
    if !fileManager.fileExists(atPath: recordsURL.path) {
      guard fileManager.createFile(atPath: recordsURL.path, contents: nil, attributes: Self.protectionAttributes) else {
        throw CocoaError(.fileWriteUnknown)
      }
    }
    let handle = try FileHandle(forWritingTo: recordsURL)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: chunk)
  }

  private func writeRecordsFile(_ data: Data) throws {
    try prepareDirectory()
    try data.write(to: recordsURL, options: Self.writeOptions)
  }

  private func writeCounters() throws {
    try prepareDirectory()
    try JSONEncoder().encode(counters).write(to: countersURL, options: Self.writeOptions)
  }

  /// Unreadable counters start from zero; they are diagnostics, not data.
  private static func readCounters(at url: URL) -> Counters {
    guard let data = try? Data(contentsOf: url) else { return Counters() }
    return (try? JSONDecoder().decode(Counters.self, from: data)) ?? Counters()
  }

  #if os(iOS) || os(watchOS) || os(tvOS) || os(visionOS)
    private static var protectionAttributes: [FileAttributeKey: Any]? {
      [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
    }

    private static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
  #else
    private static var protectionAttributes: [FileAttributeKey: Any]? {
      nil
    }

    private static let writeOptions: Data.WritingOptions = [.atomic]
  #endif
}
