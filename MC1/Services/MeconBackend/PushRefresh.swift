import Foundation
import MECONReaderAPI

/// What the refresh a push asked for came to.
enum PushRefreshOutcome: Equatable, Sendable {
  case refreshed, nothing, failed

  var logName: String {
    switch self {
    case .refreshed: "refreshed"
    case .nothing: "nothing"
    case .failed: "failed"
    }
  }

  /// Runs `work`, cancelling it and answering `failed` once `limit` passes, so the system
  /// hears back within its background budget even if `work` does not stop at once.
  @MainActor
  static func bounded(
    _ limit: Duration, _ work: @escaping @MainActor () async -> PushRefreshOutcome
  ) async -> PushRefreshOutcome {
    let (outcomes, continuation) = AsyncStream.makeStream(of: PushRefreshOutcome.self)
    let task = Task {
      await continuation.yield(work())
      continuation.finish()
    }
    let timer = Task {
      try? await Task.sleep(for: limit)
      guard !Task.isCancelled else { return }
      task.cancel()
      continuation.yield(.failed)
      continuation.finish()
    }
    defer { timer.cancel() }
    for await outcome in outcomes {
      return outcome
    }
    return .failed
  }
}
