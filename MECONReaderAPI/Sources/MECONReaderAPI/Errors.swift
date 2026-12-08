import Foundation

/// The contract's `Error` body.
public struct APIErrorBody: Codable, Sendable, Equatable {
    public var code: String
    public var message: String
    public var requestID: String
    public var retryable: Bool

    public init(code: String, message: String, requestID: String, retryable: Bool) {
        self.code = code
        self.message = message
        self.requestID = requestID
        self.retryable = retryable
    }

    enum CodingKeys: String, CodingKey {
        case code, message
        case requestID = "request_id"
        case retryable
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
    /// 422: the request failed validation on the server.
    case invalidRequest(APIErrorBody?)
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

    /// Whether repeating the same request later can reasonably succeed.
    public var isRetryable: Bool {
        switch self {
        case .rateLimited, .timeout, .transport: true
        case .server(_, let body): body?.retryable ?? true
        default: false
        }
    }
}
