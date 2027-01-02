import Foundation
import HTTPTypes
import MECONReaderClient
import OpenAPIRuntime
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif
#if canImport(Security)
  import Security
#endif
#if canImport(CryptoKit)
  import CryptoKit
#endif

/// Refuses every redirect (a redirect could carry a cookie to another origin) and, on Apple platforms, applies the pin of a
/// `pinned_spki` endpoint instead of the system trust store.
final class EndpointSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private let pinsFor: @Sendable (String) -> [String]
  private let lock = NSLock()
  private var presented: [String: String] = [:]

  init(pinsFor: @escaping @Sendable (String) -> [String]) {
    self.pinsFor = pinsFor
  }

  /// The leaf pin the last accepted pinned handshake with this origin presented.
  func presentedPin(origin: String) -> String? {
    lock.lock(); defer { lock.unlock() }
    return presented[origin]
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  #if canImport(CryptoKit) && canImport(Security)
    func urlSession(
      _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
      completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
      let space = challenge.protectionSpace
      guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust else {
        completionHandler(.performDefaultHandling, nil)
        return
      }
      let origin = "https://\(space.host)" + (space.port == 443 || space.port == 0 ? "" : ":\(space.port)")
      let listed = pinsFor(origin)
      let pin = listed.isEmpty ? nil : (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
        .flatMap { SPKIPin.spki(of: $0) }.map { SPKIPin.pin(forSPKI: $0, using: Ed25519DiscoveryVerifier()) }
      switch Self.decide(listed: listed, presented: pin) {
      case .systemTrust:
        completionHandler(.performDefaultHandling, nil)
      case .refuse:
        completionHandler(.cancelAuthenticationChallenge, nil)
      case .accept:
        lock.lock()
        presented[origin] = pin
        lock.unlock()
        completionHandler(.useCredential, URLCredential(trust: trust))
      }
    }
  #endif

  enum PinDecision: Equatable {
    /// No pin listed (`public_ca`): the system trust store decides.
    case systemTrust
    case accept
    case refuse
  }

  /// A pinned endpoint is judged by its key alone: the system store is not consulted and is never the fallback. A leaf whose key could
  /// not be read (`presented` nil) is refused.
  static func decide(listed: [String], presented: String?) -> PinDecision {
    if listed.isEmpty { return .systemTrust }
    guard let presented, SPKIPin.accepts(presented: presented, listed: listed) else { return .refuse }
    return .accept
  }
}

/// A Reader API request of the generated client, as `fetch` sends it.
private struct EndpointClientTransport: ClientTransport {
  let fetch: @Sendable (_ method: String, _ path: String, _ csrf: String?) async -> URLSessionEndpointTransport.Fetched

  func send(_ request: HTTPTypes.HTTPRequest, body _: HTTPBody?, baseURL: URL, operationID _: String) async throws
    -> (HTTPTypes.HTTPResponse, HTTPBody?) {
    let fetched = await fetch(request.method.rawValue, baseURL.path + (request.path ?? ""), request.decodedHeader("X-CSRF-Token"))
    guard case let .response(status, headers, data) = fetched else { throw URLError(.cannotConnectToHost) }
    var fields = HTTPFields()
    fields[.contentType] = headers.first { $0.key.lowercased() == "content-type" }?.value
    return (HTTPTypes.HTTPResponse(status: .init(code: status), headerFields: fields), HTTPBody(data))
  }
}

/// `EndpointTransport` over `URLSession`.
///
/// - The catalogue and identity routes carry no cookie. The one credential either carries is the invite token, in the `Mecon-Invite`
///   header of the catalogue fetch an enrolment makes; it is never logged or kept.
/// - A credential-bearing route sends its session cookie only to the origin of the endpoint it is for: cookies are kept per origin and a
///   redirect is never followed.
/// - A `pinned_spki` endpoint is accepted only when the SHA-256 of its leaf SubjectPublicKeyInfo is one of the pins `pinsFor` returns
///   for its origin, without the system store. That needs Apple's Security framework; elsewhere a pinned endpoint is refused.
/// - Not wired yet: the event stream and the send (they belong with the app's own Reader API client); they report no usable answer.
public final class URLSessionEndpointTransport: EndpointTransport, @unchecked Sendable {
  static let maxBody = 512 * 1024
  private let session: URLSession
  private let delegate: EndpointSessionDelegate
  private let pinsFor: @Sendable (String) -> [String]
  private let timeout: TimeInterval
  private let lock = NSLock()
  private var cookies: [String: String] = [:]
  /// The CSRF token of an origin's session, with the session id it belongs to (draft.3: a token is that endpoint's, sent to it only).
  private var csrfTokens: [String: (sid: String, token: String)] = [:]

  /// - Parameters:
  ///   - pinsFor: the pins the catalogue lists for an origin (`https://host[:port]`); empty for a `public_ca` endpoint.
  public convenience init(timeout: TimeInterval = 10, pinsFor: @escaping @Sendable (String) -> [String] = { _ in [] }) {
    self.init(timeout: timeout, pinsFor: pinsFor) { URLSession(configuration: Self.makeConfiguration(), delegate: $0, delegateQueue: nil) }
  }

  init(timeout: TimeInterval, pinsFor: @escaping @Sendable (String) -> [String], makeSession: (EndpointSessionDelegate) -> URLSession) {
    self.timeout = timeout
    self.pinsFor = pinsFor
    delegate = EndpointSessionDelegate(pinsFor: pinsFor)
    session = makeSession(delegate)
  }

  /// Ephemeral, no cache and no automatic cookie handling: this type sets the one cookie it may send, per origin, itself.
  static func makeConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCache = nil
    return configuration
  }

  // MARK: Routes

  public func catalogue(from endpoint: EndpointRef, entitlement: CatalogueEntitlement) async -> EndpointReply<EndpointCatalogue> {
    // The invite token goes in the Mecon-Invite header (rule inv-token), on this bootstrap fetch only. The contract names no wire
    // form for a session on this route, so a session sends nothing; the public form is what a bare request gets.
    var invite: String?
    if case let .invitation(token) = entitlement { invite = token }
    let r = await fetch(endpoint, "GET", "/.well-known/mecon/endpoints/v1/catalogue", cookie: nil, body: nil, invite: invite)
    return decode(r) { try EndpointCatalogue(json: $0) }
  }

  public func identity(from endpoint: EndpointRef, nonce: String) async -> EndpointReply<IdentityResponse> {
    guard let encoded = nonce.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) else { return .failed(.malformed) }
    let r = await fetch(endpoint, "GET", "/.well-known/mecon/endpoints/v1/identity?nonce=\(encoded)", cookie: nil, body: nil)
    return decode(r) { try IdentityResponse(answer: IdentityAnswer(json: $0), presentedPin: delegate.presentedPin(origin: endpoint.origin)) }
  }

  public func checkSession(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
    let (r, token) = await sessionCSRFToken(at: endpoint, sessionId: sessionId)
    if let token { setCSRF(token, sessionId: sessionId, origin: endpoint.origin) }
    return readerStatus(r)
  }

  /// `GET /session`: the reply, and the CSRF token of a 200 that carries a session with one.
  private func sessionCSRFToken(at endpoint: EndpointRef, sessionId: String) async -> (Fetched, String?) {
    let (reply, token) = await readerCall(at: endpoint, cookie: sessionId) { try await $0.getSession().ok.body.json.csrfToken }
    return (reply, (token ?? nil).flatMap { $0.isEmpty ? nil : $0 })
  }

  /// The CSRF token of this endpoint's session: the one held, or the one its `GET /api/reader/v1/session` gives. A failure is the
  /// reply to hand back instead of sending the write without a token.
  private func csrfToken(at endpoint: EndpointRef, sessionId: String) async -> CSRFLookup {
    if let held = heldCSRF(sessionId: sessionId, origin: endpoint.origin) { return .token(held) }
    let (r, answered) = await sessionCSRFToken(at: endpoint, sessionId: sessionId)
    guard case let .response(status, _, _) = r, status == 200 else { return .failed(r) }
    guard let token = answered else { return .failed(.failure(.malformed)) }
    setCSRF(token, sessionId: sessionId, origin: endpoint.origin)
    return .token(token)
  }

  private enum CSRFLookup {
    case token(String)
    case failed(Fetched)
  }

  private func heldCSRF(sessionId: String, origin: String) -> String? {
    lock.lock(); defer { lock.unlock() }
    guard let held = csrfTokens[origin], held.sid == sessionId else { return nil }
    return held.token
  }

  private func setCSRF(_ token: String?, sessionId: String = "", origin: String) {
    lock.lock(); defer { lock.unlock() }
    csrfTokens[origin] = token.map { (sessionId, $0) }
  }

  public func requestGrant(at endpoint: EndpointRef, sessionId: String, audienceInstance: String) async -> EndpointReply<GrantDocument> {
    let body = JSONValue.object(["audience_instance_id": .string(audienceInstance)])
    // Draft 3: the session cookie, the endpoint's own CSRF token and its own origin as Origin.
    let csrf: String
    switch await csrfToken(at: endpoint, sessionId: sessionId) {
    case let .token(t): csrf = t
    case let .failed(r):
      // A refusal of the session route is the Reader API's; anything else there is no token.
      guard case let .response(status, headers, data) = r else { return .failed(r.failure) }
      return readerRefusal(status, headers, data)
    }
    let r = await fetch(endpoint, "POST", "/api/endpoints/v1/grants", cookie: sessionId, body: body, csrf: csrf, origin: endpoint.origin)
    if case let .response(status, _, _) = r, status == 401 || status == 403 { setCSRF(nil, origin: endpoint.origin) }
    return decode(r) { try GrantDocument(json: $0) }
  }

  public func exchange(at endpoint: EndpointRef, grant: GrantDocument) async -> EndpointReply<ExchangedSession> {
    // No session exists yet: the grant in the body is the only credential.
    // No cookie and no CSRF token; Origin is the audience endpoint's own.
    let r = await fetch(endpoint, "POST", "/api/endpoints/v1/exchange", cookie: nil, body: .object(["grant": grant.json]), origin: endpoint.origin)
    guard case let .response(status, headers, data) = r else { return .failed(r.failure) }
    guard status == 200 else { return refusal(status, headers, data) }
    guard let url = URL(string: endpoint.origin),
          let cookie = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url).first(where: { $0.name == SessionCookie.name })
    else { return .failed(.malformed) }
    let expires = (try? JSONDecoder().decode(JSONValue.self, from: data))?["expires"]?.intValue ?? cookie.expiresDate.map { Int($0.timeIntervalSince1970) }
    guard let expires else { return .failed(.malformed) }
    setCookie(cookie.value, origin: endpoint.origin)
    return .ok(ExchangedSession(sid: cookie.value, expires: expires))
  }

  public func signOut(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
    let csrf: String
    switch await csrfToken(at: endpoint, sessionId: sessionId) {
    case let .token(t): csrf = t
    case let .failed(r):
      // The session is already gone at that endpoint: nothing to revoke.
      if case let .response(status, _, _) = r, status == 401 { setCookie(nil, origin: endpoint.origin); setCSRF(nil, origin: endpoint.origin) }
      return readerStatus(r)
    }
    let (r, _) = await readerCall(at: endpoint, cookie: sessionId, origin: endpoint.origin) { _ = try await $0.logout(headers: .init(xCSRFToken: csrf)) }
    // 204 revoked, 401 already gone (draft 3); 200 is accepted as before. Each clears the cookie. Anything else is kept as it was.
    if case let .response(status, _, _) = r, status == 204 {
      setCookie(nil, origin: endpoint.origin)
      setCSRF(nil, origin: endpoint.origin)
      return .ok()
    }
    let reply = readerStatus(r)
    if reply.status == 200 || reply.status == 401 {
      setCookie(nil, origin: endpoint.origin)
      setCSRF(nil, origin: endpoint.origin)
    }
    return reply
  }

  public func send(to endpoint: EndpointRef, request: DiscoverySendRequest) async -> DiscoverySendReply {
    .noAnswer
  }

  public func events(at endpoint: EndpointRef, sessionId: String, cursor: String?) async -> EndpointReply<EventPage> {
    .failed(.malformed)
  }

  public func connectionRefused(at endpoint: EndpointRef) async -> Bool {
    if case let .failure(failure) = await fetch(endpoint, "GET", "/.well-known/mecon/endpoints/v1/identity?nonce=probe0000", cookie: nil, body: nil) { return failure == .refused }
    return false
  }

  // MARK: Reader API routes

  /// One call of the generated client over `fetch`: the reply as it came, and the decoded answer when there is one.
  private func readerCall<Answer: Sendable>(
    at endpoint: EndpointRef, cookie: String, origin: String? = nil, _ call: (Client) async throws -> Answer
  ) async -> (Fetched, Answer?) {
    guard let base = DiscoveredEndpoint.readerBaseURL(origin: endpoint.origin) else { return (.failure(.refused), nil) }
    let reply = Captured<Fetched>()
    let transport = EndpointClientTransport { method, path, csrf in
      let fetched = await self.fetch(endpoint, method, path, cookie: cookie, body: nil, csrf: csrf, origin: origin)
      await reply.set(fetched)
      return fetched
    }
    // The status decides; an answer that does not decode is no answer.
    let answer = try? await call(Client(serverURL: base, transport: transport))
    return await (reply.value ?? .failure(.malformed), answer)
  }

  /// As `refusal`: the code is read on its own, so a body that lacks another member of the contract's `Error` still carries it. The
  /// callers act on it (a CSRF reset, a revoked authorization), and dropping it would hide the refusal.
  private func readerRefusal<T: Sendable>(_ status: Int, _ headers: [String: String], _ data: Data) -> EndpointReply<T> {
    refusal(status, headers, data)
  }

  private func readerStatus(_ r: Fetched) -> EndpointReply<Void> {
    guard case let .response(status, headers, data) = r else { return .failed(r.failure) }
    return status == 200 ? .ok() : readerRefusal(status, headers, data)
  }

  // MARK: Plumbing

  enum Fetched {
    case response(status: Int, headers: [String: String], data: Data)
    case failure(TransportFailure)

    var failure: TransportFailure {
      if case let .failure(f) = self { f } else { .malformed }
    }
  }

  /// The cookie this transport would send for an origin with no session id given (for tests).
  func storedCookie(origin: String) -> String? {
    lock.lock(); defer { lock.unlock() }
    return cookies[origin]
  }

  private func setCookie(_ value: String?, origin: String) {
    lock.lock(); defer { lock.unlock() }
    cookies[origin] = value
  }

  private func fetch(
    _ endpoint: EndpointRef, _ method: String, _ path: String, cookie: String?, body: JSONValue?, invite: String? = nil,
    csrf: String? = nil, origin: String? = nil
  ) async -> Fetched {
    guard endpoint.origin.hasPrefix("https://"), let url = URL(string: endpoint.origin + path) else { return .failure(.refused) }
    #if !(canImport(CryptoKit) && canImport(Security))
      if !pinsFor(endpoint.origin).isEmpty { return .failure(.refused) }
    #endif
    var request = URLRequest(url: url, timeoutInterval: timeout)
    request.httpMethod = method
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpShouldHandleCookies = false
    if let body {
      request.httpBody = Data(JCS.canonicalBytes(body))
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    if let invite {
      request.setValue(invite, forHTTPHeaderField: InvitationParser.tokenHeader)
    }
    if let csrf { request.setValue(csrf, forHTTPHeaderField: "X-CSRF-Token") }
    if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
    if let cookie {
      setCookie(cookie, origin: endpoint.origin)
      request.setValue("\(SessionCookie.name)=\(cookie)", forHTTPHeaderField: "Cookie")
    }
    do {
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse, data.count <= Self.maxBody else { return .failure(.malformed) }
      var headers: [String: String] = [:]
      for (k, v) in http.allHeaderFields {
        if let k = k as? String, let v = v as? String { headers[k] = v }
      }
      return .response(status: http.statusCode, headers: headers, data: data)
    } catch let error as URLError {
      return .failure(error.code == .timedOut ? .timeout : .refused)
    } catch {
      return .failure(.refused)
    }
  }

  private func refusal<T: Sendable>(_ status: Int, _ headers: [String: String], _ data: Data) -> EndpointReply<T> {
    if status == 429 {
      let wait = headers.first { $0.key.lowercased() == "retry-after" }.flatMap { Int($0.value) } ?? 1
      return .failed(.throttled(retryAfter: max(wait, 1)))
    }
    let json = try? JSONDecoder().decode(JSONValue.self, from: data)
    let code = json?["code"]?.stringValue ?? json?["error"]?["code"]?.stringValue ?? json?["error"]?.stringValue
    return EndpointReply(status: status, code: code)
  }

  private func decode<T: Sendable>(_ r: Fetched, _ make: (JSONValue) throws -> T) -> EndpointReply<T> {
    guard case let .response(status, headers, data) = r else { return .failed(r.failure) }
    guard status == 200 else { return refusal(status, headers, data) }
    guard let json = try? JSONDecoder().decode(JSONValue.self, from: data), let value = try? make(json) else { return .failed(.malformed) }
    return .ok(value)
  }
}
