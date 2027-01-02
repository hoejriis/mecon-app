import Foundation
import MC1Services
import MECONReaderAPI
import os

/// The persistent log lines of the MECON Backend, its push and its coverage upload, which the diagnostics
/// export carries whether or not "Collect Debug Logs" is on (`MeconLogSink`). They hold states, ids, HTTP statuses, durations, request ids and error codes only:
/// never message text, names, email addresses, cookies, CSRF, session or push tokens (a push token at
/// most as its first 8 characters).
struct MeconLog: Sendable {
  let category: String
  private let logger: Logger

  private static let subsystem = "com.mc1"

  init(category: String) {
    self.category = category
    logger = Logger(subsystem: Self.subsystem, category: category)
  }

  static let backend = MeconLog(category: "MeconBackend")
  static let push = MeconLog(category: "NativePush")
  static let appDelegate = MeconLog(category: "PushAppDelegate")
  static let coverage = MeconLog(category: "MeconCoverage")

  /// Every line as `category: message`, for the tests of one task and the tasks it starts.
  @TaskLocal static var tap: (@Sendable (String) -> Void)?

  /// Where the lines are stored; tests give their task its own.
  @TaskLocal static var sink = MeconLogSink.shared

  func info(_ message: String) {
    logger.info("\(message)")
    store(.info, message)
  }

  func warning(_ message: String) {
    logger.warning("\(message)")
    store(.warning, message)
  }

  func error(_ message: String) {
    logger.error("\(message)")
    store(.error, message)
  }

  private func store(_ level: DebugLogLevel, _ message: String) {
    Self.tap?("\(category): \(message)")
    Self.sink.record(DebugLogEntryDTO(level: level, subsystem: Self.subsystem, category: category, message: message))
  }

  /// An id that came from outside, kept only when it is shaped like one.
  static func id(_ value: String?) -> String {
    guard let value else { return "none" }
    return MeconDiagnostics.identifier(value) ?? "unreadable"
  }

  /// An error without its text: a Reader API error's kind, status, code and request id, else its type and number.
  static func describe(_ error: any Error) -> String {
    if let error = error as? ReaderAPIError { return error.logDescription }
    let bridged = error as NSError
    return "type=\(String(reflecting: type(of: error))) domain=\(bridged.domain) number=\(bridged.code)"
  }

  static func milliseconds(_ duration: Duration) -> Int {
    let parts = duration.components
    return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
  }

  static func milliseconds(since start: ContinuousClock.Instant) -> Int {
    milliseconds(ContinuousClock.now - start)
  }

  /// Logs every Reader API exchange from now on, and keeps it and every synchronization step in
  /// `MeconWorkLog`; installing it again changes nothing.
  static func observeReaderAPI() {
    _ = observer
  }

  private static let observer: Void = {
    ReaderAPIExchangeLog.observer = {
      MeconWorkLog.current.add($0)
      MeconLog.record($0)
    }
    ReaderAPIPhaseLog.observer = { MeconWorkLog.current.add($0) }
    ReaderAPIRouteRefusalLog.observer = { MeconLog.record($0) }
  }()

  /// A request the discovery transport did not send: its path is not a route of the client. That is a fault in the client.
  static func record(_ refusal: ReaderAPIRouteRefusal) {
    backend.error("request not sent: reason=\(refusal.reason.rawValue) path=\(refusal.path)")
  }

  /// A request slower than this is logged even when it succeeded.
  static let slowRequest = Duration.seconds(2)

  /// Failures, slow requests and anything that may change state get a line; a quick successful or
  /// cancelled GET does not, or reads and polls would be most of the log.
  static func record(_ exchange: ReaderAPIExchange) {
    let failed = !exchange.cancelled && (exchange.error != nil || exchange.status == nil)
    guard failed || exchange.method != .get || exchange.duration > slowRequest else { return }
    let path = ReaderAPIExchangeLog.template(of: exchange.path)
    var line = "request \(exchange.method.rawValue) \(path) status=\(exchange.status.map(String.init) ?? "none") "
      + "duration_ms=\(milliseconds(exchange.duration))"
    if exchange.cancelled {
      backend.info(line + " cancelled")
    } else if let error = exchange.error {
      line += " \(error.logDescription)"
      backend.warning(line)
    } else {
      backend.info(line)
    }
  }
}
