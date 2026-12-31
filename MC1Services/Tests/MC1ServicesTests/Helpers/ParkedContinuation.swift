import Synchronization

/// A live continuation for a phase of the state machine to own, and how it was resumed. The test does not block on it.
///
/// The test, the state machine and the waiting task run on different threads, so everything is behind one lock. A plain variable polled
/// until it was set freed the continuation twice under load and crashed the test process (Issue #214).
final class ParkedContinuation: Sendable {
  private struct State {
    var continuation: CheckedContinuation<Void, Error>?
    var outcome: Result<Void, Error>?
  }

  private let state = Mutex(State())

  private init() {}

  /// Returns once the continuation is there to be resumed.
  static func park() async -> ParkedContinuation {
    let parked = ParkedContinuation()
    await withCheckedContinuation { ready in
      Task {
        do {
          try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            parked.state.withLock { $0.continuation = continuation }
            ready.resume()
          }
          parked.state.withLock { $0.outcome = .success(()) }
        } catch {
          parked.state.withLock { $0.outcome = .failure(error) }
        }
      }
    }
    return parked
  }

  var continuation: CheckedContinuation<Void, Error>? {
    state.withLock { $0.continuation }
  }

  var outcome: Result<Void, Error>? {
    state.withLock { $0.outcome }
  }

  var isResumed: Bool {
    outcome != nil
  }

  /// Bounded, so a continuation nobody resumes fails the test that expects it instead of hanging the run.
  func waitUntilResumed(within timeout: Duration = .seconds(10)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !isResumed {
      if ContinuousClock.now > deadline { return isResumed }
      try? await Task.sleep(for: .milliseconds(2))
    }
    return true
  }
}
