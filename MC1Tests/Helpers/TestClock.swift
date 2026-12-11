import Foundation

/// A deterministic `Clock` for tests. Virtual time advances only through
/// `advance(by:)`; `sleep(until:)` suspends until virtual time reaches the
/// deadline (or returns immediately if the deadline has already passed).
///
/// Cancel matches `ContinuousClock`: `sleep` throws `CancellationError`.
///
/// `sleeperCount` lets a test confirm the code under test has actually parked
/// on this clock before advancing, so the two never race. If production stops
/// using the injected clock, `sleeperCount` stays zero and the waiting test
/// fails instead of silently passing on wall-clock timing.
final class TestClock: Clock, @unchecked Sendable {
  struct Instant: InstantProtocol {
    var offset: Duration

    func advanced(by duration: Duration) -> Instant {
      Instant(offset: offset + duration)
    }

    func duration(to other: Instant) -> Duration {
      other.offset - offset
    }

    static func < (lhs: Instant, rhs: Instant) -> Bool {
      lhs.offset < rhs.offset
    }
  }

  var minimumResolution: Duration {
    .zero
  }

  private let lock = NSLock()
  private var _now = Instant(offset: .zero)
  private var sleepers: [Sleeper] = []
  private var _parkCount = 0

  private struct Sleeper {
    let id: UUID
    let deadline: Instant
    let continuation: CheckedContinuation<Void, any Error>
  }

  var now: Instant {
    lock.lock()
    defer { lock.unlock() }
    return _now
  }

  /// Number of tasks currently parked in `sleep`.
  var sleeperCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return sleepers.count
  }

  /// How many sleeps have parked so far. A helper that decides from other state
  /// reads this first, then advances with `advanceToNextSleep(ifParkCountIs:)`,
  /// so a sleeper that parked after the decision's inputs were read is never fired.
  var parkCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return _parkCount
  }

  /// Time until the earliest parked deadline. `nil` when nobody is parked.
  var nextSleepDuration: Duration? {
    lock.lock()
    defer { lock.unlock() }
    guard let deadline = sleepers.map(\.deadline).min() else { return nil }
    return _now.duration(to: deadline)
  }

  func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        lock.lock()
        if Task.isCancelled {
          lock.unlock()
          continuation.resume(throwing: CancellationError())
          return
        }
        if deadline <= _now {
          lock.unlock()
          continuation.resume()
          return
        }
        sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
        _parkCount += 1
        lock.unlock()
      }
    } onCancel: {
      lock.lock()
      guard let index = sleepers.firstIndex(where: { $0.id == id }) else {
        lock.unlock()
        return
      }
      let sleeper = sleepers.remove(at: index)
      lock.unlock()
      sleeper.continuation.resume(throwing: CancellationError())
    }
  }

  /// Moves virtual time to the earliest parked deadline and resumes those sleepers.
  func advanceToNextSleep() {
    advanceToNextSleep(ifParkCountIs: nil)
  }

  /// Like `advanceToNextSleep()`, but only when no sleep has parked since `parkCount`
  /// read `expected`. Returns whether it advanced.
  @discardableResult
  func advanceToNextSleep(ifParkCountIs expected: Int?) -> Bool {
    lock.lock()
    if let expected, expected != _parkCount {
      lock.unlock()
      return false
    }
    guard let next = sleepers.map(\.deadline).min() else {
      lock.unlock()
      return false
    }
    _now = next
    let due = sleepers.filter { $0.deadline <= _now }
    sleepers.removeAll { $0.deadline <= _now }
    lock.unlock()
    for sleeper in due {
      sleeper.continuation.resume()
    }
    return true
  }

  /// Advances virtual time, resuming every sleeper whose deadline has passed.
  func advance(by duration: Duration = .zero) {
    lock.lock()
    _now = _now.advanced(by: duration)
    let due = sleepers.filter { $0.deadline <= _now }
    sleepers.removeAll { $0.deadline <= _now }
    lock.unlock()
    for sleeper in due {
      sleeper.continuation.resume()
    }
  }
}
