import Foundation

// The plumbing a coverage UI sits on: consent on record (off until the user turns it on), flush on demand and after
// a backoff, and one status value. No screen, no location capture and no record producer live here.

// MARK: Consent storage

/// Where the user's consent to upload coverage is kept. Off when nothing is stored.
public protocol CoverageConsentStore: Sendable {
  func load() -> Bool
  func save(_ granted: Bool)
}

/// Consent in `UserDefaults`, under one key. A missing value reads as off.
public final class UserDefaultsCoverageConsentStore: CoverageConsentStore, @unchecked Sendable {
  public static let defaultKey = "mecon.coverage.uploadConsent"
  private let defaults: UserDefaults
  private let key: String

  public init(defaults: UserDefaults = .standard, key: String = UserDefaultsCoverageConsentStore.defaultKey) {
    self.defaults = defaults
    self.key = key
  }

  public func load() -> Bool {
    defaults.bool(forKey: key)
  }

  public func save(_ granted: Bool) {
    defaults.set(granted, forKey: key)
  }
}

/// For tests and previews: consent lives as long as the object.
public final class InMemoryCoverageConsentStore: CoverageConsentStore, @unchecked Sendable {
  private let lock = NSLock()
  private var granted: Bool

  public init(granted: Bool = false) {
    self.granted = granted
  }

  public func load() -> Bool {
    lock.lock(); defer { lock.unlock() }
    return granted
  }

  public func save(_ granted: Bool) {
    lock.lock(); defer { lock.unlock() }
    self.granted = granted
  }
}

/// Reads the store on every check, so the uploader never acts on a stale answer.
struct StoredCoverageConsent: CoverageConsentProvider {
  let store: any CoverageConsentStore
  func isGranted() async -> Bool {
    store.load()
  }
}

// MARK: Credentials

/// The native credential is minted under a public contract that does not exist yet, so there is none to give.
/// With this provider the controller never uploads and its status says there is no credential.
public struct UnavailableCoverageCredentialProvider: CoverageCredentialProvider {
  public init() {}
  public func credential(for endpoint: URL) async -> String? {
    nil
  }
}

// MARK: Scheduling

/// A pending timed flush. Cancelling it means its action never runs.
public protocol CoverageScheduledFlush: Sendable {
  func cancel()
}

/// Runs an action once after a delay. Injected so tests drive time themselves.
public protocol CoverageFlushScheduler: Sendable {
  func schedule(after seconds: Int, _ action: @escaping @Sendable () async -> Void) -> any CoverageScheduledFlush
}

/// A `Task` that sleeps, then runs the action unless cancelled.
public struct TaskCoverageFlushScheduler: CoverageFlushScheduler {
  public init() {}

  public func schedule(after seconds: Int, _ action: @escaping @Sendable () async -> Void) -> any CoverageScheduledFlush {
    let task = Task {
      if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
      guard !Task.isCancelled else { return }
      await action()
    }
    return TaskFlush(task: task)
  }

  struct TaskFlush: CoverageScheduledFlush {
    let task: Task<Void, Never>
    func cancel() {
      task.cancel()
    }
  }
}

// MARK: Status

public struct CoverageUploadStatus: Sendable, Equatable {
  /// The user's consent as stored.
  public var consent: Bool
  /// Records waiting in the outbox.
  public var queued: Int
  /// The outcome of the last flush attempt, nil before the first one.
  public var lastResult: CoverageFlushResult?
  /// A configuration fault halts every upload until the endpoints change.
  public var fault: CoverageConfigurationFault?
  /// When a timed flush is due (Unix seconds on the controller's clock), nil when none is pending.
  public var nextFlushAt: Int?

  /// The last attempt made no request because no credential was available.
  public var noCredential: Bool {
    lastResult == .blocked(.noCredential)
  }
}

// MARK: Controller

/// Owns consent, the uploader and its flush timer. Every network request goes through the uploader, which checks
/// consent from the store before each one.
public actor CoverageUploadController {
  /// The most requests one `flushNow` makes while each one leaves more to send.
  public static let maxRequestsPerFlush = 50

  private let consentStore: any CoverageConsentStore
  private let outbox: CoverageOutbox
  private let uploader: CoverageUploader
  private let clock: any CoverageClock
  private let scheduler: any CoverageFlushScheduler
  private var pending: (any CoverageScheduledFlush)?
  private var pendingAt: Int?
  private var timerGeneration = 0
  private var lastResult: CoverageFlushResult?

  /// - Parameters:
  ///   - outbox: open it with the key store, so that withdrawing consent deletes the sealing key too.
  ///   - credentials: `UnavailableCoverageCredentialProvider` until native credential minting exists.
  public init(
    outbox: CoverageOutbox, transport: any CoverageTransport, credentials: any CoverageCredentialProvider = UnavailableCoverageCredentialProvider(),
    consentStore: any CoverageConsentStore, configuration: CoverageUploaderConfiguration, clock: any CoverageClock = SystemCoverageClock(),
    random: any CoverageRandom = SystemCoverageRandom(), scheduler: any CoverageFlushScheduler = TaskCoverageFlushScheduler()
  ) {
    self.consentStore = consentStore
    self.outbox = outbox
    self.clock = clock
    self.scheduler = scheduler
    uploader = CoverageUploader(
      outbox: outbox, transport: transport, credentials: credentials, consent: StoredCoverageConsent(store: consentStore), clock: clock,
      random: random, configuration: configuration
    )
  }

  // MARK: Consent

  public var consent: Bool {
    consentStore.load()
  }

  /// Records the user's consent. Does not flush by itself.
  public func grantConsent() async {
    consentStore.save(true)
    await uploader.grantConsent()
  }

  /// Records the withdrawal first, stops the timer, then purges the outbox and deletes the sealing key.
  /// Consent stays off even when the purge throws.
  public func withdrawConsent() async throws {
    consentStore.save(false)
    cancelTimer()
    lastResult = .blocked(.noConsent)
    try await uploader.withdrawConsent()
  }

  // MARK: Records and configuration

  /// Queues an observation made by a producer. Without consent nothing is stored.
  public func record(_ observation: CoverageObservation) async throws -> CoverageRecordResult {
    try await uploader.record(observation)
  }

  /// Replaces the endpoints; a changed list clears a configuration fault.
  public func updateEndpoints(_ endpoints: [URL]) async {
    await uploader.updateEndpoints(endpoints)
  }

  // MARK: Flushing

  /// Sends what is queued now, one batch after another, and arms the timer when an upload must wait.
  /// Without consent, a credential or a valid configuration it makes no request.
  @discardableResult
  public func flushNow() async throws -> CoverageFlushResult {
    cancelTimer()
    var result = CoverageFlushResult.idle
    for _ in 0..<Self.maxRequestsPerFlush {
      result = try await uploader.flush()
      lastResult = result
      if !Self.moreToSend(result) { break }
    }
    switch result {
    case let .retryScheduled(at, _): arm(at: at)
    case let .blocked(.backingOff(until)): arm(at: until)
    // The cap was reached with more to send: carry on a second later.
    case _ where Self.moreToSend(result): arm(at: clock.now() + 1)
    default: break
    }
    return result
  }

  public func status() async -> CoverageUploadStatus {
    await CoverageUploadStatus(
      consent: consentStore.load(), queued: outbox.count, lastResult: lastResult, fault: uploader.configurationFault, nextFlushAt: pendingAt
    )
  }

  static func moreToSend(_ result: CoverageFlushResult) -> Bool {
    switch result {
    case let .delivered(_, _, _, remaining): remaining > 0
    case .batchShrunk: true
    default: false
    }
  }

  private func arm(at: Int) {
    cancelTimer()
    let generation = timerGeneration
    pendingAt = at
    pending = scheduler.schedule(after: max(0, at - clock.now())) { [weak self] in
      await self?.timerFired(generation)
    }
  }

  private func timerFired(_ generation: Int) async {
    guard generation == timerGeneration else { return }
    pending = nil
    pendingAt = nil
    // A failure here is visible in the status of the next attempt; the outbox keeps the records.
    _ = try? await flushNow()
  }

  private func cancelTimer() {
    timerGeneration += 1
    pending?.cancel()
    pending = nil
    pendingAt = nil
  }
}
