import Foundation

/// Holds what must survive a reconnect: the last event id and the server's retry hint.
actor StreamState {
    private(set) var lastEventID: String?
    private(set) var retryHint: Duration?
    private var parser = ServerSentEventParser()
    private var progressed = false

    init(lastEventID: String?) { self.lastEventID = lastEventID }

    func beginConnection() { parser = ServerSentEventParser(); progressed = false }
    func feed(_ chunk: Data) -> [ServerSentEvent] {
        progressed = true
        let frames = parser.feed(chunk)
        if let ms = frames.last?.retryMilliseconds { retryHint = .milliseconds(ms) }
        return frames
    }
    func record(frameID: String?, envelope: EventEnvelope) { lastEventID = frameID ?? envelope.eventID }
    func madeProgress() -> Bool { progressed }
}

actor Activity {
    private var count = 0
    func bump() { count += 1 }
    var value: Int { count }
}

struct EventStreamRunner: Sendable {
    let transport: any EventStreamTransport
    let sleeper: any Sleeper
    let backoffSleeper: any Sleeper
    let builder: RequestBuilder
    let configuration: EventStreamConfiguration

    func run(resumeFrom: String?, yield: @escaping @Sendable (StreamUpdate) -> Void) async throws {
        let state = StreamState(lastEventID: resumeFrom)
        var failures = 0
        while true {
            try Task.checkCancellation()
            let resumed = await state.lastEventID
            var reason: ReaderAPIError
            var extraDelay: Duration?
            do {
                let request = try builder.events(lastEventID: resumed, connectTimeout: configuration.connectTimeout)
                let response = try await open(request)
                if !(200..<300).contains(response.status) {
                    throw apiError(status: response.status, headers: response.headers, body: await collect(response))
                }
                yield(.connected(resumedFrom: resumed))
                await state.beginConnection()
                if try await consume(response, state: state, yield: yield) { return }  // session_revoked
                // A cancelled consumer ends the byte stream too; that is not a lost connection.
                try Task.checkCancellation()
                reason = .transport("stream ended")
            } catch {
                let mapped = mapTransportError(error)
                if mapped is CancellationError { throw mapped }
                guard let api = mapped as? ReaderAPIError else { throw mapped }
                switch api {
                case .rateLimited(let retryAfter, _):
                    extraDelay = retryAfter.map { .seconds($0) }
                case .server, .timeout, .transport:
                    break
                default:
                    throw api  // 401, 403, 404, 410, 422, decoding ...: reconnecting cannot help
                }
                reason = api
            }
            failures = await state.madeProgress() ? 1 : failures + 1
            if failures > configuration.maxConsecutiveFailures { throw reason }
            var delay = (await state.retryHint ?? configuration.initialBackoff)
            for _ in 1..<max(failures, 1) { delay = delay * configuration.backoffMultiplier }
            delay = min(delay, configuration.maxBackoff)
            if let extraDelay { delay = max(delay, extraDelay) }
            yield(.reconnecting(attempt: failures, delay: delay, reason: reason))
            try await backoffSleeper.sleep(for: delay)
        }
    }

    private func open(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        let transport = self.transport
        return try await withTimeout(request.timeout, sleeper: sleeper) { try await transport.openStream(request) }
    }

    private func collect(_ response: HTTPStreamResponse) async -> Data {
        var data = Data()
        do {
            for try await chunk in response.bytes {
                data.append(chunk)
                if data.count > 65_536 { break }
            }
        } catch {}
        return data
    }

    /// Reads frames until the stream ends (false) or `session_revoked` arrives (true).
    private func consume(
        _ response: HTTPStreamResponse, state: StreamState,
        yield: @escaping @Sendable (StreamUpdate) -> Void
    ) async throws -> Bool {
        let activity = Activity()
        let idle = configuration.idleTimeout
        let sleeper = self.sleeper
        return try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                for try await chunk in response.bytes {
                    await activity.bump()
                    for frame in await state.feed(chunk) {
                        let envelope: EventEnvelope
                        do {
                            envelope = try JSONDecoder().decode(EventEnvelope.self, from: Data(frame.data.utf8))
                        } catch let error as DecodingError {
                            throw ReaderAPIError.decoding(ReaderAPIClient.describe(error))
                        }
                        await state.record(frameID: frame.id, envelope: envelope)
                        yield(.envelope(envelope))
                        if envelope.kind == .sessionRevoked { return true }
                    }
                }
                return false
            }
            group.addTask {
                while true {
                    let seen = await activity.value
                    try await sleeper.sleep(for: idle)
                    if await activity.value == seen { throw ReaderAPIError.timeout }
                }
            }
            defer { group.cancelAll() }
            return try await group.next() ?? false
        }
    }
}
