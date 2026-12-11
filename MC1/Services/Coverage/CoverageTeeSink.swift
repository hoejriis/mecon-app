import Foundation
import MC1Services
import MECONReaderAPI

/// What the coverage side did with the receptions it was offered.
struct CoverageIntakeCounts: Sendable, Equatable {
  var skips = CoverageRxSkipCounts()
  /// Observations placed in the outbox.
  var queued = 0
  /// Observations the outbox refused or could not store.
  var failed = 0
}

/// Counts what the coverage sink has done since the app started or the last reset.
actor CoverageIntakeLedger {
  private(set) var counts = CoverageIntakeCounts()

  func recordSkip(_ reason: CoverageRxSkip) {
    counts.skips.record(reason)
  }

  func recordQueued() {
    counts.queued += 1
  }

  func recordFailure() {
    counts.failed += 1
  }

  func reset() {
    counts = CoverageIntakeCounts()
  }
}

/// A `ReceptionSink` that hands every batch, unchanged, to the sink that was already there, and then offers the
/// batch to the coverage outbox when Passive mode is on.
///
/// The coverage side cannot affect the original: the batch is forwarded first and a failure there is rethrown
/// before coverage sees the batch, so a record the capture delivers again is not queued twice. Nothing the
/// coverage side throws escapes; it is counted.
struct CoverageTeeSink: ReceptionSink {
  let forward: any ReceptionSink
  /// True while Passive mode is on with its consent and location allowed. Checked once per batch.
  let isActive: @Sendable () -> Bool
  let fixes: CoverageFixStore
  let ledger: CoverageIntakeLedger
  /// Places one observation in the outbox.
  let enqueue: @Sendable (CoverageObservation) async throws -> CoverageRecordResult
  /// Called once after a batch put at least one observation in the outbox.
  let didQueue: @Sendable () -> Void
  let random: any CoverageRandom

  init(
    forward: any ReceptionSink, isActive: @escaping @Sendable () -> Bool, fixes: CoverageFixStore, ledger: CoverageIntakeLedger,
    enqueue: @escaping @Sendable (CoverageObservation) async throws -> CoverageRecordResult,
    didQueue: @escaping @Sendable () -> Void = {}, random: any CoverageRandom = SystemCoverageRandom()
  ) {
    self.forward = forward
    self.isActive = isActive
    self.fixes = fixes
    self.ledger = ledger
    self.enqueue = enqueue
    self.didQueue = didQueue
    self.random = random
  }

  func deliver(_ batch: [CapturedReception]) async throws {
    try await forward.deliver(batch)
    guard isActive() else { return }
    var queuedAny = false
    for record in batch {
      guard isActive() else { break }
      let reception = CoverageReceptionAdapter.reception(from: record)
      switch CoverageRxBuilder.build(reception: reception, fix: fixes.closestFix(to: record.receivedAtMs), random: random) {
      case let .skipped(reason):
        await ledger.recordSkip(reason)
      case let .item(item):
        do {
          switch try await enqueue(item) {
          case .queued, .alreadyQueued:
            queuedAny = true
            await ledger.recordQueued()
          case .notConsented:
            // Consent was withdrawn while the batch was being worked: nothing more is built.
            if queuedAny { didQueue() }
            return
          case .tooLarge, .invalid:
            await ledger.recordFailure()
          }
        } catch {
          await ledger.recordFailure()
        }
      }
    }
    if queuedAny { didQueue() }
  }
}
