import Foundation
import MECONReaderClient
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
  let builder: RequestBuilder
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
    try await read(Health.init) { try await $0.getHealth().ok.body.json }
  }

  /// `GET /session`. Refreshes the cached CSRF token and capabilities.
  @discardableResult
  public func session() async throws -> Session {
    let session = try await read(Session.init) { try await $0.getSession().ok.body.json }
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
    try await write({ _ in }, { _ = try await $0.logout(headers: .init(xCSRFToken: $1)) })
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
    return try await read(LoginStarted.init) { try await $0.startLogin(body: .json(.init(email: trimmed))).accepted.body.json }
  }

  /// `GET /login/{request_id}`: one poll. Since draft 19 it never sets the session cookie;
  /// `approved` means the user is to be asked for the confirmation code.
  public func pollLogin(requestID: String) async throws -> LoginState {
    guard (16...128).contains(requestID.count) else {
      throw ReaderAPIError.invalidArgument("request_id must be 16...128 characters")
    }
    return try await read(LoginState.init) { try await $0.pollLogin(path: .init(requestId: requestID)).ok.body.json }
  }

  /// The characters a confirmation code is made of (no `0 1 I L O`, which are confused).
  public static let confirmationCodeAlphabet = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"
  /// The length of a confirmation code.
  public static let confirmationCodeLength = 8

  /// The code as the Backend will read it: whitespace and `-` removed, upper-cased. Returns
  /// `nil` when the result is not exactly 8 characters of the alphabet.
  public static func normalizedConfirmationCode(_ typed: String) -> String? {
    let code = String(typed.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) && $0 != "-" })
      .uppercased()
    guard code.count == confirmationCodeLength, code.allSatisfy({ confirmationCodeAlphabet.contains($0) }) else {
      return nil
    }
    return code
  }

  /// `POST /login/{request_id}/confirm`: signs in with the code the link's page showed.
  /// Pre-session (`Origin`, no CSRF token). A code that is not 8 characters of the alphabet
  /// is refused here and no request is made, so it costs no attempt. 204 returns, and the
  /// transport has stored the session cookie from it. 409 `not_approved` is `.conflict`
  /// (the link is not confirmed yet; no attempt counted); 422 `code_rejected` is
  /// `.invalidRequest` with `attemptsLeft` in the body (the fifth wrong code ends the
  /// request); 404 is `.notFound` (unknown, expired, ended or signed in already); 429 is
  /// `.rateLimited`.
  public func confirmLogin(requestID: String, code: String) async throws {
    guard (16...128).contains(requestID.count) else {
      throw ReaderAPIError.invalidArgument("request_id must be 16...128 characters")
    }
    guard let normalized = Self.normalizedConfirmationCode(code) else {
      throw ReaderAPIError.invalidArgument("code must be 8 characters from the confirmation alphabet")
    }
    try await read({ _ in }, {
      switch try await $0.confirmLogin(path: .init(requestId: requestID), body: .json(.init(code: normalized))) {
      case let .undocumented(status, _): throw ReaderAPIError.unexpectedStatus(status, nil)
      case let other: _ = try other.noContent
      }
    })
  }

  /// Polls a started login until it ends, waiting as the Backend asks (at least 500 ms
  /// between polls). On `approved` it reads `GET /session`: a session means an older
  /// Backend signed in on the poll (`.signedIn`); none means the user must type the code
  /// (`.codeRequired`). Cancel the calling task to stop waiting.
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
        do {
          return try await .signedIn(session())
        } catch ReaderAPIError.unauthenticated {
          return .codeRequired
        }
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
    try RequestBuilder.checkPage(cursor: cursor, limit: limit)
    try await require(.devices, "listDevices")
    return try await read({ try Page<Device>($0.value1, $0.value2.items) }, {
      try await $0.listDevices(query: .init(cursor: cursor, limit: limit)).ok.body.json
    })
  }

  public func identities() async throws -> Page<Identity> {
    try await require(.messaging, "listIdentities")
    return try await read({ try Page<Identity>($0.value1, $0.value2.items) }, { try await $0.listIdentities().ok.body.json })
  }

  public func conversations(cursor: String? = nil, limit: Int? = nil) async throws -> Page<Conversation> {
    try RequestBuilder.checkPage(cursor: cursor, limit: limit)
    try await require(.messaging, "listConversations")
    return try await read({ try Page<Conversation>($0.value1, $0.value2.items) }, {
      try await $0.listConversations(query: .init(cursor: cursor, limit: limit)).ok.body.json
    })
  }

  public func conversation(id: String) async throws -> Conversation {
    try await require(.messaging, "getConversation")
    return try await read(Conversation.init) { try await $0.getConversation(path: .init(conversationId: id)).ok.body.json }
  }

  public func messages(conversationID: String, cursor: String? = nil, limit: Int? = nil) async throws -> Page<Message> {
    try RequestBuilder.checkPage(cursor: cursor, limit: limit)
    try await require(.messaging, "listMessages")
    return try await read({ try Page<Message>($0.value1, $0.value2.items) }, {
      try await $0.listMessages(path: .init(conversationId: conversationID), query: .init(cursor: cursor, limit: limit)).ok.body.json
    })
  }

  /// `GET /contacts` (M2 draft).
  public func contacts(cursor: String? = nil, limit: Int? = nil) async throws -> Page<Contact> {
    try RequestBuilder.checkPage(cursor: cursor, limit: limit)
    try await require(.messaging, "listContacts")
    return try await read({ try Page<Contact>($0.value1, $0.value2.items) }, {
      try await $0.listContacts(query: .init(cursor: cursor, limit: limit)).ok.body.json
    })
  }

  /// `GET /channels` (M2 draft). Not paged: the whole list comes in one answer.
  public func channels() async throws -> Page<Channel> {
    try await require(.messaging, "listChannels")
    return try await read({ try Page<Channel>($0.value1, $0.value2.items) }, { try await $0.listChannels().ok.body.json })
  }

  // MARK: Writes

  /// `POST /conversations/{id}/read`. Sends `X-CSRF-Token` and `Origin`. On a 403
  /// `csrf_failed` it re-reads the session once and retries, as the contract says.
  public func markConversationRead(conversationID: String, upTo messageID: String) async throws {
    try await require(.messaging, "markConversationRead")
    try await write({ _ in }, {
      _ = try await $0.markConversationRead(path: .init(conversationId: conversationID), headers: .init(xCSRFToken: $1), body: .json(.init(upTo: messageID)))
    })
  }

  // MARK: Sending

  /// `GET /send-options` (chat send extensions): the budget, scopes and paths for a send as
  /// `identityID` to `target`. Reads state and sends nothing.
  public func sendOptions(identityID: String, target: Target, scopeID: String? = nil) async throws -> SendOptions {
    try Self.checkOpaqueID(identityID, "identity_id")
    try Self.checkOpaqueID(target.id, "target_id")
    if let scopeID { try Self.checkOpaqueID(scopeID, "scope_id") }
    try await require(.sendExtensions, "getSendOptions")
    let query = Operations.GetSendOptions.Input.Query(
      identityId: identityID, targetKind: target.kind == .contact ? .contact : .channel, targetId: target.id, scopeId: scopeID
    )
    return try await read(SendOptions.init) { try await $0.getSendOptions(query: query).ok.body.json }
  }

  /// `POST /send-attempts`: one Backend-path send. `Idempotency-Key` is the request's
  /// `clientAttemptID`.
  ///
  /// Nothing here retries a send. On an error, read `isDefiniteSendRefusal`: when it is
  /// false the attempt may exist, and the only safe follow-up is this call again with
  /// the same `SendRequest`, which the Backend answers with the existing attempt. A
  /// `scopeID` needs `send_extensions`; without it this throws before sending, rather than
  /// dropping the scope and sending wider than asked.
  ///
  /// Pass `repeating: true` when this exact request was posted before and its outcome is
  /// unknown. It is then posted whatever the capabilities say: the Backend answers an
  /// attempt it holds before it looks at whether sending is on, so only its answer can tell.
  /// On an error, read `isDefiniteRepeatRefusal` instead.
  public func createSendAttempt(_ request: SendRequest, repeating: Bool = false) async throws -> SendAttempt {
    try Self.checkSendFields(draft: request.clientDraftID, attempt: request.clientAttemptID,
                             identity: request.identityID, target: request.target,
                             text: request.text, scope: request.scopeID)
    if !repeating {
      try await require(.send, "createSendAttempt")
      if request.scopeID != nil { try await require(.sendExtensions, "createSendAttempt with scope_id") }
    }
    let body = try Components.Schemas.SendRequest(
      clientDraftId: request.clientDraftID, clientAttemptId: request.clientAttemptID, identityId: request.identityID,
      target: .init(kind: same(request.target.kind), id: request.target.id), content: .init(kind: .text, text: request.text), scopeId: request.scopeID
    )
    let attempt = try await write(SendAttempt.init) {
      switch try await $0.createSendAttempt(headers: .init(xCSRFToken: $1, idempotencyKey: request.clientAttemptID), body: .json(body)) {
      case let .created(answer): try answer.body.json
      case let other: try other.ok.body.json
      }
    }
    guard attempt.clientAttemptID == request.clientAttemptID else {
      throw ReaderAPIError.decoding("attempt answers another client_attempt_id")
    }
    return attempt
  }

  /// `GET /send-attempts/{id}`: the attempt and its evidenced state. Show `status.shown(for:)`,
  /// and never `unknown` or `timed_out` as failed.
  public func sendAttempt(id: String) async throws -> SendAttempt {
    try Self.checkOpaqueID(id, "attempt_id")
    try await require(.messaging, "getSendAttempt")
    return try await read(SendAttempt.init) { try await $0.getSendAttempt(path: .init(attemptId: id)).ok.body.json }
  }

  /// `POST /local-send-reports` (chat send extensions): records a send the Reader's own
  /// device made over Bluetooth or USB. The Backend transmits nothing because of it, so
  /// posting the same report again after any failure is safe.
  public func reportLocalSend(_ report: LocalSendReport) async throws -> LocalSendRecord {
    try Self.checkSendFields(draft: report.clientDraftID, attempt: report.clientAttemptID,
                             identity: report.identityID, target: report.target,
                             text: report.text, scope: report.scopeID)
    if let hash = report.packetHash {
      guard hash.utf8.count == 16, hash.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
      else { throw ReaderAPIError.invalidArgument("packet_hash must be 16 hex digits") }
    }
    try await require(.sendExtensions, "reportLocalSend")
    let body = try Components.Schemas.LocalSendReport(
      clientDraftId: report.clientDraftID, clientAttemptId: report.clientAttemptID, identityId: report.identityID,
      target: .init(kind: same(report.target.kind), id: report.target.id), content: .init(kind: .text, text: report.text), scopeId: report.scopeID,
      packetHash: report.packetHash, localPath: same(report.localPath), status: same(report.status), sentAt: Timestamp(report.sentAt)
    )
    let record = try await write(LocalSendRecord.init) {
      switch try await $0.reportLocalSend(headers: .init(xCSRFToken: $1, idempotencyKey: report.clientAttemptID), body: .json(body)) {
      case let .created(answer): try answer.body.json
      case let other: try other.ok.body.json
      }
    }
    guard record.clientAttemptID == report.clientAttemptID else {
      throw ReaderAPIError.decoding("record answers another client_attempt_id")
    }
    return record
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

  func require(_ capability: Capability, _ operation: String) async throws {
    let capabilities = try await capabilities()
    switch capabilities.state(capability) {
    case .available: return
    case .unavailable:
      throw ReaderAPIError.unsupportedOperation("\(operation): capability \(capability.rawValue) is unavailable")
    case .forbidden:
      throw ReaderAPIError.unsupportedOperation("\(operation): capability \(capability.rawValue) is forbidden for this user")
    }
  }

  /// One state-changing call of the generated client, which is given the CSRF token. The one retry is on 403 `csrf_failed`, which the Backend
  /// answers before it records anything, so it is safe for a send too.
  func write<Answer: Sendable, Model>(_ model: (Answer) throws -> Model, _ call: @Sendable (Client, _ csrfToken: String) async throws -> Answer) async throws -> Model {
    for attempt in 0..<2 {
      if attempt > 0 || cachedSession == nil { try await session() }
      guard let token = cachedSession?.csrfToken else {
        // An agent token session carries no CSRF token: this client holds the cookie only and never writes with a token.
        if cachedSession?.credential != nil { throw ReaderAPIError.unsupportedOperation("a session with an agent token cannot write") }
        throw ReaderAPIError.unauthenticated(nil)
      }
      do {
        return try await read(model) { try await call($0, token) }
      } catch let ReaderAPIError.forbidden(error) where attempt == 0 && error?.code == "csrf_failed" {
        continue
      }
    }
    throw ReaderAPIError.forbidden(nil)
  }

  static func checkOpaqueID(_ value: String, _ name: String) throws {
    guard (1...128).contains(value.count) else {
      throw ReaderAPIError.invalidArgument("\(name) must be 1 to 128 characters")
    }
  }

  private static func checkSendFields(draft: String, attempt: String, identity: String, target: Target,
                                      text: String, scope: String?) throws {
    try checkOpaqueID(draft, "client_draft_id")
    try checkOpaqueID(attempt, "client_attempt_id")
    try checkOpaqueID(identity, "identity_id")
    try checkOpaqueID(target.id, "target.id")
    if let scope { try checkOpaqueID(scope, "scope_id") }
    guard !text.isEmpty else { throw ReaderAPIError.invalidArgument("text must not be empty") }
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

  /// `perform`, reported to the exchange observer with its status and duration.
  func exchange(_ request: HTTPRequest) async throws -> HTTPResponse {
    let requestID = RequestID.make()
    var built = request
    built.headers[RequestID.header] = requestID
    let start = ContinuousClock.now
    func report(status: Int?, error: (any Error)?) {
      ReaderAPIExchangeLog.observer?(ReaderAPIExchange(
        method: built.method, path: ReaderAPIExchangeLog.path(of: built.url, under: builder.baseURL),
        status: status, duration: ContinuousClock.now - start,
        error: error as? ReaderAPIError, cancelled: error is CancellationError, requestID: requestID
      ))
    }
    do {
      let response = try await perform(built)
      report(status: response.status, error: nil)
      return response
    } catch {
      report(status: (error as? ReaderAPIError)?.httpStatus, error: error)
      throw error
    }
  }

  /// Sends one request with a bounded timeout and maps non-2xx statuses to typed errors.
  private func perform(_ built: HTTPRequest) async throws -> HTTPResponse {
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
