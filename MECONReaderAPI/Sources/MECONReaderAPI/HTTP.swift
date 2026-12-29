import Foundation
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public enum HTTPMethod: String, Sendable {
  case get = "GET"
  case post = "POST"
  case put = "PUT"
  case patch = "PATCH"
  case delete = "DELETE"
}

/// A fully built request. Header names are compared case-insensitively by
/// `header(_:)`; the stored dictionary keeps the casing it was given.
public struct HTTPRequest: Sendable, Equatable {
  public var method: HTTPMethod
  public var url: URL
  public var headers: [String: String]
  public var body: Data?
  /// Upper bound for the whole exchange (for a stream: until the response head).
  public var timeout: Duration
  /// Largest response body the transport may read; it must abandon the exchange with
  /// `ReaderAPIError.limitExceeded(.body)` rather than buffer more. `nil` means no cap.
  public var maxResponseBytes: Int?

  public init(
    method: HTTPMethod, url: URL, headers: [String: String] = [:],
    body: Data? = nil, timeout: Duration = .seconds(30), maxResponseBytes: Int? = nil
  ) {
    self.method = method
    self.url = url
    self.headers = headers
    self.body = body
    self.timeout = timeout
    self.maxResponseBytes = maxResponseBytes
  }

  public func header(_ name: String) -> String? {
    headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
  }
}

public struct HTTPResponse: Sendable, Equatable {
  public var status: Int
  /// Header names lowercased.
  public var headers: [String: String]
  public var body: Data

  public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
    self.status = status
    self.headers = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
    self.body = body
  }

  public func header(_ name: String) -> String? {
    headers[name.lowercased()]
  }
}

/// Request/response transport. Implementations must honour task cancellation
/// by throwing promptly (`CancellationError` or `URLError.cancelled`).
public protocol HTTPTransport: Sendable {
  func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// The head of a streaming response plus its body bytes as they arrive.
public struct HTTPStreamResponse: Sendable {
  public var status: Int
  public var headers: [String: String]
  public var bytes: AsyncThrowingStream<Data, Error>

  public init(status: Int, headers: [String: String] = [:], bytes: AsyncThrowingStream<Data, Error>) {
    self.status = status
    self.headers = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
    self.bytes = bytes
  }

  public func header(_ name: String) -> String? {
    headers[name.lowercased()]
  }
}

/// Opens a long-lived byte stream (server-sent events).
public protocol EventStreamTransport: Sendable {
  func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse
}

/// Suspends for a duration. Injectable so backoff and timeouts are testable.
public protocol Sleeper: Sendable {
  func sleep(for duration: Duration) async throws
}

public struct SystemSleeper: Sleeper {
  public init() {}
  public func sleep(for duration: Duration) async throws {
    try await Task.sleep(for: duration)
  }
}

/// Refuses every redirect, so a 3xx reaches the caller as the response (and the client
/// maps it to `ReaderAPIError.unexpectedStatus`). The Reader API never redirects; following
/// one could send the session cookie or CSRF token to another host or downgrade to http.
final class RedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  #if !canImport(FoundationNetworking)
    /// A per-task delegate otherwise hides server-trust challenges from the session's own
    /// delegate, so a caller-supplied session could not apply its trust policy. Those
    /// challenges go to that delegate; everything else gets the system's handling.
    func urlSession(
      _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
      completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
      if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
         let owner = session.delegate, owner !== self,
         let handle = owner.urlSession(_:didReceive:completionHandler:) {
        handle(session, challenge, completionHandler)
      } else {
        completionHandler(.performDefaultHandling, nil)
      }
    }
  #endif
}

/// `URLSession` implementation of both transports.
///
/// The session is ephemeral with its own cookie storage, so the session cookie never
/// enters `HTTPCookieStorage.shared` or any other app-visible jar. With a
/// `SessionCookieStore` the cookie is restored before the first request and saved when
/// the Backend sets or clears it. The cookie value is never logged. Redirects are refused
/// (see `RedirectRefusal`); on Linux that covers only a session this type builds.
public final class URLSessionTransport: HTTPTransport, EventStreamTransport, Sendable {
  private let session: URLSession
  private let cookieStore: (any SessionCookieStore)?
  private let sync = CookieSyncState()

  /// - Parameters:
  ///   - cookieStore: persists the session cookie; `nil` keeps it for this object's lifetime only.
  ///   - session: replaces the built session (the caller then owns its cookie handling).
  public init(cookieStore: (any SessionCookieStore)? = nil, session: URLSession? = nil) {
    self.cookieStore = cookieStore
    #if canImport(FoundationNetworking)
      // No per-task delegate here: the built session carries the redirect refusal instead.
      self.session = session ?? URLSession(configuration: Self.makeConfiguration(), delegate: RedirectRefusal(), delegateQueue: nil)
    #else
      self.session = session ?? URLSession(configuration: Self.makeConfiguration())
    #endif
  }

  /// An ephemeral configuration with a private cookie storage.
  static func makeConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieAcceptPolicy = .always
    configuration.httpShouldSetCookies = true
    configuration.urlCache = nil
    return configuration
  }

  /// Forgets the session cookie here and in the store (sign-out on this device).
  public func clearSession() throws {
    if let storage = session.configuration.httpCookieStorage {
      for cookie in storage.cookies ?? [] where cookie.name == SessionCookie.name {
        storage.deleteCookie(cookie)
      }
    }
    sync.markRestored()
    sync.setSaved(nil)
    try cookieStore?.clear()
  }

  public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    try restoreCookie(for: request.url)
    let data: Data
    let response: URLResponse
    #if canImport(FoundationNetworking)
      (data, response) = try await session.data(for: Self.urlRequest(request))
      // A caller-supplied session is not covered by the redirect refusal on this platform.
      if let cap = request.maxResponseBytes, data.count > cap { throw ReaderAPIError.limitExceeded(.body) }
    #else
      let (bytes, head) = try await session.bytes(for: Self.urlRequest(request), delegate: RedirectRefusal())
      response = head
      let declared = (head as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length").flatMap { Int($0) }
      if let cap = request.maxResponseBytes, let declared, declared > cap { throw ReaderAPIError.limitExceeded(.body) }
      var buffer = Data()
      for try await byte in bytes {
        if let cap = request.maxResponseBytes, buffer.count >= cap { throw ReaderAPIError.limitExceeded(.body) }
        buffer.append(byte)
      }
      data = buffer
    #endif
    guard let http = response as? HTTPURLResponse else {
      throw ReaderAPIError.transport("response was not HTTP")
    }
    try persistCookie(for: request.url, status: http.statusCode)
    return HTTPResponse(status: http.statusCode, headers: Self.headers(http), body: data)
  }

  public func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    #if canImport(FoundationNetworking)
      throw ReaderAPIError.transport("streaming is not implemented for URLSession on this platform")
    #else
      try restoreCookie(for: request.url)
      let (bytes, response) = try await session.bytes(for: Self.urlRequest(request), delegate: RedirectRefusal())
      guard let http = response as? HTTPURLResponse else {
        throw ReaderAPIError.transport("response was not HTTP")
      }
      try persistCookie(for: request.url, status: http.statusCode)
      let stream = AsyncThrowingStream<Data, Error> { continuation in
        let task = Task {
          do {
            var buffer = Data()
            for try await byte in bytes {
              buffer.append(byte)
              // Hand over on line ends so frames are not held back; the size bound keeps a
              // stream with no line end from growing this buffer (the parser enforces its cap).
              if byte == 0x0A || buffer.count >= 16 * 1024 {
                continuation.yield(buffer)
                buffer.removeAll(keepingCapacity: true)
              }
            }
            if !buffer.isEmpty { continuation.yield(buffer) }
            continuation.finish()
          } catch {
            continuation.finish(throwing: error)
          }
        }
        continuation.onTermination = { _ in task.cancel() }
      }
      return HTTPStreamResponse(status: http.statusCode, headers: Self.headers(http), bytes: stream)
    #endif
  }

  // MARK: Cookie persistence

  /// Loads the stored cookie into the private jar once, before the first request.
  private func restoreCookie(for url: URL) throws {
    guard let cookieStore, sync.beginRestore() else { return }
    guard let stored = try cookieStore.load() else { return }
    if let expiry = stored.expiresAt, expiry <= Date() {
      try cookieStore.clear()
      return
    }
    var properties: [HTTPCookiePropertyKey: Any] = [
      .name: SessionCookie.name, .value: stored.value, .path: "/", .originURL: url, .secure: "TRUE",
    ]
    if let expiry = stored.expiresAt { properties[.expires] = expiry }
    if let cookie = HTTPCookie(properties: properties) {
      session.configuration.httpCookieStorage?.setCookie(cookie)
      sync.setSaved(stored.value)
    }
  }

  /// Mirrors the private jar's session cookie into the store after a response.
  private func persistCookie(for url: URL, status: Int) throws {
    guard let cookieStore else { return }
    if status == 401 {
      try clearSession()
      return
    }
    let current = session.configuration.httpCookieStorage?.cookies(for: url)?
      .first { $0.name == SessionCookie.name }
    if let current {
      if sync.saved != current.value {
        try cookieStore.save(SessionCookie(value: current.value, expiresAt: current.expiresDate))
        sync.setSaved(current.value)
      }
    } else if sync.saved != nil {
      try cookieStore.clear()
      sync.setSaved(nil)
    }
  }

  private static func urlRequest(_ request: HTTPRequest) -> URLRequest {
    var urlRequest = URLRequest(url: request.url)
    urlRequest.httpMethod = request.method.rawValue
    urlRequest.httpBody = request.body
    let parts = request.timeout.components
    urlRequest.timeoutInterval = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    for (name, value) in request.headers {
      urlRequest.setValue(value, forHTTPHeaderField: name)
    }
    return urlRequest
  }

  private static func headers(_ response: HTTPURLResponse) -> [String: String] {
    var result: [String: String] = [:]
    for (key, value) in response.allHeaderFields {
      if let key = key as? String, let value = value as? String { result[key] = value }
    }
    return result
  }
}

/// Small lock-guarded state for `URLSessionTransport`'s cookie mirroring.
private final class CookieSyncState: @unchecked Sendable {
  private let lock = NSLock()
  private var restored = false
  private var savedValue: String?

  /// True exactly once.
  func beginRestore() -> Bool {
    lock.lock(); defer { lock.unlock() }
    defer { restored = true }
    return !restored
  }

  func markRestored() {
    lock.lock(); defer { lock.unlock() }
    restored = true
  }

  var saved: String? {
    lock.lock(); defer { lock.unlock() }
    return savedValue
  }

  func setSaved(_ value: String?) {
    lock.lock(); defer { lock.unlock() }
    savedValue = value
  }
}
