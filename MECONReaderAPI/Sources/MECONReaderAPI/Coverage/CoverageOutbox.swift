import Foundation

// A bounded, durable, encrypted outbox for observations that have not been acknowledged yet.

/// Where the sealed outbox bytes live. One blob; replaced whole.
public protocol CoverageOutboxStorage: Sendable {
  func load() throws -> Data?
  func save(_ data: Data) throws
  func delete() throws
}

/// Encrypts what the storage holds. The key is the app's to keep (`CoverageKeyStore`).
public protocol CoverageSealer: Sendable {
  func seal(_ plaintext: Data) throws -> Data
  func open(_ sealed: Data) throws -> Data
}

/// A file at a path the caller picks, replaced atomically on each save. Foundation only.
public struct FileCoverageOutboxStorage: CoverageOutboxStorage {
  public let url: URL
  public init(url: URL) {
    self.url = url
  }

  public func load() throws -> Data? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try Data(contentsOf: url)
  }

  public func save(_ data: Data) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
  }

  public func delete() throws {
    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
  }
}

/// Bounds of one outbox. Its own, not the contract's (README section 4, offline replay).
public struct CoverageOutboxLimits: Sendable, Equatable {
  public var maxCount: Int
  public var maxBytes: Int
  public init(maxCount: Int = 5000, maxBytes: Int = 4 * 1024 * 1024) {
    self.maxCount = max(1, maxCount)
    self.maxBytes = max(1, maxBytes)
  }
}

/// An observation the Backend rejected for good, kept briefly so the user can be told.
public struct CoverageDroppedRecord: Codable, Sendable, Equatable {
  public var observationID: String
  public var reason: String
  public var at: Int
  public init(observationID: String, reason: String, at: Int) {
    self.observationID = observationID
    self.reason = reason
    self.at = at
  }
}

public enum CoverageEnqueueResult: Sendable, Equatable {
  case queued
  /// The same identifier is already in the outbox: nothing changed.
  case alreadyQueued
  /// A single record larger than the byte bound: dropped and counted.
  case tooLarge
}

public enum CoverageOutboxError: Error, Equatable, Sendable {
  case sealFailed
}

public actor CoverageOutbox {
  struct Entry: Codable, Equatable {
    var observation: CoverageObservation
    var bytes: Int
  }

  struct State: Codable, Equatable {
    var version = 1
    var entries: [Entry] = []
    var droppedOverflow = 0
    var rejections: [CoverageDroppedRecord] = []
  }

  static let maxRememberedRejections = 100

  private let storage: any CoverageOutboxStorage
  private let sealer: any CoverageSealer
  private let limits: CoverageOutboxLimits
  private let keyStore: (any CoverageKeyStore)?
  private var state = State()
  private var totalBytes = 0
  private var ids = Set<String>()
  /// True when a stored file existed but could not be opened (a lost key or damage); it was discarded.
  public private(set) var discardedUnreadableFile = false

  /// Opens the outbox from storage. A file that cannot be opened is discarded, never guessed at.
  /// With a `keyStore`, `purge()` also deletes the sealing key, so sealed bytes that outlive the purge cannot be read.
  public init(
    storage: any CoverageOutboxStorage, sealer: any CoverageSealer, limits: CoverageOutboxLimits = CoverageOutboxLimits(),
    keyStore: (any CoverageKeyStore)? = nil
  ) async throws {
    self.storage = storage
    self.sealer = sealer
    self.limits = limits
    self.keyStore = keyStore
    if let sealed = try storage.load() {
      if let plain = try? sealer.open(sealed), let loaded = try? JSONDecoder().decode(State.self, from: plain), loaded.version == 1 {
        state = loaded
        rebuildIndex()
        // Bounds may have shrunk since the file was written.
        trim()
      } else {
        discardedUnreadableFile = true
        try storage.delete()
      }
    }
  }

  public var count: Int {
    state.entries.count
  }

  public var byteSize: Int {
    totalBytes
  }

  /// Records dropped to stay inside the bounds (oldest first), since the outbox was created or last purged.
  public var droppedOverflow: Int {
    state.droppedOverflow
  }

  public var rejections: [CoverageDroppedRecord] {
    state.rejections
  }

  public var observationIDs: [String] {
    state.entries.map(\.observation.observationID)
  }

  /// Appends one observation, dropping the oldest ones when a bound is exceeded.
  @discardableResult
  public func enqueue(_ observation: CoverageObservation) throws -> CoverageEnqueueResult {
    if ids.contains(observation.observationID) { return .alreadyQueued }
    let size = try Self.encodedSize(observation)
    if size > limits.maxBytes {
      state.droppedOverflow += 1
      try persist()
      return .tooLarge
    }
    state.entries.append(Entry(observation: observation, bytes: size))
    ids.insert(observation.observationID)
    totalBytes += size
    trim()
    try persist()
    return .queued
  }

  /// The oldest observations, at most `limit`, in queue order.
  public func head(limit: Int) -> [CoverageObservation] {
    state.entries.prefix(max(0, limit)).map(\.observation)
  }

  /// Removes acknowledged observations (accepted or duplicate).
  public func remove(ids removed: Set<String>) throws {
    guard !removed.isEmpty else { return }
    state.entries.removeAll { removed.contains($0.observation.observationID) }
    rebuildIndex()
    try persist()
  }

  /// Removes observations the Backend rejected for good and remembers why, newest last.
  public func drop(_ rejected: [CoverageDroppedRecord]) throws {
    // Only what is still queued: after a purge nothing of a dropped record may be written back.
    let rejected = rejected.filter { ids.contains($0.observationID) }
    guard !rejected.isEmpty else { return }
    let gone = Set(rejected.map(\.observationID))
    state.entries.removeAll { gone.contains($0.observation.observationID) }
    state.rejections.append(contentsOf: rejected)
    if state.rejections.count > Self.maxRememberedRejections { state.rejections.removeFirst(state.rejections.count - Self.maxRememberedRejections) }
    rebuildIndex()
    try persist()
  }

  /// Consent withdrawal: forgets every record, counter and rejection, deletes the file and the sealing key.
  /// Both deletions are attempted whatever happens to the first; the first failure is rethrown.
  public func purge() throws {
    state = State()
    ids = []
    totalBytes = 0
    var failure: (any Error)?
    do { try storage.delete() } catch {
      // The file could not be removed: overwrite it with an empty state so no record outlives the withdrawal.
      try? storage.save(sealer.seal(JSONEncoder().encode(State())))
      failure = error
    }
    do { try keyStore?.deleteKey() } catch { failure = failure ?? error }
    if let failure { throw failure }
  }

  private func trim() {
    while state.entries.count > limits.maxCount || (totalBytes > limits.maxBytes && !state.entries.isEmpty) {
      let gone = state.entries.removeFirst()
      ids.remove(gone.observation.observationID)
      totalBytes -= gone.bytes
      state.droppedOverflow += 1
    }
  }

  private func rebuildIndex() {
    ids = Set(state.entries.map(\.observation.observationID))
    totalBytes = state.entries.reduce(0) { $0 + $1.bytes }
  }

  private func persist() throws {
    let plain = try JSONEncoder().encode(state)
    try storage.save(sealer.seal(plain))
  }

  static func encodedSize(_ o: CoverageObservation) throws -> Int {
    try JSONEncoder().encode(o).count
  }
}
