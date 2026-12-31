import Foundation
import MECONReaderClient

/// The contract's `Error` body.
public struct APIErrorBody: ReaderAPIAnswer, Sendable, Equatable {
  public var code: String
  public var message: String
  public var requestID: String
  public var retryable: Bool
  /// Only on a 422 `code_rejected` of the sign-in confirmation: how many codes are left (0...4).
  public var attemptsLeft: Int?

  public init(code: String, message: String, requestID: String, retryable: Bool, attemptsLeft: Int? = nil) {
    self.code = code
    self.message = message
    self.requestID = requestID
    self.retryable = retryable
    self.attemptsLeft = attemptsLeft
  }

  public init(_ answer: Components.Schemas._Error) {
    self.init(code: answer.code, message: answer.message, requestID: answer.requestId, retryable: answer.retryable, attemptsLeft: answer.attemptsLeft)
  }
}

public enum ReaderAPIError: Error, Sendable, Equatable {
  /// 401: the Backend established there is no valid session.
  case unauthenticated(APIErrorBody?)
  /// 403: not permitted, or a failed CSRF/Origin check (see `code`).
  case forbidden(APIErrorBody?)
  /// 404: not found or not visible, or an operation the Backend does not serve.
  case notFound(APIErrorBody?)
  /// 410: an event cursor expired or is outside retention.
  case gone(APIErrorBody?)
  /// 409: the `Idempotency-Key` was used for another request, or (code `path_conflict`) the
  /// attempt key already belongs to the other send path. Nothing was sent because of it.
  case conflict(APIErrorBody?)
  /// 422: the request failed validation on the server.
  case invalidRequest(APIErrorBody?)
  /// 422 `over_budget` on a send: the text does not fit, counted in UTF-8 bytes. Carries
  /// the budget and the bytes used when the Backend sent them. Nothing was sent.
  case overBudget(budget: SendBudget?, usedBytes: Int?, APIErrorBody?)
  /// 429, with the `Retry-After` seconds when present.
  case rateLimited(retryAfter: TimeInterval?, APIErrorBody?)
  /// 5xx. `body.retryable` says whether trying again can help.
  case server(status: Int, APIErrorBody?)
  case unexpectedStatus(Int, APIErrorBody?)
  /// The response did not satisfy the contract schema.
  case decoding(String)
  /// The Backend reported the capability as unavailable or forbidden; no request was made.
  case unsupportedOperation(String)
  /// A caller argument is outside the contract's bounds; no request was made.
  case invalidArgument(String)
  case timeout
  case transport(String)
  /// The base URL is not acceptable (not `https`, or plain `http` to a non-loopback host or
  /// without `allowInsecureLoopback`); no request was made.
  case insecureBaseURL(String)
  /// A response exceeded a configured size cap and was abandoned.
  case limitExceeded(ResponseLimit)

  /// Whether repeating the same request later can reasonably succeed.
  public var isRetryable: Bool {
    switch self {
    case .rateLimited, .timeout, .transport: true
    case let .server(_, body): body?.retryable ?? true
    default: false
    }
  }
}

/// Which size cap was exceeded.
public enum ResponseLimit: String, Sendable, Equatable {
  /// One line of an event stream.
  case line
  /// The `data` of one event.
  case eventData
  /// A JSON response body.
  case body
}

/// Upper bounds on untrusted input. Exceeding one ends the stream or request with
/// `ReaderAPIError.limitExceeded`; nothing is buffered past the cap.
public struct ResponseLimits: Sendable, Equatable {
  /// Longest single event-stream line, in bytes (excluding the line end).
  public var maxLineBytes: Int
  /// Largest `data` payload of one event, in bytes (lines joined by newline).
  public var maxEventDataBytes: Int
  /// Largest JSON response body, in bytes.
  public var maxBodyBytes: Int

  public init(maxLineBytes: Int = 64 * 1024, maxEventDataBytes: Int = 1024 * 1024, maxBodyBytes: Int = 8 * 1024 * 1024) {
    self.maxLineBytes = maxLineBytes
    self.maxEventDataBytes = maxEventDataBytes
    self.maxBodyBytes = maxBodyBytes
  }
}
