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
    private var cachedSession: Session?

    /// - Parameters:
    ///   - baseURL: the API root, for example `https://reader.example.invalid/api/reader/v1`.
    ///   - origin: the `Origin` sent on state-changing requests; defaults to the base URL's origin.
    ///   - sleeper: bounds timeouts and stream idleness.
    ///   - backoffSleeper: waits between stream reconnects.
    public init(
        baseURL: URL,
        transport: any HTTPTransport,
        eventTransport: any EventStreamTransport,
        origin: String? = nil,
        requestTimeout: Duration = .seconds(30),
        sleeper: any Sleeper = SystemSleeper(),
        backoffSleeper: any Sleeper = SystemSleeper()
    ) {
        let origin = origin ?? Self.origin(of: baseURL)
        self.builder = RequestBuilder(baseURL: baseURL, origin: origin, timeout: requestTimeout)
        self.transport = transport
        self.eventTransport = eventTransport
        self.sleeper = sleeper
        self.backoffSleeper = backoffSleeper
    }

    public init(baseURL: URL, transport: some HTTPTransport & EventStreamTransport) {
        self.init(baseURL: baseURL, transport: transport, eventTransport: transport)
    }

    static func origin(of url: URL) -> String {
        var text = "\(url.scheme ?? "https")://\(url.host ?? "")"
        if let port = url.port { text += ":\(port)" }
        return text
    }

    // MARK: Session and capabilities

    /// `GET /health`. Public; needs no session and no capability.
    public func health() async throws -> Health {
        try decode(Health.self, from: try await exchange(try builder.get(["health"])))
    }

    /// `GET /session`. Refreshes the cached CSRF token and capabilities.
    @discardableResult
    public func session() async throws -> Session {
        let session = try decode(Session.self, from: try await exchange(try builder.get(["session"])))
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
        configuration: EventStreamConfiguration = EventStreamConfiguration()
    ) -> AsyncThrowingStream<StreamUpdate, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.require(.events, "streamEvents")
                    let runner = EventStreamRunner(
                        transport: eventTransport, sleeper: sleeper, backoffSleeper: backoffSleeper,
                        builder: builder, configuration: configuration)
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

    private func forgetSession() { cachedSession = nil }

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
        try decode(type, from: try await exchange(try builder.get(segments, query: query)))
    }

    private func write(segments: [String], body: Data?) async throws {
        for attempt in 0..<2 {
            if attempt > 0 || cachedSession == nil { try await session() }
            guard let token = cachedSession?.csrfToken else { throw ReaderAPIError.unauthenticated(nil) }
            do {
                _ = try await exchange(try builder.post(segments, csrfToken: token, body: body))
                return
            } catch ReaderAPIError.forbidden(let error) where attempt == 0 && error?.code == "csrf_failed" {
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
        case .keyNotFound(let key, let context): return "missing \(path(context)).\(key.stringValue)"
        case .typeMismatch(_, let context): return "wrong type at \(path(context))"
        case .valueNotFound(_, let context): return "null at \(path(context))"
        case .dataCorrupted(let context): return "invalid value at \(path(context)): \(context.debugDescription)"
        @unknown default: return "decoding failed"
        }
    }

    /// Sends one request with a bounded timeout and maps non-2xx statuses to typed errors.
    private func exchange(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let transport = self.transport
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
        guard (200..<300).contains(response.status) else {
            let error = apiError(for: response)
            if case .unauthenticated = error { cachedSession = nil }
            throw error
        }
        return response
    }
}
