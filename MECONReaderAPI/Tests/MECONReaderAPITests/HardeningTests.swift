import Foundation
@testable import MECONReaderAPI
import Testing
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

private func client(
  _ transport: MockTransport, baseURL: URL = baseURL, allowInsecureLoopback: Bool = false,
  limits: ResponseLimits = ResponseLimits()
) -> ReaderAPIClient {
  ReaderAPIClient(
    baseURL: baseURL, transport: transport, eventTransport: transport,
    sleeper: SystemSleeper(), backoffSleeper: RecordingSleeper(),
    allowInsecureLoopback: allowInsecureLoopback, limits: limits
  )
}

private func healthTransport() -> MockTransport {
  MockTransport { _ in jsonResponse(Contract.healthBody()) }
}

extension Contract {
  static func healthBody(padTo size: Int? = nil) -> Data {
    let head = "{\"status\":\"ok\",\"commit\":\"synthetic\""
    guard let size else { return Data((head + "}").utf8) }
    let pad = size - (head + ",\"pad\":\"\"}").utf8.count
    return Data((head + ",\"pad\":\"" + String(repeating: "x", count: max(pad, 0)) + "\"}").utf8)
  }
}

@Suite(.timeLimit(.minutes(1))) struct BaseURLGuardTests {
  private func expectInsecure(_ url: String, allow: Bool = false, sourceLocation: SourceLocation = #_sourceLocation) async {
    let transport = healthTransport()
    let target = URL(string: url)!
    try expectThrows(ReaderAPIClient.validate(baseURL: target, allowInsecureLoopback: allow), sourceLocation: sourceLocation)
    do {
      _ = try await client(transport, baseURL: target, allowInsecureLoopback: allow).health()
      failTest("expected insecureBaseURL for \(url)", sourceLocation: sourceLocation)
    } catch let error as ReaderAPIError {
      guard case .insecureBaseURL = error else { return failTest("wrong error \(error)", sourceLocation: sourceLocation) }
    } catch { failTest("wrong error \(error)", sourceLocation: sourceLocation) }
    expectEqual(transport.requests.count, 0, "no request may be made", sourceLocation: sourceLocation)
  }

  @Test func `an http base URL is rejected`() async {
    await expectInsecure("http://reader.example.invalid/api/reader/v1")
    await expectInsecure("http://reader.example.invalid/api/reader/v1", allow: true)
    await expectInsecure("ftp://reader.example.invalid/api")
    await expectInsecure("http://localhost.example.invalid/api", allow: true)
  }

  @Test func `http loopback is rejected without the flag`() async {
    await expectInsecure("http://127.0.0.1:8080/api/reader/v1")
    await expectInsecure("http://localhost:8080/api/reader/v1")
    await expectInsecure("http://[::1]:8080/api/reader/v1")
  }

  @Test func `http loopback passes with the flag`() async throws {
    for url in ["http://127.0.0.1:8080/api/reader/v1", "http://localhost:8080/api/reader/v1", "http://[::1]:8080/api/reader/v1"] {
      let transport = healthTransport()
      let health = try await client(transport, baseURL: #require(URL(string: url)), allowInsecureLoopback: true).health()
      expectEqual(health.status, .ok)
      expectEqual(transport.requests.count, 1)
    }
  }

  @Test func `https passes and the flag does not matter`() async throws {
    try expectNoThrow(ReaderAPIClient.validate(baseURL: baseURL))
    _ = try await client(healthTransport(), allowInsecureLoopback: true).health()
  }

  @Test func `an insecure base URL also blocks the event stream`() async throws {
    let transport = MockTransport(handler: { _ in jsonResponse(sessionData()) })
    let insecure = try client(transport, baseURL: #require(URL(string: "http://reader.example.invalid/api")))
    let result = await collect(insecure.events())
    guard case .insecureBaseURL? = result.error as? ReaderAPIError else { return failTest("wrong error \(String(describing: result.error))") }
    expectEqual(transport.requests.count, 0)
  }
}

@Suite(.timeLimit(.minutes(1))) struct SizeCapTests {
  @Test func `parser line cap`() throws {
    let limits = ResponseLimits(maxLineBytes: 20, maxEventDataBytes: 1000, maxBodyBytes: 1000)
    var under = ServerSentEventParser(limits: limits)
    let line = "data: " + String(repeating: "a", count: 14) // 20 bytes
    try expectEqual(under.feedChecked(Data((line + "\n\n").utf8)).map(\.data).count, 1)
    var over = ServerSentEventParser(limits: limits)
    do {
      _ = try over.feedChecked(Data((line + "a\n\n").utf8)) // 21 bytes
      failTest("expected limitExceeded")
    } catch { expectEqual(error as? ReaderAPIError, .limitExceeded(.line)) }
    expectEqual(over.limitError, .limitExceeded(.line))
  }

  @Test func `a line with no end is cut off across chunks`() {
    var parser = ServerSentEventParser(limits: ResponseLimits(maxLineBytes: 10, maxEventDataBytes: 100, maxBodyBytes: 100))
    for _ in 0..<5 {
      _ = parser.feed(Data(repeating: 0x61, count: 4))
    }
    expectEqual(parser.limitError, .limitExceeded(.line))
    expectEqual(parser.feed(Data("data: x\n\n".utf8)), [], "a failed parser accepts no more input")
  }

  @Test func `parser event data cap`() throws {
    let limits = ResponseLimits(maxLineBytes: 1000, maxEventDataBytes: 10, maxBodyBytes: 1000)
    var under = ServerSentEventParser(limits: limits)
    // 4 + newline + 5 = 10 bytes of data
    try expectEqual(under.feedChecked(Data("data: aaaa\ndata: bbbbb\n\n".utf8)).map(\.data), ["aaaa\nbbbbb"])
    var over = ServerSentEventParser(limits: limits)
    do {
      _ = try over.feedChecked(Data("data: aaaa\ndata: bbbbbb\n\n".utf8)) // 11 bytes
      failTest("expected limitExceeded")
    } catch { expectEqual(error as? ReaderAPIError, .limitExceeded(.eventData)) }
  }

  @Test func `event data size resets after each event`() throws {
    var parser = ServerSentEventParser(limits: ResponseLimits(maxLineBytes: 1000, maxEventDataBytes: 10, maxBodyBytes: 1000))
    let events = try parser.feedChecked(Data(String(repeating: "data: 0123456789\n\n", count: 3).utf8))
    expectEqual(events.count, 3)
  }

  @Test func `default limits`() {
    let limits = ResponseLimits()
    expectEqual(limits.maxLineBytes, 64 * 1024)
    expectEqual(limits.maxEventDataBytes, 1024 * 1024)
    expectEqual(limits.maxBodyBytes, 8 * 1024 * 1024)
  }

  @Test func `stream ends with a typed error on an oversized event`() async {
    let limits = ResponseLimits(maxLineBytes: 1000, maxEventDataBytes: 40, maxBodyBytes: 1000)
    let big = frame("e1", envelopeJSON("e1")) // data is well over 40 bytes
    let transport = MockTransport(scripts: [.frames([big], ends: false)], handler: { _ in jsonResponse(sessionData()) })
    let result = await collect(client(transport, limits: limits).events())
    expectEqual(result.error as? ReaderAPIError, .limitExceeded(.eventData))
    expectEqual(envelopeIDs(result.updates), [])
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1, "a cap breach is not retried")
  }

  @Test func `stream ends with a typed error on an oversized line`() async {
    let limits = ResponseLimits(maxLineBytes: 30, maxEventDataBytes: 1000, maxBodyBytes: 1000)
    let transport = MockTransport(
      scripts: [.frames([": " + String(repeating: "p", count: 31) + "\n"], ends: false)],
      handler: { _ in jsonResponse(sessionData()) }
    )
    let result = await collect(client(transport, limits: limits).events())
    expectEqual(result.error as? ReaderAPIError, .limitExceeded(.line))
  }

  @Test func `stream within the caps still delivers`() async {
    let json = envelopeJSON("e1")
    let limits = ResponseLimits(maxLineBytes: "data: \(json)".utf8.count, maxEventDataBytes: json.utf8.count, maxBodyBytes: 1000)
    let transport = MockTransport(scripts: [.frames([frame("e1", json)], ends: false)], handler: { _ in jsonResponse(sessionData()) })
    let result = await collect(client(transport, limits: limits).events()) { envelopeIDs([$0]) == ["e1"] }
    expectNil(result.error)
    expectEqual(envelopeIDs(result.updates), ["e1"])
  }

  @Test func `body cap just under passes and just over fails`() async throws {
    let cap = 2000
    let limits = ResponseLimits(maxBodyBytes: cap)
    let atCap = Contract.healthBody(padTo: cap)
    expectEqual(atCap.count, cap)
    let transport = MockTransport { _ in jsonResponse(atCap) }
    let status = try await client(transport, limits: limits).health().status
    expectEqual(status, .ok)
    expectEqual(transport.requests.first?.maxResponseBytes, cap, "the cap is passed to the transport")

    let over = Contract.healthBody(padTo: cap + 1)
    let overTransport = MockTransport { _ in jsonResponse(over) }
    do {
      _ = try await client(overTransport, limits: limits).health()
      failTest("expected limitExceeded")
    } catch { expectEqual(error as? ReaderAPIError, .limitExceeded(.body)) }
  }

  @Test func `an oversized error body is capped too`() async {
    let transport = MockTransport { _ in jsonResponse(500, Data(repeating: 0x20, count: 300)) }
    do {
      _ = try await client(transport, limits: ResponseLimits(maxBodyBytes: 200)).health()
      failTest("expected limitExceeded")
    } catch { expectEqual(error as? ReaderAPIError, .limitExceeded(.body)) }
  }
}

@Suite(.timeLimit(.minutes(1))) struct SessionCookieTests {
  @Test func `in memory store round trip`() throws {
    let store = InMemorySessionCookieStore()
    try expectNil(store.load())
    let cookie = SessionCookie(value: "synthetic-cookie-value", expiresAt: Date(timeIntervalSince1970: 1_900_000_000))
    try store.save(cookie)
    try expectEqual(store.load(), cookie)
    try store.save(SessionCookie(value: "second"))
    try expectEqual(store.load()?.value, "second")
    try store.clear()
    try expectNil(store.load())
    try expectEqual(InMemorySessionCookieStore(initial: cookie).load(), cookie)
  }

  @Test func `the cookie value is never in a description`() {
    let cookie = SessionCookie(value: "synthetic-secret-value")
    expectFalse("\(cookie)".contains("synthetic-secret-value"))
    expectFalse(String(reflecting: cookie).contains("synthetic-secret-value"))
    expectFalse(String(describing: [cookie]).contains("synthetic-secret-value"))
  }
}

/// Answers every request itself. URLSession does not run its cookie handling for a custom
/// protocol, so the stub plays the loading system's part against the session's own jar:
/// it attaches `Cookie` from that jar and stores `Set-Cookie` into it.
final class StubCookieProtocol: URLProtocol, @unchecked Sendable {
  static let seen = Lock<[String?]>([])
  static let jar = Lock<HTTPCookieStorage?>(nil)
  static let value = "synthetic-stub-cookie"

  override static func canInit(with request: URLRequest) -> Bool {
    true
  }

  override static func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func stopLoading() {}

  override func startLoading() {
    let url = request.url!
    let jar = Self.jar.with { $0 }
    let incoming = jar?.cookies(for: url).flatMap { cookies -> String? in
      cookies.isEmpty ? nil : HTTPCookie.requestHeaderFields(with: cookies)["Cookie"]
    }
    Self.seen.with { $0.append(incoming) }
    var headers = ["Content-Type": "application/json"]
    if incoming == nil {
      headers["Set-Cookie"] = "\(SessionCookie.name)=\(Self.value); Path=/; Secure; HttpOnly; SameSite=Lax"
      jar?.setCookies(HTTPCookie.cookies(withResponseHeaderFields: headers, for: url), for: url, mainDocumentURL: nil)
    }
    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Contract.healthBody())
    client?.urlProtocolDidFinishLoading(self)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct CookieIsolationTests {
  private func transport(store: (any SessionCookieStore)?) -> URLSessionTransport {
    let configuration = URLSessionTransport.makeConfiguration()
    configuration.protocolClasses = [StubCookieProtocol.self]
    StubCookieProtocol.jar.with { $0 = configuration.httpCookieStorage }
    return URLSessionTransport(cookieStore: store, session: URLSession(configuration: configuration))
  }

  @Test func `a cookie set through the client stays out of the shared jar`() async throws {
    StubCookieProtocol.seen.with { $0 = [] }
    let store = InMemorySessionCookieStore()
    let transport = transport(store: store)
    let api = ReaderAPIClient(baseURL: baseURL, transport: transport)
    _ = try await api.health()
    _ = try await api.health()

    // The cookie was set by the Backend and sent back on the second request ...
    expectEqual(StubCookieProtocol.seen.with { $0 }.count, 2)
    expectNil(StubCookieProtocol.seen.with { $0 }[0])
    expectTrue(StubCookieProtocol.seen.with { $0 }[1]?.contains(SessionCookie.name) ?? false)
    // ... and mirrored into the store ...
    try expectEqual(store.load()?.value, StubCookieProtocol.value)
    // ... but never reached the shared jar.
    let shared = HTTPCookieStorage.shared.cookies(for: baseURL) ?? []
    expectFalse(shared.contains { $0.name == SessionCookie.name })
    expectFalse((HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == SessionCookie.name })
  }

  @Test func `a stored cookie is restored into a new transport and clearing removes it`() async throws {
    StubCookieProtocol.seen.with { $0 = [] }
    let store = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic-restored"))
    let transport = transport(store: store)
    _ = try await ReaderAPIClient(baseURL: baseURL, transport: transport).health()
    let header = try unwrap(StubCookieProtocol.seen.with { $0 }.first ?? nil)
    expectTrue(header.contains("synthetic-restored"))
    expectFalse((HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == SessionCookie.name })

    try transport.clearSession()
    try expectNil(store.load())
  }

  @Test func `the default configuration is ephemeral`() {
    let configuration = URLSessionTransport.makeConfiguration()
    expectTrue(configuration.httpCookieStorage !== HTTPCookieStorage.shared)
    expectNil(configuration.urlCache)
  }
}

/// Answers the first URL with a redirect to another host and records every URL it is asked to load.
final class RedirectStubProtocol: URLProtocol, @unchecked Sendable {
  static let loaded = Lock<[URL]>([])
  static let target = URL(string: "https://other.example.invalid/api/reader/v1/health")!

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
    if url == Self.target {
      let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
      client?.urlProtocol(self, didReceive: ok, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Contract.healthBody())
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    let redirect = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": Self.target.absoluteString])!
    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: Self.target), redirectResponse: redirect)
    // Reached when the session refuses the redirect: the 3xx is then the final response.
    client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
    client?.urlProtocolDidFinishLoading(self)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct RedirectRefusalTests {
  private func transport() -> URLSessionTransport {
    let configuration = URLSessionTransport.makeConfiguration()
    configuration.protocolClasses = [RedirectStubProtocol.self]
    #if canImport(FoundationNetworking)
      return URLSessionTransport(session: URLSession(configuration: configuration, delegate: RedirectRefusal(), delegateQueue: nil))
    #else
      return URLSessionTransport(session: URLSession(configuration: configuration))
    #endif
  }

  // swift-corelibs-foundation traps when a URLProtocol reports a redirect, so on Linux the
  // refusal is not testable with a stub; there it is documented as unverified.
  #if !canImport(FoundationNetworking)
    @Test func `a redirect is not followed and the call fails`() async {
      RedirectStubProtocol.loaded.with { $0 = [] }
      do {
        _ = try await ReaderAPIClient(baseURL: baseURL, transport: transport()).health()
        failTest("expected an error")
      } catch let error as ReaderAPIError {
        guard case .unexpectedStatus(302, _) = error else { return failTest("wrong error \(error)") }
      } catch { failTest("wrong error \(error)") }
      let loaded = RedirectStubProtocol.loaded.with { $0 }
      expectEqual(loaded.count, 1, "only the original request may load")
      expectFalse(loaded.contains(RedirectStubProtocol.target))
    }

    @Test func `a redirect on the stream is not followed either`() async throws {
      RedirectStubProtocol.loaded.with { $0 = [] }
      let response = try await transport().openStream(HTTPRequest(method: .get, url: baseURL.appendingPathComponent("events")))
      expectEqual(response.status, 302)
      expectFalse(RedirectStubProtocol.loaded.with { $0 }.contains(RedirectStubProtocol.target))
    }
  #endif
}
