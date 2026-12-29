import Foundation
import MC1Services
import os

/// Stores the MECON log lines in the debug log, whether or not "Collect Debug Logs" is on.
///
/// Upstream's `DebugLogBuffer` drops every line while that switch is off, and its lines may carry
/// content, so the switch is left to them. MECON lines carry none (see `MeconLog`) and are saved
/// here, straight to the same store, so the export has them without the user doing anything.
/// The store keeps upstream's bounds (`DebugLogRetention`), which this prunes to by itself
/// because the buffer does not prune while the switch is off. "Disable Collection" and "Clear
/// Debug Logs" delete the stored lines, MECON ones included; later lines are stored again.
final class MeconLogSink: Sendable {
  static let shared = MeconLogSink()
  /// Lines held while there is no store yet, or a save is running; the oldest are dropped.
  static let maxPending = 500

  private struct State {
    var store: (any DebugLogPersisting)?
    var pending: [DebugLogEntryDTO] = []
    var drain: Task<Void, Never>?
    var lastPrune = Date.distantPast
    /// Lines lost since the last successful save, by a failed save or a full queue.
    var dropped = 0
  }

  private static let logger = Logger(subsystem: "com.mc1", category: "MeconLogSink")
  private let state = OSAllocatedUnfairLock(initialState: State())

  init(store: (any DebugLogPersisting)? = nil) {
    state.withLock { $0.store = store }
  }

  /// Where lines go from now on; those held so far are saved there.
  func attach(_ store: any DebugLogPersisting) {
    state.withLock {
      $0.store = store
      startDraining(&$0)
    }
  }

  func isAttached(to store: PersistenceStore) -> Bool {
    state.withLock { ($0.store as? PersistenceStore) === store }
  }

  func record(_ entry: DebugLogEntryDTO) {
    state.withLock {
      $0.pending.append(entry)
      let excess = $0.pending.count - Self.maxPending
      if excess > 0 {
        $0.pending.removeFirst(excess)
        $0.dropped += excess
      }
      startDraining(&$0)
    }
  }

  /// Returns once the lines recorded before this call are saved.
  func flush() async {
    await state.withLock { $0.drain }?.value
  }

  private func startDraining(_ state: inout State) {
    guard state.drain == nil, state.store != nil, !state.pending.isEmpty else { return }
    state.drain = Task(priority: .utility) { await self.drain() }
  }

  private func drain() async {
    while let next = nextBatch() {
      var batch = next.batch
      if next.dropped > 0 {
        batch.append(DebugLogEntryDTO(level: .warning, subsystem: "com.mc1", category: "MeconLogSink",
                                      message: "\(next.dropped) lines dropped"))
      }
      do {
        try await next.store.saveDebugLogEntries(batch)
      } catch {
        state.withLock { $0.dropped += next.dropped + next.batch.count }
        Self.logger.error("Failed to store log lines: \(error.localizedDescription)")
        continue
      }
      guard next.prune else { continue }
      do {
        try await next.store.pruneDebugLogEntries(
          olderThan: Date().addingTimeInterval(-DebugLogRetention.window),
          keepCount: DebugLogRetention.maxEntries
        )
      } catch {
        Self.logger.error("Failed to prune log lines: \(error.localizedDescription)")
      }
    }
  }

  private struct Batch {
    var store: any DebugLogPersisting
    var batch: [DebugLogEntryDTO]
    var dropped: Int
    var prune: Bool
  }

  /// Takes what is held; nil, ending the drain, when there is nothing.
  private func nextBatch() -> Batch? {
    state.withLock {
      guard let store = $0.store, !$0.pending.isEmpty else {
        $0.drain = nil
        return nil
      }
      let prune = Date().timeIntervalSince($0.lastPrune) >= DebugLogRetention.pruneInterval
      if prune { $0.lastPrune = Date() }
      let next = Batch(store: store, batch: $0.pending, dropped: $0.dropped, prune: prune)
      $0.pending = []
      $0.dropped = 0
      return next
    }
  }
}
