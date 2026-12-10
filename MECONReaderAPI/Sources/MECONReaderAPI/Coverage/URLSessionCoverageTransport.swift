import Foundation
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public enum CoverageTransportError: Error, Equatable, Sendable, CustomStringConvertible {
  /// The endpoint is not https (or loopback with the test flag).
  case insecureEndpoint
  case responseTooLarge
  case notHTTP
  /// No answer arrived (connection lost, refused, timed out, TLS failure). Carries no URL, header or credential.
  case connectionFailed

  public var description: String {
    switch self {
    case .insecureEndpoint: "coverage endpoint must use https"
    case .responseTooLarge: "coverage response exceeded the size cap"
    case .notHTTP: "coverage response was not HTTP"
    case .connectionFailed: "coverage request got no answer"
    }
  }
}

/// `URLSession` transport for the native coverage route. Ephemeral session: no cookies, no cache, no redirects.
///
/// Any error from the network is mapped to `CoverageTransportError`, so a bearer, a URL or a header can never reach an
/// error text. The uploader treats `insecureEndpoint` as a configuration fault that halts it, and every other throw
/// as a lost answer: it sends the same batch again.
public final class URLSessionCoverageTransport: CoverageTransport, Sendable {
  /// Larger than any answer the contract defines (at most 200 item results).
  public static let defaultMaxResponseBytes = 1_048_576

  private let session: URLSession
  private let allowInsecureLoopback: Bool
  private let timeout: TimeInterval
  private let maxResponseBytes: Int

  /// - Parameters:
  ///   - allowInsecureLoopback: lets `http` to 127.0.0.1, ::1 and localhost through, for tests only.
  ///   - session: replaces the built session (tests use it to stub the network).
  public init(
    allowInsecureLoopback: Bool = false, timeout: Duration = .seconds(30),
    maxResponseBytes: Int = URLSessionCoverageTransport.defaultMaxResponseBytes, session: URLSession? = nil
  ) {
    self.allowInsecureLoopback = allowInsecureLoopback
    self.maxResponseBytes = max(0, maxResponseBytes)
    let parts = timeout.components
    self.timeout = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    #if canImport(FoundationNetworking)
      self.session = session ?? URLSession(configuration: Self.makeConfiguration(), delegate: RedirectRefusal(), delegateQueue: nil)
    #else
      self.session = session ?? URLSession(configuration: Self.makeConfiguration())
    #endif
  }

  /// Ephemeral, no cookies, no cache.
  static func makeConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCredentialStorage = nil
    return configuration
  }

  public func send(_ request: CoverageHTTPRequest) async throws -> CoverageHTTPResponse {
    do { try ReaderAPIClient.validate(baseURL: request.endpoint, allowInsecureLoopback: allowInsecureLoopback) } catch {
      throw CoverageTransportError.insecureEndpoint
    }
    guard let urlRequest = Self.urlRequest(request, timeout: timeout) else { throw CoverageTransportError.insecureEndpoint }
    let data: Data
    let response: URLResponse
    do {
      #if canImport(FoundationNetworking)
        (data, response) = try await session.data(for: urlRequest)
        if data.count > maxResponseBytes { throw CoverageTransportError.responseTooLarge }
      #else
        let (bytes, head) = try await session.bytes(for: urlRequest, delegate: RedirectRefusal())
        response = head
        let declared = (head as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length").flatMap { Int($0) }
        if let declared, declared > maxResponseBytes { throw CoverageTransportError.responseTooLarge }
        var buffer = Data()
        for try await byte in bytes {
          if buffer.count >= maxResponseBytes { throw CoverageTransportError.responseTooLarge }
          buffer.append(byte)
        }
        data = buffer
      #endif
    } catch let error as CoverageTransportError {
      throw error
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch {
      throw CoverageTransportError.connectionFailed
    }
    guard let http = response as? HTTPURLResponse else { throw CoverageTransportError.notHTTP }
    let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    return CoverageHTTPResponse(status: http.statusCode, retryAfterSeconds: retryAfter.flatMap { $0 >= 1 ? $0 : nil }, body: data)
  }

  /// The native route on the endpoint: `POST`, bearer, JSON, `Idempotency-Key`, the batch bytes untouched.
  static func urlRequest(_ request: CoverageHTTPRequest, timeout: TimeInterval) -> URLRequest? {
    var base = request.endpoint.absoluteString
    while base.hasSuffix("/") {
      base.removeLast()
    }
    guard let url = URL(string: base + request.path) else { return nil }
    var urlRequest = URLRequest(url: url)
    urlRequest.httpMethod = "POST"
    urlRequest.httpBody = request.body
    urlRequest.timeoutInterval = timeout
    urlRequest.httpShouldHandleCookies = false
    urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
    urlRequest.setValue("Bearer \(request.bearer)", forHTTPHeaderField: "Authorization")
    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
    urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
    urlRequest.setValue(request.idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
    return urlRequest
  }
}
