import Foundation

// What may be written to a diagnostics log about the Reader API: types, HTTP statuses, error codes,
// request ids, durations and resource ids. Never a message, a body, a header, a cookie or a token.

/// The one filter for a value from outside that is about to be written to a log.
public enum LogIdentifier {
  /// From this length on a value is only kept when it is words or a prefixed UUID.
  private static let longest = 40
  /// From this length on (16 bytes in hex, 24 in base64url) a value is not kept when it looks random. An id with a prefix
  /// before its lower-case hex, as the Backend makes them, does not.
  private static let randomLooking = 32
  private static let uuid = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"

  /// Nil when `value` is not shaped like an identifier; "redacted" when it could be a secret
  /// (a push token in hex, a session or CSRF value), which have that shape too.
  public static func filter(_ value: String) -> String? {
    let allowed = value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    guard allowed, (1...64).contains(value.count) else { return nil }
    return looksSecret(value) ? "redacted" : value
  }

  private static func looksSecret(_ value: String) -> Bool {
    guard value.count >= randomLooking else { return false }
    if value.allSatisfy(\.isHexDigit) { return true }
    let mixed = value.contains(where: \.isUppercase) && value.contains(where: \.isLowercase) && value.contains(where: \.isNumber)
    guard mixed || value.count >= longest else { return false }
    let harmless = ["^([a-z]+[_-])*\(uuid)$", "^[a-z]+([_.-][a-z]+)*$"]
    return !harmless.contains { value.range(of: $0, options: .regularExpression) != nil }
  }
}

public extension ReaderAPIError {
  /// The kind of error, without any associated text.
  var kind: String {
    switch self {
    case .unauthenticated: "unauthenticated"
    case .forbidden: "forbidden"
    case .notFound: "not_found"
    case .gone: "gone"
    case .conflict: "conflict"
    case .invalidRequest: "invalid_request"
    case .overBudget: "over_budget"
    case .rateLimited: "rate_limited"
    case .server: "server"
    case .unexpectedStatus: "unexpected_status"
    case .decoding: "decoding"
    case .unsupportedOperation: "unsupported_operation"
    case .invalidArgument: "invalid_argument"
    case .timeout: "timeout"
    case .transport: "transport"
    case .insecureBaseURL: "insecure_base_url"
    case .limitExceeded: "limit_exceeded"
    }
  }

  /// The HTTP status the Backend answered with; nil when the error is not an HTTP answer.
  var httpStatus: Int? {
    switch self {
    case .unauthenticated: 401
    case .forbidden: 403
    case .notFound: 404
    case .gone: 410
    case .conflict: 409
    case .invalidRequest, .overBudget: 422
    case .rateLimited: 429
    case let .server(status, _), let .unexpectedStatus(status, _): status
    default: nil
    }
  }

  /// The contract's error body, when the answer carried one.
  var errorBody: APIErrorBody? {
    switch self {
    case let .unauthenticated(body), let .forbidden(body), let .notFound(body), let .gone(body), let .conflict(body),
         let .invalidRequest(body), let .overBudget(_, _, body), let .rateLimited(_, body), let .server(_, body),
         let .unexpectedStatus(_, body):
      body
    case .decoding, .unsupportedOperation, .invalidArgument, .timeout, .transport, .insecureBaseURL, .limitExceeded:
      nil
    }
  }

  /// The body's code and request id, kept only when shaped like identifiers: the Backend's strings are not trusted.
  var safeCode: String? {
    errorBody.flatMap { LogIdentifier.filter($0.code) }
  }

  var safeRequestID: String? {
    errorBody.flatMap { LogIdentifier.filter($0.requestID) }
  }

  /// `kind=… status=… code=… request_id=…`; a missing part is `none`. A transport error adds the system's number.
  var logDescription: String {
    var text = "kind=\(kind) status=\(httpStatus.map(String.init) ?? "none") code=\(safeCode ?? "none") "
      + "request_id=\(safeRequestID ?? "none")"
    if case let .transport(detail) = self, let number = Int(detail.prefix(while: { $0 != ":" })) {
      text += " urlerror=\(number)"
    }
    if case let .limitExceeded(limit) = self { text += " limit=\(limit.rawValue)" }
    return text
  }
}

extension ReaderAPIError: CustomNSError {
  public static var errorDomain: String {
    "MECONReaderAPI.ReaderAPIError"
  }

  /// The HTTP status, or 0 for an error that is not an HTTP answer.
  public var errorCode: Int {
    httpStatus ?? 0
  }

  /// No description here: what the user reads is the app's (`LocalizedError`).
  public var errorUserInfo: [String: Any] {
    var info: [String: Any] = [:]
    if let safeCode { info["code"] = safeCode }
    if let safeRequestID { info["request_id"] = safeRequestID }
    return info
  }
}

/// One request/response exchange, reduced to what may be logged.
public struct ReaderAPIExchange: Sendable {
  public var method: HTTPMethod
  /// The template of the path below the API root (`ReaderAPIExchangeLog.template(of:)`): no id, no query.
  public var path: String
  /// Nil when no HTTP answer arrived.
  public var status: Int?
  public var duration: Duration
  /// Nil on success. Also nil for a cancelled request, which has `cancelled` set.
  public var error: ReaderAPIError?
  public var cancelled: Bool
  /// The `X-Request-Id` this request carried; empty when the value was made without one.
  public var requestID: String

  public init(
    method: HTTPMethod, path: String, status: Int?, duration: Duration,
    error: ReaderAPIError?, cancelled: Bool, requestID: String = ""
  ) {
    self.method = method
    self.path = path
    self.status = status
    self.duration = duration
    self.error = error
    self.cancelled = cancelled
    self.requestID = requestID
  }
}

/// The header that names one request, a fresh random value on each.
enum RequestID {
  static let header = "X-Request-Id"

  static func make() -> String {
    UUID().uuidString.lowercased()
  }
}

/// One step of a synchronization, reduced to what may be logged: a fixed name, a duration,
/// a number of items and how it ended.
public struct ReaderAPIPhase: Sendable {
  public enum Name: String, Sendable, CaseIterable {
    case session, devices, identities, conversations, contacts, channels, confirm
    /// The latest page of one conversation's messages.
    case history
    /// The session read that checks the account after a history read, or after the rest of the contacts.
    case historyConfirm = "history_confirm"
    case contactsConfirm = "contacts_confirm"
    /// What an event announced, read again: one conversation with its new messages, or the devices.
    case conversationRefresh = "conversation_refresh"
    case devicesRefresh = "devices_refresh"
    /// The event stream: ends when it connects, and again when a connected stream is lost or closed.
    case stream
  }

  public enum Outcome: Sendable, Equatable {
    case succeeded
    case cancelled
    /// Nil for an error that is not the client's.
    case failed(ReaderAPIError?)
  }

  public var name: Name
  public var duration: Duration
  /// Items read; nil where the step reads no list.
  public var count: Int?
  public var outcome: Outcome

  public init(name: Name, duration: Duration, count: Int? = nil, outcome: Outcome = .succeeded) {
    self.name = name
    self.duration = duration
    self.count = count
    self.outcome = outcome
  }
}

/// The process-wide observer of synchronization steps.
public enum ReaderAPIPhaseLog {
  private final class Box: @unchecked Sendable {
    let lock = NSLock()
    var observer: (@Sendable (ReaderAPIPhase) -> Void)?
  }

  private static let box = Box()

  public static var observer: (@Sendable (ReaderAPIPhase) -> Void)? {
    get { box.lock.lock(); defer { box.lock.unlock() }; return box.observer }
    set { box.lock.lock(); defer { box.lock.unlock() }; box.observer = newValue }
  }

  static func report(
    _ name: ReaderAPIPhase.Name, since start: ContinuousClock.Instant, count: Int? = nil,
    outcome: ReaderAPIPhase.Outcome = .succeeded
  ) {
    observer?(ReaderAPIPhase(name: name, duration: ContinuousClock.now - start, count: count, outcome: outcome))
  }

  /// Runs one step and reports how long it took and how it ended.
  static func measure<T>(
    _ name: ReaderAPIPhase.Name, isolation: isolated (any Actor)? = #isolation,
    count: (T) -> Int? = { _ in nil }, _ body: () async throws -> T
  ) async throws -> T {
    let start = ContinuousClock.now
    do {
      let value = try await body()
      report(name, since: start, count: count(value))
      return value
    } catch is CancellationError {
      report(name, since: start, outcome: .cancelled)
      throw CancellationError()
    } catch {
      report(name, since: start, outcome: .failed(error as? ReaderAPIError))
      throw error
    }
  }
}

/// A request the discovery transport refused to send because its path is not one of `RouteGuard`'s, reduced to what may be logged.
public struct ReaderAPIRouteRefusal: Sendable, Equatable {
  public let reason: RouteRefusal
  /// The path without its query. The path is not one the client knows, so a segment may be anything, a token included: one that is
  /// not shaped like an identifier is `unreadable`, one that could be a secret is `redacted` (`LogIdentifier.filter`).
  public let path: String

  /// - Parameter target: the path as it was to be requested, with its query if it has one.
  public init(reason: RouteRefusal, target: String) {
    self.reason = reason
    path = RouteGuard.path(ofTarget: target).split(separator: "/", omittingEmptySubsequences: false)
      .map { $0.isEmpty ? "" : LogIdentifier.filter(String($0)) ?? "unreadable" }.joined(separator: "/")
  }
}

/// The process-wide observer of the requests the discovery transport refused to send.
public enum ReaderAPIRouteRefusalLog {
  private final class Box: @unchecked Sendable {
    let lock = NSLock()
    var observer: (@Sendable (ReaderAPIRouteRefusal) -> Void)?
  }

  private static let box = Box()

  public static var observer: (@Sendable (ReaderAPIRouteRefusal) -> Void)? {
    get { box.lock.lock(); defer { box.lock.unlock() }; return box.observer }
    set { box.lock.lock(); defer { box.lock.unlock() }; box.observer = newValue }
  }
}

/// The process-wide observer of the client's exchanges. The package has no logger of its own.
public enum ReaderAPIExchangeLog {
  private final class Box: @unchecked Sendable {
    let lock = NSLock()
    var observer: (@Sendable (ReaderAPIExchange) -> Void)?
  }

  private static let box = Box()

  public static var observer: (@Sendable (ReaderAPIExchange) -> Void)? {
    get { box.lock.lock(); defer { box.lock.unlock() }; return box.observer }
    set { box.lock.lock(); defer { box.lock.unlock() }; box.observer = newValue }
  }

  /// The paths the client requests, `:id` standing for any one segment. Literal ones come first.
  private static let templates = [
    "health", "session", "logout", "login", "login/:id", "login/:id/confirm", "devices", "identities",
    "conversations", "conversations/:id", "conversations/:id/messages", "conversations/:id/read", "contacts",
    "contacts/:id", "channels", "channels/:id", "channels/:id/invites", "channel-catalogue", "send-options",
    "send-attempts", "send-attempts/:id", "local-send-reports", "device-writes/:id", "leases", "leases/keys",
    "push/native", "events", "coverage-sources", "coverage-sources/:id", "coverage-sources/:id/consent",
    "coverage-sources/:id/consent/withdraw", "coverage-sources/:id/credentials",
    "coverage-sources/:id/credentials/:id/revoke", "assignment-offers", "assignment-offers/:id/accept",
    "assignment-offers/:id/decline",
  ]

  /// The template `path` is an instance of, or "unmatched": a segment of an unknown path may
  /// be anything, a token included, so none of it is kept.
  public static func template(of path: String) -> String {
    let segments = path.split(separator: "/", omittingEmptySubsequences: false)
    return templates.first { template in
      let parts = template.split(separator: "/")
      return parts.count == segments.count && zip(parts, segments).allSatisfy { $0 == ":id" || $0 == $1 }
    } ?? "unmatched"
  }

  static func path(of url: URL, under base: URL) -> String {
    template(of: url.pathComponents.dropFirst(base.pathComponents.count).joined(separator: "/"))
  }
}
