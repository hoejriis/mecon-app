import Foundation
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Builds typed requests for the pinned contract. Pure and `Sendable`.
struct RequestBuilder: Sendable {
  var baseURL: URL
  /// Value of the `Origin` header sent with state-changing requests.
  var origin: String
  var timeout: Duration

  static let jsonHeaders = ["Accept": "application/json"]

  private static let unreserved = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  )

  static func encode(_ text: String) -> String {
    text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? text
  }

  func url(segments: [String], query: [(String, String)] = []) throws -> URL {
    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
      throw ReaderAPIError.invalidArgument("base URL is not valid")
    }
    var path = components.percentEncodedPath
    while path.hasSuffix("/") {
      path.removeLast()
    }
    components.percentEncodedPath = path + "/" + segments.map(Self.encode).joined(separator: "/")
    if !query.isEmpty {
      components.percentEncodedQuery = query
        .map { "\(Self.encode($0.0))=\(Self.encode($0.1))" }.joined(separator: "&")
    }
    guard let url = components.url else { throw ReaderAPIError.invalidArgument("could not build URL") }
    return url
  }

  func get(_ segments: [String], query: [(String, String)] = []) throws -> HTTPRequest {
    try HTTPRequest(method: .get, url: url(segments: segments, query: query),
                    headers: Self.jsonHeaders, timeout: timeout)
  }

  /// A pre-session request (`POST /login`): no session exists yet, so it carries no
  /// CSRF token; the Backend checks `Origin` against its allowlist instead.
  func postPreSession(_ segments: [String], body: Data) throws -> HTTPRequest {
    var headers = Self.jsonHeaders
    headers["Origin"] = origin
    headers["Content-Type"] = "application/json"
    return try HTTPRequest(method: .post, url: url(segments: segments), headers: headers,
                           body: body, timeout: timeout)
  }

  /// A state-changing request: carries `X-CSRF-Token` and `Origin`, as the contract requires.
  func post(_ segments: [String], csrfToken: String, body: Data? = nil,
            extraHeaders: [String: String] = [:]) throws -> HTTPRequest {
    try change(.post, segments, csrfToken: csrfToken, body: body, extraHeaders: extraHeaders)
  }

  /// A state-changing request with any method (`PATCH`, `DELETE`), with an optional query.
  func change(_ method: HTTPMethod, _ segments: [String], query: [(String, String)] = [],
              csrfToken: String, body: Data? = nil,
              extraHeaders: [String: String] = [:]) throws -> HTTPRequest {
    var headers = Self.jsonHeaders.merging(extraHeaders) { _, extra in extra }
    headers["X-CSRF-Token"] = csrfToken
    headers["Origin"] = origin
    if body != nil { headers["Content-Type"] = "application/json" }
    return try HTTPRequest(method: method, url: url(segments: segments, query: query), headers: headers,
                           body: body, timeout: timeout)
  }

  func events(lastEventID: String?, connectTimeout: Duration) throws -> HTTPRequest {
    var headers = ["Accept": "text/event-stream", "Cache-Control": "no-cache"]
    // The header wins over the `cursor` query parameter when both are sent; send one.
    if let lastEventID { headers["Last-Event-ID"] = lastEventID }
    return try HTTPRequest(method: .get, url: url(segments: ["events"]), headers: headers,
                           timeout: connectTimeout)
  }

  static func pageQuery(cursor: String?, limit: Int?) throws -> [(String, String)] {
    var query = [(String, String)]()
    if let cursor {
      guard cursor.count <= 512 else { throw ReaderAPIError.invalidArgument("cursor longer than 512") }
      query.append(("cursor", cursor))
    }
    if let limit {
      guard (1...200).contains(limit) else { throw ReaderAPIError.invalidArgument("limit must be 1...200") }
      query.append(("limit", String(limit)))
    }
    return query
  }
}

/// Maps whatever a transport throws to the typed error (cancellation stays cancellation).
func mapTransportError(_ error: Error) -> Error {
  if error is CancellationError || error is ReaderAPIError { return error }
  if let urlError = error as? URLError {
    switch urlError.code {
    case .cancelled: return CancellationError()
    case .timedOut: return ReaderAPIError.timeout
    default: return ReaderAPIError.transport("\(urlError.code.rawValue): \(urlError.localizedDescription)")
    }
  }
  return ReaderAPIError.transport(String(describing: error))
}

func apiError(for response: HTTPResponse) -> ReaderAPIError {
  apiError(status: response.status, headers: response.headers, body: response.body)
}

func apiError(status: Int, headers: [String: String], body: Data) -> ReaderAPIError {
  let parsed = try? JSONDecoder().decode(APIErrorBody.self, from: body)
  switch status {
  case 401: return .unauthenticated(parsed)
  case 403: return .forbidden(parsed)
  case 404: return .notFound(parsed)
  case 409: return .conflict(parsed)
  case 410: return .gone(parsed)
  case 422:
    if parsed?.code == "over_budget" {
      let detail = try? JSONDecoder().decode(SendRefusalDetail.self, from: body)
      return .overBudget(budget: detail?.budget, usedBytes: detail?.usedBytes, parsed)
    }
    return .invalidRequest(parsed)
  case 429:
    // The contract declares an integer number of seconds.
    let seconds = headers["retry-after"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    return .rateLimited(retryAfter: seconds.map(TimeInterval.init), parsed)
  case 500...599: return .server(status: status, parsed)
  default: return .unexpectedStatus(status, parsed)
  }
}

private enum Race<V: Sendable>: Sendable { case value(V), timedOut }

func withTimeout<T: Sendable>(
  _ duration: Duration, sleeper: any Sleeper,
  _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
  try await withThrowingTaskGroup(of: Race<T>.self) { group in
    group.addTask { try await .value(operation()) }
    group.addTask { try await sleeper.sleep(for: duration); return .timedOut }
    defer { group.cancelAll() }
    guard let first = try await group.next() else { throw ReaderAPIError.timeout }
    switch first {
    case let .value(value): return value
    case .timedOut: throw ReaderAPIError.timeout
    }
  }
}
