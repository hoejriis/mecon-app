import Foundation
@testable import MECONReaderAPI
import Testing
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Answers every request from a handler and records what it was sent. Nothing leaves the process.
final class CoverageStubProtocol: URLProtocol, @unchecked Sendable {
  struct Seen {
    var url: URL
    var method: String?
    var headers: [String: String]
    var body: Data
  }

  enum Answer {
    case response(status: Int, headers: [String: String], body: Data)
    case fail(URLError.Code)
    case redirect(to: URL)
  }

  static let seen = Lock<[Seen]>([])
  static let answer = Lock<Answer>(.response(status: 200, headers: [:], body: Data()))
  static let loaded = Lock<[URL]>([])

  override static func canInit(with request: URLRequest) -> Bool {
    true
  }

  override static func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func stopLoading() {}

  override func startLoading() {
    let url = request.url!
    Self.loaded.with { $0.append(url) }
    Self.seen.with {
      $0.append(Seen(url: url, method: request.httpMethod, headers: request.allHTTPHeaderFields ?? [:], body: Self.bodyBytes(request)))
    }
    switch Self.answer.with({ $0 }) {
    case let .response(status, headers, body):
      let head = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
      client?.urlProtocol(self, didReceive: head, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: body)
      client?.urlProtocolDidFinishLoading(self)
    case let .fail(code):
      client?.urlProtocol(self, didFailWithError: URLError(code))
    case let .redirect(target):
      if url == target {
        let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: ok, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
        return
      }
      let redirect = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
      client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
      client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  /// A body set on the request arrives as a stream in the protocol.
  static func bodyBytes(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let n = stream.read(&buffer, maxLength: buffer.count)
      if n <= 0 { break }
      data.append(buffer, count: n)
    }
    return data
  }

  static func reset(_ answer: Answer = .response(status: 200, headers: [:], body: Data())) {
    seen.with { $0 = [] }
    loaded.with { $0 = [] }
    self.answer.with { $0 = answer }
  }
}

private let secretBearer = "synthetic-bearer-secret-9f3"

@Suite(.serialized, .timeLimit(.minutes(1))) struct CoverageTransportTests {
  private func transport(
    cap: Int = URLSessionCoverageTransport.defaultMaxResponseBytes, insecure: Bool = false, timeout: Duration = .seconds(30)
  ) -> URLSessionCoverageTransport {
    let configuration = URLSessionCoverageTransport.makeConfiguration()
    configuration.protocolClasses = [CoverageStubProtocol.self]
    #if canImport(FoundationNetworking)
      let session = URLSession(configuration: configuration, delegate: RedirectRefusal(), delegateQueue: nil)
    #else
      let session = URLSession(configuration: configuration)
    #endif
    return URLSessionCoverageTransport(allowInsecureLoopback: insecure, timeout: timeout, maxResponseBytes: cap, session: session)
  }

  private func request(endpoint: URL = endpointA, body: Data = Data("{\"observations\":[]}".utf8)) -> CoverageHTTPRequest {
    CoverageHTTPRequest(endpoint: endpoint, bearer: secretBearer, idempotencyKey: "n_0001.3", body: body)
  }

  @Test func `the request has the contract's method, path, headers and the exact body bytes`() async throws {
    CoverageStubProtocol.reset(.response(status: 200, headers: [:], body: Data("{}".utf8)))
    let body = Data("{\"observations\":[{\"a\":1}] }".utf8)
    let answer = try await transport().send(request(body: body))
    expectEqual(answer.status, 200)
    expectEqual(answer.body, Data("{}".utf8))
    let seen = try unwrap(CoverageStubProtocol.seen.with { $0 }.first)
    expectEqual(seen.method, "POST")
    expectEqual(seen.url.absoluteString, "https://a.example.invalid/api/coverage/v1/observations")
    expectEqual(seen.headers["Authorization"], "Bearer \(secretBearer)")
    expectEqual(seen.headers["Content-Type"], "application/json")
    expectEqual(seen.headers["Idempotency-Key"], "n_0001.3")
    expectEqual(seen.body, body)
    expectNil(seen.headers["Cookie"])
  }

  @Test func `a trailing slash on the endpoint does not double the path`() async throws {
    CoverageStubProtocol.reset()
    _ = try await transport().send(request(endpoint: #require(URL(string: "https://a.example.invalid/"))))
    expectEqual(CoverageStubProtocol.seen.with { $0 }.first?.url.absoluteString, "https://a.example.invalid/api/coverage/v1/observations")
  }

  @Test func `Retry-After and the error body come back`() async throws {
    CoverageStubProtocol.reset(.response(status: 429, headers: ["Retry-After": "17"], body: Data("{\"code\":\"throttled\"}".utf8)))
    let answer = try await transport().send(request())
    expectEqual(answer.status, 429)
    expectEqual(answer.retryAfterSeconds, 17)
    expectEqual(answer.body, Data("{\"code\":\"throttled\"}".utf8))
  }

  @Test func `a Retry-After that is a date or below one second is ignored`() async throws {
    CoverageStubProtocol.reset(.response(status: 503, headers: ["Retry-After": "Wed, 21 Oct 2026 07:28:00 GMT"], body: Data()))
    let answer = try await transport().send(request())
    expectNil(answer.retryAfterSeconds)
    CoverageStubProtocol.reset(.response(status: 503, headers: ["Retry-After": "0"], body: Data()))
    let zero = try await transport().send(request())
    expectNil(zero.retryAfterSeconds)
  }

  @Test func `a response above the cap is refused and one at the cap is read`() async throws {
    CoverageStubProtocol.reset(.response(status: 200, headers: [:], body: Data(repeating: 0x61, count: 101)))
    do {
      _ = try await transport(cap: 100).send(request())
      failTest("expected the cap to refuse")
    } catch {
      expectEqual(error as? CoverageTransportError, .responseTooLarge)
    }
    CoverageStubProtocol.reset(.response(status: 200, headers: [:], body: Data(repeating: 0x61, count: 100)))
    let atCap = try await transport(cap: 100).send(request())
    expectEqual(atCap.body.count, 100)
  }

  @Test func `a lost connection throws an error with no credential in it`() async {
    CoverageStubProtocol.reset(.fail(.networkConnectionLost))
    do {
      _ = try await transport().send(request())
      failTest("expected a throw")
    } catch {
      expectEqual(error as? CoverageTransportError, .connectionFailed)
      for text in ["\(error)", String(reflecting: error), error.localizedDescription] {
        expectFalse(text.contains(secretBearer))
        expectFalse(text.contains("example.invalid"))
      }
    }
  }

  @Test func `a timeout is a lost answer too`() async {
    CoverageStubProtocol.reset(.fail(.timedOut))
    do {
      _ = try await transport(timeout: .milliseconds(200)).send(request())
      failTest("expected a throw")
    } catch {
      expectEqual(error as? CoverageTransportError, .connectionFailed)
    }
  }

  @Test func `the request carries the configured timeout`() {
    let urlRequest = URLSessionCoverageTransport.urlRequest(request(), timeout: 12.5)
    expectEqual(urlRequest?.timeoutInterval, 12.5)
    expectEqual(urlRequest?.httpShouldHandleCookies, false)
  }

  @Test func `a non-https endpoint is refused before any request`() async throws {
    for endpoint in ["http://a.example.invalid", "http://127.0.0.1:8080", "ftp://a.example.invalid"] {
      CoverageStubProtocol.reset()
      do {
        _ = try await transport().send(request(endpoint: #require(URL(string: endpoint))))
        failTest("expected a refusal for \(endpoint)")
      } catch {
        expectEqual(error as? CoverageTransportError, .insecureEndpoint)
      }
      expectEqual(CoverageStubProtocol.loaded.with { $0 }.count, 0, "no request for \(endpoint)")
    }
  }

  @Test func `loopback over http needs the explicit flag and nothing else gets through`() async throws {
    CoverageStubProtocol.reset()
    let loop = try await transport(insecure: true).send(request(endpoint: #require(URL(string: "http://127.0.0.1:8080"))))
    expectEqual(loop.status, 200)
    do {
      _ = try await transport(insecure: true).send(request(endpoint: #require(URL(string: "http://a.example.invalid"))))
      failTest("expected a refusal")
    } catch {
      expectEqual(error as? CoverageTransportError, .insecureEndpoint)
    }
  }

  @Test func `the configuration has no cookies, no cache and no stored credentials`() {
    let configuration = URLSessionCoverageTransport.makeConfiguration()
    expectEqual(configuration.httpCookieAcceptPolicy, .never)
    expectFalse(configuration.httpShouldSetCookies)
    expectNil(configuration.urlCache)
    expectNil(configuration.httpCookieStorage)
  }

  @Test func `a lost answer leaves the batch queued for the identical resend`() async throws {
    CoverageStubProtocol.reset(.fail(.networkConnectionLost))
    let rig = try await Rig(handler: { _, _ in CoverageHTTPResponse(status: 500) })
    let uploader = CoverageUploader(
      outbox: rig.outbox, transport: transport(), credentials: rig.credentials, consent: rig.consent, clock: rig.clock, random: rig.random,
      configuration: CoverageUploaderConfiguration(endpoints: [endpointA])
    )
    _ = try await uploader.record(rx(1))
    guard case .retryScheduled(_, nil) = try await uploader.flush() else { return failTest("expected a retry for the lost answer") }
    await check(rig.outbox.count, 1)
    let firstKey = CoverageStubProtocol.seen.with { $0 }.first?.headers["Idempotency-Key"]
    let firstBody = CoverageStubProtocol.seen.with { $0 }.first?.body
    rig.clock.advance(1000)
    CoverageStubProtocol.reset(.response(status: 503, headers: [:], body: Data()))
    guard case .retryScheduled(_, 503) = try await uploader.flush() else { return failTest("expected the resend to be answered 503") }
    expectEqual(CoverageStubProtocol.seen.with { $0 }.first?.headers["Idempotency-Key"], firstKey)
    expectEqual(CoverageStubProtocol.seen.with { $0 }.first?.body, firstBody)
    expectEqual(firstKey, "\(obsID(1)).1")
  }

  #if !canImport(FoundationNetworking)
    /// swift-corelibs-foundation traps when a URLProtocol reports a redirect, so the refusal is tested on Apple platforms only.
    @Test func `a redirect to another origin is not followed`() async throws {
      let target = try #require(URL(string: "https://other.example.invalid/api/coverage/v1/observations"))
      CoverageStubProtocol.reset(.redirect(to: target))
      let answer = try await transport().send(request())
      expectEqual(answer.status, 307)
      let loaded = CoverageStubProtocol.loaded.with { $0 }
      expectEqual(loaded.count, 1)
      expectFalse(loaded.contains(target))
    }
  #endif
}
