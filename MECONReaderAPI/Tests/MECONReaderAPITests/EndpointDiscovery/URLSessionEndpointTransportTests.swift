import Foundation
@testable import MECONReaderAPI
import Testing
#if canImport(CryptoKit)
  import CryptoKit
#else
  import Crypto
#endif
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Answers every request itself and records what it was sent (URL, headers, body).
final class StubEndpointProtocol: URLProtocol, @unchecked Sendable {
  struct Seen: Sendable {
    var url: URL
    var method: String
    var cookie: String?
    var invite: String?
    var csrf: String?
    var origin: String?
    var body: Data?
  }

  struct Answer: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
  }

  static let seen = Lock<[Seen]>([])
  static let answer = Lock<@Sendable (URL) -> Answer>({ _ in Answer() })

  override static func canInit(with request: URLRequest) -> Bool {
    true
  }

  override static func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func stopLoading() {}

  override func startLoading() {
    let url = request.url!
    var body = request.httpBody
    if body == nil, let stream = request.httpBodyStream {
      stream.open()
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let n = stream.read(&buffer, maxLength: buffer.count)
        if n <= 0 { break }
        data.append(buffer, count: n)
      }
      stream.close()
      body = data
    }
    Self.seen.with { $0.append(Seen(
      url: url, method: request.httpMethod ?? "", cookie: request.value(forHTTPHeaderField: "Cookie"),
      invite: request.value(forHTTPHeaderField: "Mecon-Invite"),
      csrf: request.value(forHTTPHeaderField: "X-CSRF-Token"), origin: request.value(forHTTPHeaderField: "Origin"), body: body
    )) }
    let reply = Self.answer.with { $0 }(url)
    let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: reply.body)
    client?.urlProtocolDidFinishLoading(self)
  }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct URLSessionEndpointTransportTests {
  private let a = EndpointRef(id: "ep-a", origin: "https://a.example.test")
  private let b = EndpointRef(id: "ep-b", origin: "https://b.example.test:8443")

  private func transport(pins: @escaping @Sendable (String) -> [String] = { _ in [] }) -> URLSessionEndpointTransport {
    StubEndpointProtocol.seen.with { $0 = [] }
    StubEndpointProtocol.answer.with { $0 = { _ in .init() } }
    return URLSessionEndpointTransport(timeout: 5, pinsFor: pins) { delegate in
      let configuration = URLSessionEndpointTransport.makeConfiguration()
      configuration.protocolClasses = [StubEndpointProtocol.self]
      return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }
  }

  private func json(_ v: JSONValue) -> Data {
    JCS.canonicalBytes(v).withUnsafeBufferPointer { Data($0) }
  }

  private func serve(_ answer: @escaping @Sendable (URL) -> StubEndpointProtocol.Answer) {
    StubEndpointProtocol.answer.with { $0 = answer }
  }

  /// An endpoint that answers its session route with a CSRF token and everything else with `other`.
  private func serveSession(csrf: String = "csrf-token-1", other: @escaping @Sendable (URL) -> StubEndpointProtocol.Answer) {
    let body = json(.object(["csrf_token": .string(csrf)]))
    serve { url in url.path == "/api/reader/v1/session" ? .init(body: body) : other(url) }
  }

  private func grant() throws -> GrantDocument {
    try GrantDocument(json: .object([
      "iss": .string("C1"), "aud": .string("L1"), "user": .string("u1"), "jti": .string("j1"), "exp": .int(60), "session_exp": .int(900),
      "deployment_id": .string("dep_x"), "signature": .string("s"),
    ]))
  }

  @Test func `the catalogue route is a plain GET with no cookie, whatever the entitlement`() async throws {
    let t = transport()
    let doc = try RealWorld.catalogue()
    serve { _ in .init(body: json(doc.json)) }
    for entitlement in [CatalogueEntitlement.none, .invitation(token: nil), .invitation(token: Self.token), .session("a-session-id")] {
      let r = await t.catalogue(from: a, entitlement: entitlement)
      expectEqual(r.status, 200)
      expectEqual(r.body?.version, 1)
    }
    let seen = StubEndpointProtocol.seen.with { $0 }
    expectEqual(seen.count, 4)
    for s in seen {
      expectEqual(s.url.absoluteString, "https://a.example.test/.well-known/mecon/endpoints/v1/catalogue")
      expectEqual(s.method, "GET")
      expectNil(s.cookie)
    }
    expectEqual(seen.map(\.invite), [nil, nil, Self.token, nil], "only an invitation with a token sends Mecon-Invite")
  }

  /// Synthetic.
  static let token = "SyntheticInviteToken_0123456789-x"

  @Test func `the invite token goes only in Mecon-Invite on the catalogue fetch, never in a URL or on another route`() async throws {
    let t = transport()
    let doc = try RealWorld.catalogue()
    serve { _ in .init(body: json(doc.json)) }
    _ = await t.catalogue(from: a, entitlement: .invitation(token: Self.token))
    _ = await t.identity(from: a, nonce: "n1-ep-a")
    _ = await t.checkSession(at: a, sessionId: "sid-a")
    _ = await t.catalogue(from: a, entitlement: .session("sid-a"))
    _ = try await t.exchange(at: a, grant: grant())
    let seen = StubEndpointProtocol.seen.with { $0 }
    expectEqual(seen.count, 5)
    expectEqual(seen.first?.invite, Self.token)
    for s in seen.dropFirst() {
      expectNil(s.invite, "\(s.url.path) carries no invite token")
    }
    for s in seen {
      expectFalse(s.url.absoluteString.contains(Self.token))
      expectFalse((s.cookie ?? "").contains(Self.token))
      expectFalse(String(decoding: s.body ?? Data(), as: UTF8.self).contains(Self.token))
    }
  }

  @Test func `the identity route carries the nonce and no cookie even after a session exists`() async {
    let t = transport()
    serve { url in
      let nonce = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
      return .init(body: json(RealWorld.signed(RealWorld.identityBody(nonce: nonce), by: RealWorld.cloudInstance)))
    }
    _ = await t.checkSession(at: a, sessionId: "sid-a")
    let r = await t.identity(from: a, nonce: "n5-ep-a")
    expectEqual(r.body?.answer.nonce, "n5-ep-a")
    let seen = StubEndpointProtocol.seen.with { $0 }
    expectEqual(seen.last?.url.absoluteString, "https://a.example.test/.well-known/mecon/endpoints/v1/identity?nonce=n5-ep-a")
    expectNil(seen.last?.cookie)
  }

  @Test func `a session cookie goes only to the origin of its own endpoint`() async {
    let t = transport()
    serveSession { _ in .init(status: 204) }
    _ = await t.checkSession(at: a, sessionId: "sid-a")
    _ = await t.checkSession(at: b, sessionId: "sid-b")
    _ = await t.signOut(at: a, sessionId: "sid-a")
    _ = await t.catalogue(from: b, entitlement: .session("sid-b"))
    _ = await t.identity(from: b, nonce: "n1-ep-b")
    let seen = StubEndpointProtocol.seen.with { $0 }
    for s in seen {
      let cookie = s.cookie ?? ""
      let routeWithCredentials = s.url.path.hasPrefix("/api/")
      if s.url.host == "a.example.test" { expectFalse(cookie.contains("sid-b"), "a's request carried b's cookie") }
      if s.url.host == "b.example.test" { expectFalse(cookie.contains("sid-a"), "b's request carried a's cookie") }
      if routeWithCredentials { expectEqual(cookie, "\(SessionCookie.name)=\(s.url.host == "a.example.test" ? "sid-a" : "sid-b")") } else { expectNil(s.cookie) }
    }
    expectEqual(seen.map(\.url.port), [nil, 8443, nil, 8443, 8443], "the token of a was held, so sign-out needed no second session fetch")
  }

  @Test func `an exchange sends only the grant, keeps the cookie it is given per origin and returns its value`() async throws {
    let t = transport()
    serve { url in
      .init(headers: ["Set-Cookie": "\(SessionCookie.name)=fresh-\(url.host ?? ""); Path=/; Secure; HttpOnly"], body: json(.object(["expires": .int(4000)])))
    }
    _ = await t.checkSession(at: a, sessionId: "old-a")
    let r = try await t.exchange(at: b, grant: grant())
    expectEqual(r.body, ExchangedSession(sid: "fresh-b.example.test", expires: 4000))
    let seen = StubEndpointProtocol.seen.with { $0 }
    expectEqual(seen.last?.url.absoluteString, "https://b.example.test:8443/api/endpoints/v1/exchange")
    expectEqual(seen.last?.method, "POST")
    expectNil(seen.last?.cookie)
    let sent = try JSONDecoder().decode(JSONValue.self, from: #require(seen.last?.body))
    expectEqual(sent["grant"]?["jti"]?.stringValue, "j1")
    expectEqual(t.storedCookie(origin: b.origin), "fresh-b.example.test")
    expectEqual(t.storedCookie(origin: a.origin), "old-a")
  }

  @Test func `a grant request names the audience and carries the cookie, the endpoint's CSRF token and its own origin`() async throws {
    let t = transport()
    let g = try grant()
    serveSession { _ in .init(body: json(g.json)) }
    let r = await t.requestGrant(at: b, sessionId: "sid-b", audienceInstance: "L1")
    expectEqual(r.body?.audience, "L1")
    let all = StubEndpointProtocol.seen.with { $0 }
    expectEqual(all.count, 2, "no token held: the endpoint's session route is fetched first")
    expectEqual(all.first?.url.path, "/api/reader/v1/session")
    expectEqual(all.first?.method, "GET")
    expectNil(all.first?.csrf)
    expectNil(all.first?.origin)
    let seen = try #require(all.last)
    expectEqual(seen.url.absoluteString, "https://b.example.test:8443/api/endpoints/v1/grants")
    expectEqual(seen.cookie, "\(SessionCookie.name)=sid-b")
    expectEqual(seen.csrf, "csrf-token-1")
    expectEqual(seen.origin, "https://b.example.test:8443")
    try expectEqual(JSONDecoder().decode(JSONValue.self, from: #require(seen.body)), .object(["audience_instance_id": .string("L1")]))
  }

  @Test func `a token the session check gave is reused, and is not sent to another endpoint`() async throws {
    let t = transport()
    let g = try grant()
    serveSession(csrf: "tok-a") { _ in .init(body: json(g.json)) }
    _ = await t.checkSession(at: a, sessionId: "sid-a")
    _ = await t.requestGrant(at: a, sessionId: "sid-a", audienceInstance: "L1")
    _ = await t.requestGrant(at: a, sessionId: "sid-a", audienceInstance: "L2")
    var seen = StubEndpointProtocol.seen.with { $0 }
    expectEqual(seen.map(\.url.path), ["/api/reader/v1/session", "/api/endpoints/v1/grants", "/api/endpoints/v1/grants"])
    expectEqual(seen.dropFirst().map(\.csrf), ["tok-a", "tok-a"])
    _ = await t.requestGrant(at: b, sessionId: "sid-b", audienceInstance: "L1")
    seen = StubEndpointProtocol.seen.with { $0 }
    expectEqual(seen.suffix(2).map(\.url.path), ["/api/reader/v1/session", "/api/endpoints/v1/grants"], "b's token is fetched from b")
  }

  @Test func `no grant is sent when the endpoint gives no CSRF token`() async {
    let t = transport()
    serve { _ in .init(body: json(.object(["user": .string("u1")]))) }
    let r = await t.requestGrant(at: a, sessionId: "sid-a", audienceInstance: "L1")
    expectEqual(r.failure, .malformed)
    serve { _ in .init(status: 401) }
    let r2 = await t.requestGrant(at: a, sessionId: "sid-a", audienceInstance: "L1")
    expectEqual(r2.status, 401)
    expectTrue(StubEndpointProtocol.seen.with { $0 }.allSatisfy { $0.url.path == "/api/reader/v1/session" })
  }

  @Test func `an exchange sends the audience's origin and neither a cookie nor a CSRF token`() async throws {
    let t = transport()
    serve { _ in .init(headers: ["Set-Cookie": "\(SessionCookie.name)=fresh; Path=/; Secure; HttpOnly"], body: json(.object(["expires": .int(4000)]))) }
    _ = await t.checkSession(at: b, sessionId: "old-b")
    _ = try await t.exchange(at: b, grant: grant())
    let s = try #require(StubEndpointProtocol.seen.with { $0 }.last)
    expectEqual(s.url.path, "/api/endpoints/v1/exchange")
    expectNil(s.cookie)
    expectNil(s.csrf)
    expectEqual(s.origin, "https://b.example.test:8443")
  }

  @Test func `sign-out at another endpoint sends cookie, token and origin, and 204 clears the cookie`() async {
    let t = transport()
    serveSession { _ in .init(status: 204) }
    _ = await t.checkSession(at: a, sessionId: "sid-a")
    expectEqual(t.storedCookie(origin: a.origin), "sid-a")
    let r = await t.signOut(at: a, sessionId: "sid-a")
    expectEqual(r.status, 200, "204 is a revoked session")
    expectNil(r.failure)
    let s = StubEndpointProtocol.seen.with { $0 }.last
    expectEqual(s?.method, "POST")
    expectEqual(s?.url.absoluteString, "https://a.example.test/api/reader/v1/logout")
    expectEqual(s?.cookie, "\(SessionCookie.name)=sid-a")
    expectEqual(s?.csrf, "csrf-token-1")
    expectEqual(s?.origin, "https://a.example.test")
    expectNil(t.storedCookie(origin: a.origin))
  }

  @Test func `a 401 at sign-out is already gone and clears; any other status keeps the cookie`() async {
    let t = transport()
    serveSession { _ in .init(status: 401) }
    let gone = await t.signOut(at: a, sessionId: "sid-a")
    expectEqual(gone.status, 401)
    expectNil(t.storedCookie(origin: a.origin))
    serveSession { _ in .init(status: 500) }
    let kept = await t.signOut(at: b, sessionId: "sid-b")
    expectEqual(kept.status, 500)
    expectEqual(t.storedCookie(origin: b.origin), "sid-b")
    serveSession { _ in .init(status: 403, body: json(.object(["code": .string("csrf_rejected")]))) }
    let refused = await t.signOut(at: b, sessionId: "sid-b")
    expectEqual(refused.status, 403)
    expectEqual(refused.code, "csrf_rejected")
    expectEqual(t.storedCookie(origin: b.origin), "sid-b")
  }

  @Test func `the plain routes send no CSRF token and no Origin`() async {
    let t = transport()
    serve { _ in .init() }
    _ = await t.catalogue(from: a, entitlement: .none)
    _ = await t.identity(from: a, nonce: "n9")
    _ = await t.checkSession(at: a, sessionId: "sid-a")
    for s in StubEndpointProtocol.seen.with({ $0 }) {
      expectNil(s.csrf)
      expectNil(s.origin)
    }
  }

  @Test func `a 429 is a throttle with its wait, a refusal keeps its code, and non-JSON is malformed`() async {
    let t = transport()
    serve { _ in .init(status: 429, headers: ["Retry-After": "7"]) }
    let f = await t.catalogue(from: a, entitlement: .none).failure
    expectEqual(f, .throttled(retryAfter: 7))
    serve { _ in .init(status: 403, body: json(.object(["code": .string("authorization_stale")]))) }
    let refused = await t.requestGrant(at: a, sessionId: "s", audienceInstance: "L1")
    expectEqual(refused.status, 403)
    expectEqual(refused.code, "authorization_stale")
    serve { _ in .init(body: Data("<html>".utf8)) }
    let f2 = await t.catalogue(from: a, entitlement: .none).failure
    expectEqual(f2, .malformed)
    serve { _ in .init(body: json(.object(["contract": .string("x")]))) }
    let f3 = await t.catalogue(from: a, entitlement: .none).failure
    expectEqual(f3, .malformed)
  }

  @Test func `a redirect is refused, so a cookie cannot follow it to another origin`() throws {
    let delegate = EndpointSessionDelegate(pinsFor: { _ in [] })
    let session = URLSession(configuration: URLSessionEndpointTransport.makeConfiguration())
    let from = try #require(URL(string: "https://a.example.test/api/reader/v1/session"))
    let to = try #require(URL(string: "https://b.example.test/"))
    let response = try #require(HTTPURLResponse(url: from, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": to.absoluteString]))
    let followed = Lock<URLRequest?>(URLRequest(url: to))
    delegate.urlSession(session, task: session.dataTask(with: from), willPerformHTTPRedirection: response, newRequest: URLRequest(url: to)) { next in
      followed.with { $0 = next }
    }
    expectNil(followed.with { $0 })
  }

  @Test func `a non-https origin is never requested`() async {
    let t = transport()
    let plain = EndpointRef(id: "x", origin: "http://a.example.test")
    let f = await t.catalogue(from: plain, entitlement: .none).failure
    expectEqual(f, .refused)
    expectTrue(StubEndpointProtocol.seen.with { $0 }.isEmpty)
  }

  /// Every request of the transport goes through `fetch`; its own routes are fixed, so a path outside the list is given to it here.
  private func refusals(
    _ targets: [String], at endpoint: EndpointRef
  ) async -> [ReaderAPIRouteRefusal] {
    let t = transport()
    let refused = Lock<[ReaderAPIRouteRefusal]>([])
    ReaderAPIRouteRefusalLog.observer = { one in refused.with { $0.append(one) } }
    defer { ReaderAPIRouteRefusalLog.observer = nil }
    for target in targets {
      let r = await t.fetch(endpoint, "POST", target, cookie: "sid-a", body: .object([:]), invite: Self.token, csrf: "tok-a", origin: endpoint.origin)
      expectEqual(r.failure, .refused, target)
    }
    expectTrue(StubEndpointProtocol.seen.with { $0 }.isEmpty, "nothing is sent")
    expectNil(t.storedCookie(origin: endpoint.origin), "a refused request leaves no cookie behind")
    return refused.with { $0 }
  }

  @Test func `a path outside the routes is refused before anything is sent, and reported without its query`() async {
    let outside = await refusals([
      "/internal/health?token=secret-query", "/api/reader-core/v1/x#secret-fragment", "/api/reader/v1/../../internal/x?nonce=n1",
      "/api/reader/v1/%2e%2e/x", "//c.example.test/api/reader/v1/session", "?token=secret-query",
    ], at: a)
    expectEqual(outside, [
      ReaderAPIRouteRefusal(reason: .routeNotAllowed, target: "/internal/health"),
      ReaderAPIRouteRefusal(reason: .routeNotAllowed, target: "/api/reader-core/v1/x"),
      ReaderAPIRouteRefusal(reason: .pathNotNormal, target: "/api/reader/v1/../../internal/x"),
      ReaderAPIRouteRefusal(reason: .pathNotNormal, target: "/api/reader/v1/%2e%2e/x"),
      ReaderAPIRouteRefusal(reason: .pathNotNormal, target: "//c.example.test/api/reader/v1/session"),
      ReaderAPIRouteRefusal(reason: .pathNotNormal, target: "")
    ])
    expectEqual(outside.map(\.path), [
      "/internal/health", "/api/reader-core/v1/x", "/api/reader/v1/../../internal/x", "/api/reader/v1/unreadable/x",
      "//c.example.test/api/reader/v1/session", ""
    ])
  }

  @Test func `a target that would change the host is refused`() async {
    let r = await refusals(["@c.example.test/api/reader/v1/session", ".c.example.test/api/reader/v1/session"], at: a)
    expectEqual(r.map(\.reason), [.pathNotNormal, .pathNotNormal])
  }

  @Test func `an origin that brings a path of its own is refused on an allowed route`() async {
    for origin in ["https://a.example.test/internal", "https://a.example.test/internal?x=", "https://a.example.test/internal#"] {
      let r = await refusals(["/api/reader/v1/session"], at: EndpointRef(id: "ep-a", origin: origin))
      expectEqual(r.map(\.reason), [.routeNotAllowed], origin)
    }
  }

  @Test func `a refused path that could hold a secret is not reported as it is`() {
    let secret = String(repeating: "0a1b2c3d", count: 8)
    let r = ReaderAPIRouteRefusal(reason: .routeNotAllowed, target: "/capability/\(secret)/a message/x?\(secret)")
    expectEqual(r.path, "/capability/redacted/unreadable/x")
  }

  @Test func `no request of the transport's own is refused`() async throws {
    let t = transport()
    let refused = Lock<[ReaderAPIRouteRefusal]>([])
    ReaderAPIRouteRefusalLog.observer = { one in refused.with { $0.append(one) } }
    defer { ReaderAPIRouteRefusalLog.observer = nil }
    let g = try grant()
    serveSession { url in url.path.hasSuffix("/logout") ? .init(status: 204) : .init(body: json(g.json)) }
    _ = await t.catalogue(from: b, entitlement: .none)
    _ = await t.identity(from: b, nonce: "a/../b?c#d")
    _ = await t.checkSession(at: b, sessionId: "sid-b")
    _ = await t.requestGrant(at: b, sessionId: "sid-b", audienceInstance: "L1")
    _ = await t.exchange(at: b, grant: g)
    _ = await t.signOut(at: b, sessionId: "sid-b")
    _ = await t.connectionRefused(at: b)
    expectEqual(StubEndpointProtocol.seen.with { $0 }.map(\.url.path), [
      "/.well-known/mecon/endpoints/v1/catalogue", "/.well-known/mecon/endpoints/v1/identity", "/api/reader/v1/session",
      "/api/endpoints/v1/grants", "/api/endpoints/v1/exchange", "/api/reader/v1/logout", "/.well-known/mecon/endpoints/v1/identity"
    ])
    expectEqual(refused.with { $0 }, [])
  }

  #if !(canImport(CryptoKit) && canImport(Security))
    @Test func `a pinned endpoint is refused where there is no pinning`() async {
      let t = transport(pins: { _ in ["any"] })
      let f = await t.catalogue(from: a, entitlement: .none).failure
      expectEqual(f, .refused)
      expectTrue(StubEndpointProtocol.seen.with { $0 }.isEmpty)
    }
  #endif
}

/// The pin of a `pinned_spki` endpoint, as pure functions on a fixed DER SubjectPublicKeyInfo. The handshake itself (the URLSession
/// delegate comparing a live server's key) needs a real TLS server and is not exercised here.
@Suite(.timeLimit(.minutes(1))) struct SPKIPinTests {
  /// A P-256 key made with OpenSSL for this test: its DER SPKI, and the SHA-256 of that DER computed by `openssl dgst`.
  static let spkiHex = "3059301306072a8648ce3d020106082a8648ce3d03010703420004" +
    "67b144c8ebc51f6295ea5611161f02e894a1b0fea85d352ef17770df1547db63bc0a086505858796586d55848ac63021dba4b821053cb9978fabe5605f163aa7"
  static let digestHex = "8df907aa85a1b67be94cae2b8a9aeace61f81b11a02c0c27e99a8308f3538c4d"
  static let pin = "jfkHqoWhtnvpTK4riprqzmH4GxGgLAwn6ZqDCPNTjE0"

  static func bytes(_ hex: String) -> [UInt8] {
    stride(from: 0, to: hex.count, by: 2).map { UInt8(hex[hex.index(hex.startIndex, offsetBy: $0)..<hex.index(hex.startIndex, offsetBy: $0 + 2)], radix: 16)! }
  }

  @Test func `the pin of a fixed SPKI is the base64url of its sha256, 43 characters`() {
    let spki = Self.bytes(Self.spkiHex)
    let verifier = Ed25519DiscoveryVerifier()
    expectEqual(DiscoveryEncoding.hex(verifier.sha256(spki)), Self.digestHex)
    expectEqual(SPKIPin.pin(forSPKI: spki, using: verifier), Self.pin)
    expectEqual(Self.pin.count, 43)
  }

  @Test func `the header plus the raw point rebuilds the SPKI`() {
    let spki = Self.bytes(Self.spkiHex)
    let point = Array(spki.dropFirst(26))
    expectEqual(point.count, 65)
    expectEqual(SPKIPin.spki(rawKey: point, algorithm: .ecP256), spki)
  }

  @Test func `a pin is accepted only when listed`() {
    expectTrue(SPKIPin.accepts(presented: Self.pin, listed: ["x", Self.pin]))
    expectFalse(SPKIPin.accepts(presented: Self.pin, listed: ["x"]))
    expectFalse(SPKIPin.accepts(presented: Self.pin, listed: []))
    let other = SPKIPin.pin(forSPKI: Self.bytes(Self.spkiHex).dropLast().map(\.self), using: Ed25519DiscoveryVerifier())
    expectFalse(SPKIPin.accepts(presented: other, listed: [Self.pin]))
  }

  @Test func `the client refuses a pinned endpoint whose presented pin is not listed`() async throws {
    // The transport reports the pin its TLS layer saw; the client compares it with the catalogue's list before any identity check.
    let listed = Self.pin
    let body = RealWorld.catalogueBody(root: RealWorld.genesis)
    guard case var .object(o) = body, case var .array(eps) = o["endpoints"], case var .object(e) = eps[0] else { return }
    e["tls"] = .object(["mode": .string("pinned_spki"), "pins": .array([.string(listed)])])
    eps[0] = .object(e)
    o["endpoints"] = .array(eps)
    let doc = try EndpointCatalogue(json: RealWorld.signed(.object(o), by: RealWorld.genesis))
    struct Pinned: EndpointTransport {
      var doc: EndpointCatalogue
      var presented: String
      func catalogue(from endpoint: EndpointRef, entitlement: CatalogueEntitlement) async -> EndpointReply<EndpointCatalogue> {
        .ok(doc)
      }

      func identity(from endpoint: EndpointRef, nonce: String) async -> EndpointReply<IdentityResponse> {
        guard let answer = try? IdentityAnswer(json: RealWorld.signed(RealWorld.identityBody(nonce: nonce), by: RealWorld.cloudInstance)) else { return .failed(.malformed) }
        return .ok(IdentityResponse(answer: answer, presentedPin: presented))
      }

      func checkSession(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
        .failed(.refused)
      }

      func requestGrant(at endpoint: EndpointRef, sessionId: String, audienceInstance: String) async -> EndpointReply<GrantDocument> {
        .failed(.refused)
      }

      func exchange(at endpoint: EndpointRef, grant: GrantDocument) async -> EndpointReply<ExchangedSession> {
        .failed(.refused)
      }

      func signOut(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
        .failed(.refused)
      }

      func send(to endpoint: EndpointRef, request: DiscoverySendRequest) async -> DiscoverySendReply {
        .noAnswer
      }

      func events(at endpoint: EndpointRef, sessionId: String, cursor: String?) async -> EndpointReply<EventPage> {
        .failed(.refused)
      }

      func connectionRefused(at endpoint: EndpointRef) async -> Bool {
        false
      }
    }
    let invitation = Invitation(deploymentId: RealWorld.genesis.deploymentID, bootstrap: EndpointRef(id: "ep-cloud", origin: RealWorld.cloudOrigin))
    let wrong = EndpointDiscoveryClient(kind: .native, user: "u1", transport: Pinned(doc: doc, presented: "AAAA"), verifier: Ed25519DiscoveryVerifier(), now: 0)
    _ = await wrong.enrol(invitation)
    await wrong.tick(now: 0)
    expectEqual(wrong.snapshot().refused["ep-cloud"], "pin_mismatch")
    let right = EndpointDiscoveryClient(kind: .native, user: "u1", transport: Pinned(doc: doc, presented: listed), verifier: Ed25519DiscoveryVerifier(), now: 0)
    _ = await right.enrol(invitation)
    await right.tick(now: 0)
    expectEqual(right.snapshot().status["ep-cloud"], .up)
  }
}
