import Foundation
import MECONReaderAPI
import os

/// The most recent Reader API requests and synchronization steps, held in memory for the diagnostics export.
/// An entry has no place for content: fixed names, path templates, numbers, the kind of an error and the
/// request id the app itself made. Never a URL, a query, a server's text, a name or a message.
final class MeconWorkLog: Sendable {
  struct Entry: Sendable, Equatable {
    enum Work: Sendable, Equatable {
      /// `path` is one of `ReaderAPIExchangeLog`'s templates.
      case request(method: HTTPMethod, path: String, status: Int?, requestID: String?)
      case phase(ReaderAPIPhase.Name, count: Int?)
    }

    var at: Date
    var work: Work
    var duration: Duration
    /// Nil on success; else `ReaderAPIError.kind`, "cancelled" or "error".
    var failure: String?

    var line: String {
      let stamp = at.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
      let ending = " duration_ms=\(MeconLog.milliseconds(duration))"
      return switch work {
      case let .request(method, path, status, requestID):
        "\(stamp) request \(method.rawValue) \(path) status=\(status.map(String.init) ?? "none")\(ending) "
          + "error=\(failure ?? "none") client_request_id=\(requestID ?? "none")"
      case let .phase(name, count):
        "\(stamp) phase \(name.rawValue) outcome=\(failure ?? "ok")\(ending) count=\(count.map(String.init) ?? "none")"
      }
    }
  }

  static let shared = MeconWorkLog()

  /// Where the observers write and the export reads; tests give their task its own.
  @TaskLocal static var current = MeconWorkLog.shared

  static let defaultCapacity = 500

  private let capacity: Int
  private let held = OSAllocatedUnfairLock(initialState: [Entry]())

  init(capacity: Int = MeconWorkLog.defaultCapacity) {
    self.capacity = max(capacity, 1)
  }

  /// Oldest first.
  var entries: [Entry] {
    held.withLock { $0 }
  }

  func add(_ exchange: ReaderAPIExchange, at: Date = .now) {
    // Both again, whatever made the value: an unknown path or an id that is none of ours is not kept.
    let path = ReaderAPIExchangeLog.template(of: exchange.path)
    let requestID = UUID(uuidString: exchange.requestID)?.uuidString.lowercased()
    append(Entry(
      at: at,
      work: .request(method: exchange.method, path: path, status: exchange.status, requestID: requestID),
      duration: exchange.duration,
      failure: exchange.cancelled ? "cancelled" : exchange.error?.kind
    ))
  }

  func add(_ phase: ReaderAPIPhase, at: Date = .now) {
    let failure: String? = switch phase.outcome {
    case .succeeded: nil
    case .cancelled: "cancelled"
    case let .failed(error): error?.kind ?? "error"
    }
    append(Entry(at: at, work: .phase(phase.name, count: phase.count), duration: phase.duration, failure: failure))
  }

  func clear() {
    held.withLock { $0.removeAll() }
  }

  private func append(_ entry: Entry) {
    let capacity = capacity
    held.withLock { entries in
      entries.append(entry)
      if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }
  }
}
