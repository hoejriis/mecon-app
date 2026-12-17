import Foundation
import MECONReaderAPI
import Observation

/// The Active coverage test: one tap runs one discovery request and records what answered. Never automatic, never repeating,
/// and at most one test per `minInterval`.
@Observable
@MainActor
final class CoverageActiveTest {
  /// What must be in place before a test can start.
  enum Requirement: Sendable, Equatable, CaseIterable {
    case consent, companion, location
  }

  enum Outcome: Sendable, Equatable {
    /// Repeaters or rooms answered; `queued` of the items were stored in the outbox.
    case heard(nodes: Int, queued: Int)
    /// Nothing eligible answered; one `none_heard` item was stored.
    case noneHeard
    case skipped(CoverageDiscSkip)
    /// The items could not be stored.
    case notStored
    /// The request could not be sent.
    case failed
  }

  enum State: Sendable, Equatable {
    case idle
    case running
    case finished(Outcome)
  }

  struct Dependencies {
    var hasConsent: @MainActor () -> Bool = { false }
    var hasCompanion: @MainActor () -> Bool = { false }
    var locationAuthorized: @MainActor () -> Bool = { false }
    /// Location was never asked for (not denied): a tap on the button asks instead of starting a test.
    var locationNeedsRequest: @MainActor () -> Bool = { false }
    /// Asks for When In Use access.
    var requestLocation: @MainActor () -> Void = {}
    /// A fix taken now, or nil.
    var fix: @MainActor () async -> CoverageFix? = { nil }
    /// Sends one discovery request and collects the answers for the window.
    var discover: @MainActor () async throws -> CoverageDiscoveryResult = { throw CancellationError() }
    /// Stores the items in the outbox and returns how many were queued.
    var enqueue: @MainActor ([CoverageObservation]) async -> Int = { _ in 0 }
    var now: @MainActor () -> Date = { Date() }
  }

  /// The least time between two tests.
  static let minInterval: TimeInterval = 60

  private(set) var state: State = .idle
  private(set) var lastStartedAt: Date?
  @ObservationIgnored var dependencies: Dependencies

  init(dependencies: Dependencies = Dependencies()) {
    self.dependencies = dependencies
  }

  /// What is missing, in the order the page lists it. Empty when a test may run, apart from the time limit.
  func missingRequirements() -> [Requirement] {
    var missing: [Requirement] = []
    if !dependencies.hasConsent() { missing.append(.consent) }
    if !dependencies.hasCompanion() { missing.append(.companion) }
    // Not yet asked is not a missing requirement: the request is made on start. Only a real denial blocks.
    if !dependencies.locationAuthorized(), !dependencies.locationNeedsRequest() { missing.append(.location) }
    return missing
  }

  /// Whole seconds until the next test may start; 0 when it may.
  func secondsUntilNextTest(at date: Date? = nil) -> Int {
    guard let lastStartedAt else { return 0 }
    let elapsed = (date ?? dependencies.now()).timeIntervalSince(lastStartedAt)
    let remaining = Self.minInterval - elapsed
    return remaining > 0 ? Int(remaining.rounded(.up)) : 0
  }

  var isRunning: Bool {
    state == .running
  }

  func canStart(at date: Date? = nil) -> Bool {
    !isRunning && missingRequirements().isEmpty && secondsUntilNextTest(at: date) == 0
  }

  /// Runs one test when `canStart`; otherwise does nothing. The limit counts from the start, whatever the outcome.
  func start() async {
    guard canStart() else { return }
    if !dependencies.locationAuthorized(), dependencies.locationNeedsRequest() {
      dependencies.requestLocation()
      return
    }
    lastStartedAt = dependencies.now()
    state = .running
    state = await .finished(run())
  }

  func clearResult() {
    if case .finished = state { state = .idle }
  }

  private func run() async -> Outcome {
    // The position first: with none, no request is sent and no airtime is spent.
    guard let fix = await dependencies.fix() else { return .skipped(.noFix) }
    let result: CoverageDiscoveryResult
    do {
      result = try await dependencies.discover()
    } catch {
      return .failed
    }
    switch CoverageDiscBuilder.build(result: result, fix: fix) {
    case let .skipped(reason):
      return .skipped(reason)
    case let .items(items, _):
      let queued = await dependencies.enqueue(items)
      guard queued > 0 else { return .notStored }
      let nodes = items.filter { $0.node != nil }.count
      return nodes == 0 ? .noneHeard : .heard(nodes: nodes, queued: queued)
    }
  }
}
