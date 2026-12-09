import Foundation
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Typed client for the Reader API v1 read surface plus two writes
/// (`markConversationRead`, `logout`) that demonstrate CSRF handling.
///
/// The client is UI-free and holds no credentials: the session cookie lives in
/// the transport. It caches the last `Session` for its CSRF token and
/// capabilities.
public actor ReaderAPIClient {
  private let builder: RequestBuilder
  private let transport: any HTTPTransport
  private let eventTransport: any EventStreamTransport
  private let sleeper: any Sleeper
  private let backoffSleeper: any Sleeper
  private let limits: ResponseLimits
  private let baseURLError: ReaderAPIError?
  private var cachedSession: Session?
  /// The endpoint host, lowercased: what a read model is scoped by beside the user.
  public nonisolated let host: String

  /// - Parameters:
  ///   - baseURL: the API root, for example `https://reader.example.invalid/api/reader/v1`.
  ///   - origin: the `Origin` sent on state-changing requests; defaults to the base URL's origin.
  ///   - sleeper: bounds timeouts and stream idleness.
  ///   - backoffSleeper: waits between stream reconnects.
  ///   - allowInsecureLoopback: permits plain `http` for `127.0.0.1`, `::1` and `localhost` only.
  ///     Any other non-`https` base URL is refused: every request and stream then throws
  ///     `ReaderAPIError.insecureBaseURL` without touching the transport.
  ///   - limits: caps on response bodies and event-stream lines and events.
  public init(
    baseURL: URL,
    transport: any HTTPTransport,
    eventTransport: any EventStreamTransport,
    origin: String? = nil,
    requestTimeout: Duration = .seconds(30),
    sleeper: any Sleeper = SystemSleeper(),
    backoffSleeper: any Sleeper = SystemSleeper(),
    allowInsecureLoopback: Bool = false,
    limits: ResponseLimits = ResponseLimits()
  ) {
    self.limits = limits
    host = baseURL.host?.lowercased() ?? ""
    do {
      try Self.validate(baseURL: baseURL, allowInsecureLoopback: allowInsecureLoopback)
      baseURLError = nil
    } catch {
      baseURLError = error as? ReaderAPIError
    }
    let origin = origin ?? Self.origin(of: baseURL)
    self.builder = RequestBuilder(baseURL: baseURL, origin: origin, timeout: requestTimeout)
    self.transport = transport
    self.eventTransport = eventTransport
    self.sleeper = sleeper
    self.backoffSleeper = backoffSleeper
  }

  public init(
    baseURL: URL, transport: some HTTPTransport & EventStreamTransport,
    allowInsecureLoopback: Bool = false, limits: ResponseLimits = ResponseLimits()
  ) {
    self.init(
      baseURL: baseURL, transport: transport, eventTransport: transport,
      allowInsecureLoopback: allowInsecureLoopback, limits: limits
    )
  }

  /// Throws `ReaderAPIError.insecureBaseURL` unless `baseURL` is `https` with a host, or
  /// (with `allowInsecureLoopback`) `http` to `127.0.0.1`, `::1` or `localhost`.
  public static func validate(baseURL: URL, allowInsecureLoopback: Bool = false) throws {
    guard let host = baseURL.host?.lowercased(), !host.isEmpty else {
      throw ReaderAPIError.insecureBaseURL("base URL has no host")
    }
    switch baseURL.scheme?.lowercased() {
    case "https":
      return
    case "http":
      let loopback = ["127.0.0.1", "::1", "localhost"].contains(host)
      if loopback, allowInsecureLoopback { return }
      throw ReaderAPIError.insecureBaseURL(
        loopback
          ? "http is allowed for loopback only with allowInsecureLoopback"
          : "base URL must use https; http is allowed only for loopback"
      )
    default:
      throw ReaderAPIError.insecureBaseURL("base URL must use https")
    }
  }

  static func origin(of url: URL) -> String {
    var text = "\(url.scheme ?? "https")://\(url.host ?? "")"
    if let port = url.port { text += ":\(port)" }
    return text
  }

  // MARK: Session and capabilities

  /// `GET /health`. Public; needs no session and no capability.
  public func health() async throws -> Health {
    try await decode(Health.self, from: exchange(builder.get(["health"])))
  }

  /// `GET /session`. Refreshes the cached CSRF token and capabilities.
  @discardableResult
  public func session() async throws -> Session {
    let session = try await decode(Session.self, from: exchange(builder.get(["session"])))
    cachedSession = session
    return session
  }

  /// Capabilities from the cached session; reads the session first when none is cached.
  public func capabilities(refresh: Bool = false) async throws -> ReaderCapabilities {
    if refresh || cachedSession == nil { try await session() }
    guard let cachedSession else { throw ReaderAPIError.unauthenticated(nil) }
    return ReaderCapabilities(session: cachedSession)
  }

  /// `POST /logout`. Clears the cached session on success.
  public func logout() async throws {
    try await write(segments: ["logout"], body: nil)
    cachedSession = nil
  }

  // MARK: Sign-in by magic link

  /// `POST /login`. Asks the Backend to mail a one-time link to `email`. The answer is the
  /// same whether or not the address has an account, and whether or not a mail was sent.
  public func startLogin(email: String) async throws -> LoginStarted {
    let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 254, trimmed.contains("@") else {
      throw ReaderAPIError.invalidArgument("email must be an address of at most 254 characters")
    }
    let body = try JSONEncoder().encode(["email": trimmed])
    return try await decode(LoginStarted.self, from: exchange(builder.postPreSession(["login"], body: body)))
  }

  /// `GET /login/{request_id}`: one poll. On `approved` the transport has stored the
  /// session cookie from this response.
  public func pollLogin(requestID: String) async throws -> LoginState {
    guard (16...128).contains(requestID.count) else {
      throw ReaderAPIError.invalidArgument("request_id must be 16...128 characters")
    }
    return try await get(LoginState.self, ["login", requestID])
  }

  /// Polls a started login until it ends, waiting as the Backend asks (at least 500 ms
  /// between polls). On approval it reads `GET /session` and returns it. Cancel the
  /// calling task to stop waiting.
  public func waitForLogin(_ started: LoginStarted) async throws -> LoginOutcome {
    var wait = max(started.pollAfterMs, Self.minimumPollMs)
    for _ in 0..<Self.maximumPolls {
      try await backoffSleeper.sleep(for: .milliseconds(wait))
      try Task.checkCancellation()
      let state = try await pollLogin(requestID: started.requestID)
      switch state.state {
      case .pending:
        wait = max(state.pollAfterMs ?? wait, Self.minimumPollMs)
      case .approved:
        return try await .signedIn(session())
      case .delivered:
        return .approvalLost
      case .expired:
        return .expired
      }
    }
    return .expired
  }

  /// The contract's minimum poll interval.
  static let minimumPollMs = 500
  /// Upper bound on polls for one login, so a Backend that never ends a request cannot
  /// keep a client polling forever (at the minimum interval this is about an hour).
  static let maximumPolls = 7200

  // MARK: Reads

  public func devices(cursor: String? = nil, limit: Int? = nil) async throws -> Page<Device> {
    let query = try RequestBuilder.pageQuery(cursor: cursor, limit: limit)
    try await require(.devices, "listDevices")
    return try await get(Page<Device>.self, ["devices"], query)
  }

  public func identities() async throws -> Page<Identity> {
    try await require(.messaging, "listIdentities")
    return try await get(Page<Identity>.self, ["identities"])
  }

  public func conversations(cursor: String? = nil, limit: Int? = nil) async throws -> Page<Conversation> {
    let query = try RequestBuilder.pageQuery(cursor: cursor, limit: limit)
    try await require(.messaging, "listConversations")
    return try await get(Page<Conversation>.self, ["conversations"], query)
  }

  public func conversation(id: String) async throws -> Conversation {
    try await require(.messaging, "getConversation")
    return try await get(Conversation.self, ["conversations", id])
  }

  public func messages(conversationID: String, cursor: String? = nil, limit: Int? = nil) async throws -> Page<Message> {
    let query = try RequestBuilder.pageQuery(cursor: cursor, limit: limit)
    try await require(.messaging, "listMessages")
    return try await get(Page<Message>.self, ["conversations", conversationID, "messages"], query)
  }

  /// `GET /contacts` (M2 draft).
  public func contacts(cursor: String? = nil, limit: Int? = nil) async throws -> Page<Contact> {
    let query = try RequestBuilder.pageQuery(cursor: cursor, limit: limit)
    try await require(.messaging, "listContacts")
    return try await get(Page<Contact>.self, ["contacts"], query)
  }

  /// `GET /channels` (M2 draft). Not paged: the whole list comes in one answer.
  public func channels() async throws -> Page<Channel> {
    try await require(.messaging, "listChannels")
    return try await get(Page<Channel>.self, ["channels"])
  }

  // MARK: Writes

  /// `POST /conversations/{id}/read`. Sends `X-CSRF-Token` and `Origin`. On a 403
  /// `csrf_failed` it re-reads the session once and retries, as the contract says.
  public func markConversationRead(conversationID: String, upTo messageID: String) async throws {
    try await require(.messaging, "markConversationRead")
    let body = try JSONEncoder().encode(ReadRequest(upTo: messageID))
    try await write(segments: ["conversations", conversationID, "read"], body: body)
  }

  // MARK: Events

  /// `GET /events` as a stream that reconnects with backoff and resumes from the last
  /// event id. It ends normally after `session_revoked`, and throws `.gone` (cursor
  /// expired), `.unauthenticated` or another non-retryable error without reconnecting.
  /// Cancel the consuming task, or stop iterating, to close it.
  public nonisolated func events(
    resumeFrom: String? = nil,
    configuration: EventStreamConfiguration? = nil
  ) -> AsyncThrowingStream<StreamUpdate, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          // An insecure base URL fails in `require`, whose session read goes through `exchange`.
          var streamConfiguration = EventStreamConfiguration()
          streamConfiguration.limits = limits
          let effective = configuration ?? streamConfiguration
          try await self.require(.events, "streamEvents")
          let runner = EventStreamRunner(
            transport: eventTransport, sleeper: sleeper, backoffSleeper: backoffSleeper,
            builder: builder, configuration: effective
          )
          try await runner.run(resumeFrom: resumeFrom) { continuation.yield($0) }
          continuation.finish()
        } catch is CancellationError {
          continuation.finish()
        } catch {
          if case ReaderAPIError.unauthenticated = error { await self.forgetSession() }
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  // MARK: Internals

  private func forgetSession() {
    cachedSession = nil
  }

  private func require(_ capability: Capability, _ operation: String) async throws {
    let capabilities = try await capabilities()
    switch capabilities.state(capability) {
    case .available: return
    case .unavailable:
      throw ReaderAPIError.unsupportedOperation("\(operation): capability \(capability.rawValue) is unavailable")
    case .forbidden:
      throw ReaderAPIError.unsupportedOperation("\(operation): capability \(capability.rawValue) is forbidden for this user")
    }
  }

  private func get<T: Decodable>(_ type: T.Type, _ segments: [String], _ query: [(String, String)] = []) async throws -> T {
    try await decode(type, from: exchange(builder.get(segments, query: query)))
  }

  private func write(segments: [String], body: Data?) async throws {
    for attempt in 0..<2 {
      if attempt > 0 || cachedSession == nil { try await session() }
      guard let token = cachedSession?.csrfToken else { throw ReaderAPIError.unauthenticated(nil) }
      do {
        _ = try await exchange(builder.post(segments, csrfToken: token, body: body))
        return
      } catch let ReaderAPIError.forbidden(error) where attempt == 0 && error?.code == "csrf_failed" {
        continue
      }
    }
  }

  private func decode<T: Decodable>(_ type: T.Type, from response: HTTPResponse) throws -> T {
    do {
      return try JSONDecoder().decode(type, from: response.body)
    } catch let error as DecodingError {
      throw ReaderAPIError.decoding(Self.describe(error))
    } catch {
      throw ReaderAPIError.decoding(String(describing: error))
    }
  }

  static func describe(_ error: DecodingError) -> String {
    func path(_ context: DecodingError.Context) -> String {
      context.codingPath.map(\.stringValue).joined(separator: ".")
    }
    switch error {
    case let .keyNotFound(key, context): return "missing \(path(context)).\(key.stringValue)"
    case let .typeMismatch(_, context): return "wrong type at \(path(context))"
    case let .valueNotFound(_, context): return "null at \(path(context))"
    case let .dataCorrupted(context): return "invalid value at \(path(context)): \(context.debugDescription)"
    @unknown default: return "decoding failed"
    }
  }

  /// Sends one request with a bounded timeout and maps non-2xx statuses to typed errors.
  private func exchange(_ built: HTTPRequest) async throws -> HTTPResponse {
    if let baseURLError { throw baseURLError }
    try Task.checkCancellation()
    let transport = self.transport
    var capped = built
    capped.maxResponseBytes = limits.maxBodyBytes
    let request = capped
    let response: HTTPResponse
    do {
      response = try await withTimeout(request.timeout, sleeper: sleeper) {
        try await transport.send(request)
      }
    } catch {
      let mapped = mapTransportError(error)
      if case ReaderAPIError.unauthenticated = mapped { cachedSession = nil }
      throw mapped
    }
    try Task.checkCancellation()
    if response.body.count > limits.maxBodyBytes { throw ReaderAPIError.limitExceeded(.body) }
    guard (200..<300).contains(response.status) else {
      let error = apiError(for: response)
      if case .unauthenticated = error { cachedSession = nil }
      throw error
    }
    return response
  }
}
