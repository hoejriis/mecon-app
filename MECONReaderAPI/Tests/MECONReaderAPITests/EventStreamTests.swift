import Foundation
import Testing
@testable import MECONReaderAPI

@Suite(.timeLimit(.minutes(1))) struct EventStreamTests {
    private func sessionHandler(events: String = "available") -> MockTransport.Handler {
        { _ in jsonResponse(sessionData(events: events)) }
    }

    private func frames(_ ids: [String]) -> StreamScript {
        .frames(ids.map { frame($0, envelopeJSON($0)) })
    }

    @Test func testStreamsEnvelopesAndSkipsHeartbeats() async throws {
        let transport = MockTransport(
            scripts: [.frames([": heartbeat\n\n", frame("e1", envelopeJSON("e1")), ": heartbeat\n\n", frame("e2", envelopeJSON("e2", kind: "conversation"))], ends: false)],
            handler: sessionHandler())
        let result = await collect(makeClient(transport).events()) { envelopeIDs([$0]) == ["e2"] }
        expectNil(result.error)
        expectEqual(envelopeIDs(result.updates), ["e1", "e2"])
        expectEqual(result.updates.first, .connected(resumedFrom: nil))
        let request = try unwrap(transport.requests.last)
        expectEqual(request.url.path, "/api/reader/v1/events")
        expectEqual(request.header("Accept"), "text/event-stream")
        expectNil(request.header("Last-Event-ID"))
    }

    @Test func testFramesSplitAcrossChunksAndUnknownKinds() async throws {
        let text = frame("e1", envelopeJSON("e1", kind: "typing_started", resource: nil))
        let mid = text.index(text.startIndex, offsetBy: text.count / 2)
        let transport = MockTransport(scripts: [.frames([String(text[..<mid]), String(text[mid...])], ends: false)], handler: sessionHandler())
        let result = await collect(makeClient(transport).events()) { if case .envelope = $0 { true } else { false } }
        guard case .envelope(let envelope)? = result.updates.last else { return failTest("no envelope") }
        expectEqual(envelope.kind, .unknown(type: "typing_started"))
        expectNil(envelope.resourceID)
    }

    @Test func testReconnectResumesFromTheLastEventIDAfterBackoff() async throws {
        let backoff = RecordingSleeper()
        let transport = MockTransport(
            scripts: [frames(["e1", "e2"]), .frames([frame("e3", envelopeJSON("e3"))], ends: false)],
            handler: sessionHandler())
        let result = await collect(makeClient(transport, backoff: backoff).events()) { envelopeIDs([$0]) == ["e3"] }
        expectNil(result.error)
        expectEqual(envelopeIDs(result.updates), ["e1", "e2", "e3"])
        let streams = transport.requests.filter { $0.url.path.hasSuffix("/events") }
        expectEqual(streams.map { $0.header("Last-Event-ID") }, [nil, "e2"])
        expectEqual(backoff.durations, [.seconds(1)])
        expectTrue(result.updates.contains(.connected(resumedFrom: "e2")))
        expectTrue(result.updates.contains { if case .reconnecting(let attempt, let delay, _) = $0 { attempt == 1 && delay == .seconds(1) } else { false } })
    }

    @Test func testInitialResumeCursorIsSentAsLastEventID() async throws {
        let transport = MockTransport(scripts: [.frames([frame("e9", envelopeJSON("e9"))], ends: false)], handler: sessionHandler())
        _ = await collect(makeClient(transport).events(resumeFrom: "cursor_synthetic_7")) { envelopeIDs([$0]) == ["e9"] }
        expectEqual(transport.requests.last?.header("Last-Event-ID"), "cursor_synthetic_7")
    }

    @Test func testFrameWithoutIDResumesFromTheEnvelopeEventID() async throws {
        let transport = MockTransport(
            scripts: [.frames([frame(nil, envelopeJSON("evt_no_id"))]), .frames([], ends: false)], handler: sessionHandler())
        _ = await collect(makeClient(transport).events()) { if case .connected(let from) = $0 { from == "evt_no_id" } else { false } }
        expectEqual(transport.requests.last?.header("Last-Event-ID"), "evt_no_id")
    }

    @Test func testBackoffGrowsIsCappedAndResetsAfterProgress() async throws {
        let backoff = RecordingSleeper()
        let down = StreamScript.status(503, body: errorBody("unavailable", retryable: true))
        let transport = MockTransport(
            scripts: [down, down, down, down, frames(["e1"]), down, .frames([frame("e2", envelopeJSON("e2"))], ends: false)],
            handler: sessionHandler())
        var configuration = EventStreamConfiguration()
        configuration.maxBackoff = .seconds(5)
        let result = await collect(makeClient(transport, backoff: backoff).events(configuration: configuration)) { envelopeIDs([$0]) == ["e2"] }
        expectNil(result.error)
        // 1, 2, 4, capped at 5; after e1 the counter restarts at 1; then the 503 after it is the first failure of a new run (1).
        expectEqual(backoff.durations, [.seconds(1), .seconds(2), .seconds(4), .seconds(5), .seconds(1), .seconds(1)])
    }

    @Test func testGivesUpAfterTheConfiguredNumberOfConsecutiveFailures() async throws {
        let down = StreamScript.status(503, body: errorBody("unavailable", retryable: true))
        let transport = MockTransport(scripts: Array(repeating: down, count: 10), handler: sessionHandler())
        var configuration = EventStreamConfiguration()
        configuration.maxConsecutiveFailures = 3
        let backoff = RecordingSleeper()
        let result = await collect(makeClient(transport, backoff: backoff).events(configuration: configuration))
        guard case .server(let status, _)? = result.error as? ReaderAPIError else { return failTest("\(String(describing: result.error))") }
        expectEqual(status, 503)
        expectEqual(backoff.durations.count, 3)
        expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 4)
    }

    @Test func testCursorExpiredOnResumeStopsWithGoneAndDoesNotReconnect() async throws {
        let backoff = RecordingSleeper()
        let transport = MockTransport(
            scripts: [frames(["e1"]), .status(410, body: try Contract.fixture("error-410-events"))], handler: sessionHandler())
        let result = await collect(makeClient(transport, backoff: backoff).events())
        guard case .gone(let body)? = result.error as? ReaderAPIError else { return failTest("\(String(describing: result.error))") }
        expectEqual(body?.code, "cursor_expired")
        expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 2)
        expectEqual(backoff.durations, [.seconds(1)], "one backoff before the resume that was refused, none after")
    }

    @Test func testCursorExpiredOnTheVeryFirstConnect() async throws {
        let transport = MockTransport(scripts: [.status(410, body: try Contract.fixture("error-410-events"))], handler: sessionHandler())
        let result = await collect(makeClient(transport).events(resumeFrom: "old_cursor"))
        guard case .gone? = result.error as? ReaderAPIError else { return failTest() }
        expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
    }

    @Test func testUnauthenticatedStopsAtOnceAndForgetsTheSession() async throws {
        let backoff = RecordingSleeper()
        let transport = MockTransport(scripts: [.status(401, body: try Contract.fixture("error-401"))], handler: sessionHandler())
        let client = makeClient(transport, backoff: backoff)
        let result = await collect(client.events())
        guard case .unauthenticated(let body)? = result.error as? ReaderAPIError else { return failTest() }
        expectEqual(body?.code, "unauthenticated")
        expectTrue(backoff.durations.isEmpty)
        expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
        _ = try await client.capabilities()  // session is read again
        expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/session") }.count, 2)
    }

    @Test func testOtherClientErrorsDoNotReconnect() async throws {
        for status in [403, 404, 422] {
            let transport = MockTransport(scripts: [.status(status, body: errorBody("x"))], handler: sessionHandler())
            let result = await collect(makeClient(transport).events())
            expectNotNil(result.error, "\(status)")
            expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
        }
    }

    @Test func testSessionRevokedEndsTheStreamWithoutReconnecting() async throws {
        let transport = MockTransport(
            scripts: [.frames([frame("e1", envelopeJSON("e1")), frame("e2", try String(decoding: Contract.fixture("event-session-revoked"), as: UTF8.self).replacingOccurrences(of: "\n", with: "")), frame("e3", envelopeJSON("e3"))])],
            handler: sessionHandler())
        let result = await collect(makeClient(transport).events())
        expectNil(result.error)
        expectEqual(envelopeIDs(result.updates), ["e1", "evc_synthetic_0042"], "nothing after the revocation is delivered")
        expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
    }

    @Test func testRateLimitedHonoursRetryAfterAsMinimumDelay() async throws {
        let backoff = RecordingSleeper()
        let limited = StreamScript.status(429, body: errorBody("throttled", retryable: true), headers: ["Retry-After": "12"])
        let transport = MockTransport(scripts: [limited, .frames([frame("e1", envelopeJSON("e1"))], ends: false)], handler: sessionHandler())
        _ = await collect(makeClient(transport, backoff: backoff).events()) { envelopeIDs([$0]) == ["e1"] }
        expectEqual(backoff.durations, [.seconds(12)])
    }

    @Test func testServerRetryFieldSetsTheBaseDelay() async throws {
        let backoff = RecordingSleeper()
        let transport = MockTransport(
            scripts: [.frames(["retry: 3000\n", frame("e1", envelopeJSON("e1"))]), .frames([], ends: false)], handler: sessionHandler())
        _ = await collect(makeClient(transport, backoff: backoff).events()) { if case .connected(let from) = $0 { from == "e1" } else { false } }
        expectEqual(backoff.durations, [.seconds(3)])
    }

    @Test func testTransportErrorsOnOpenAreRetried() async throws {
        let backoff = RecordingSleeper()
        var failing = StreamScript(); failing.openError = URLError(.networkConnectionLost)
        let transport = MockTransport(scripts: [failing, .frames([frame("e1", envelopeJSON("e1"))], ends: false)], handler: sessionHandler())
        let result = await collect(makeClient(transport, backoff: backoff).events()) { envelopeIDs([$0]) == ["e1"] }
        expectNil(result.error)
        expectEqual(backoff.durations, [.seconds(1)])
        expectTrue(result.updates.contains { if case .reconnecting(_, _, .transport) = $0 { true } else { false } })
    }

    @Test func testMidStreamFailureReconnectsFromTheLastID() async throws {
        var broken = StreamScript.frames([frame("e1", envelopeJSON("e1"))])
        broken.failure = .transport("connection reset")
        let transport = MockTransport(scripts: [broken, .frames([frame("e2", envelopeJSON("e2"))], ends: false)], handler: sessionHandler())
        let result = await collect(makeClient(transport).events()) { envelopeIDs([$0]) == ["e2"] }
        expectNil(result.error)
        expectEqual(transport.requests.last?.header("Last-Event-ID"), "e1")
    }

    @Test func testSilentStreamIsDeadAfterTheIdleTimeoutAndReconnects() async throws {
        let transport = MockTransport(
            scripts: [.frames([], ends: false), .frames([frame("e1", envelopeJSON("e1"))], ends: false)],
            handler: sessionHandler())
        // The first connection sends nothing at all. Only the first 50 s idle watch fires (at once); connect timeouts and later idle watches wait.
        let client = makeClient(transport, sleeper: SelectiveSleeper(instantFor: .seconds(50)))
        let result = await collect(client.events()) { envelopeIDs([$0]) == ["e1"] }
        expectNil(result.error)
        expectTrue(result.updates.contains { if case .reconnecting(_, _, .timeout) = $0 { true } else { false } })
    }

    @Test func testMalformedFrameFailsClosedWithADecodingError() async throws {
        let transport = MockTransport(scripts: [.frames([frame("e1", "{\"event_id\":\"e1\"}")])], handler: sessionHandler())
        let result = await collect(makeClient(transport).events())
        guard case .decoding? = result.error as? ReaderAPIError else { return failTest("\(String(describing: result.error))") }
        expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
    }

    @Test func testUnavailableEventsCapabilityMakesNoStreamRequest() async throws {
        let transport = MockTransport(handler: sessionHandler(events: "unavailable"))
        let result = await collect(makeClient(transport).events())
        guard case .unsupportedOperation? = result.error as? ReaderAPIError else { return failTest() }
        expectTrue(transport.requests.allSatisfy { $0.url.path.hasSuffix("/session") })
    }

    @Test func testCancellingTheConsumerStopsTheStream() async throws {
        let transport = MockTransport(scripts: [.frames([frame("e1", envelopeJSON("e1"))], ends: false)], handler: sessionHandler())
        let client = makeClient(transport)
        let task = Task { await collect(client.events()) }
        await waitUntil { transport.requests.count >= 2 }
        task.cancel()
        let result = await task.value
        expectNil(result.error)
        expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
    }
}
