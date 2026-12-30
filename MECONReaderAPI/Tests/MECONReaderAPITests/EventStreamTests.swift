import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct EventStreamTests {
  private func sessionHandler(events: String = "available") -> MockTransport.Handler {
    { _ in jsonResponse(sessionData(events: events)) }
  }

  private func frames(_ ids: [String]) -> StreamScript {
    .frames(ids.map { frame($0, envelopeJSON($0)) })
  }

  @Test func `streams envelopes and skips heartbeats`() async throws {
    let transport = MockTransport(
      scripts: [.frames([": heartbeat\n\n", frame("e1", envelopeJSON("e1")), ": heartbeat\n\n", frame("e2", envelopeJSON("e2", kind: "conversation"))], ends: false)],
      handler: sessionHandler()
    )
    let result = await collect(makeClient(transport).events()) { envelopeIDs([$0]) == ["e2"] }
    expectNil(result.error)
    expectEqual(envelopeIDs(result.updates), ["e1", "e2"])
    expectEqual(result.updates.first, .connected(resumedFrom: nil))
    let request = try unwrap(transport.requests.last)
    expectEqual(request.url.path, "/api/reader/v1/events")
    expectEqual(request.header("Accept"), "text/event-stream")
    expectNil(request.header("Last-Event-ID"))
  }

  @Test func `frames split across chunks and unknown kinds`() async {
    let text = frame("e1", envelopeJSON("e1", kind: "typing_started", resource: nil))
    let mid = text.index(text.startIndex, offsetBy: text.count / 2)
    let transport = MockTransport(scripts: [.frames([String(text[..<mid]), String(text[mid...])], ends: false)], handler: sessionHandler())
    let result = await collect(makeClient(transport).events()) { if case .envelope = $0 { true } else { false } }
    guard case let .envelope(envelope)? = result.updates.last else { return failTest("no envelope") }
    expectEqual(envelope.kind, .unknown(type: "typing_started"))
    expectNil(envelope.resourceID)
  }

  @Test func `reconnect resumes from the last event ID after backoff`() async {
    let backoff = RecordingSleeper()
    let transport = MockTransport(
      scripts: [frames(["e1", "e2"]), .frames([frame("e3", envelopeJSON("e3"))], ends: false)],
      handler: sessionHandler()
    )
    let result = await collect(makeClient(transport, backoff: backoff).events()) { envelopeIDs([$0]) == ["e3"] }
    expectNil(result.error)
    expectEqual(envelopeIDs(result.updates), ["e1", "e2", "e3"])
    let streams = transport.requests.filter { $0.url.path.hasSuffix("/events") }
    expectEqual(streams.map { $0.header("Last-Event-ID") }, [nil, "e2"])
    expectEqual(backoff.durations, [.seconds(1)])
    expectTrue(result.updates.contains(.connected(resumedFrom: "e2")))
    expectTrue(result.updates.contains { if case let .reconnecting(attempt, delay, _) = $0 { attempt == 1 && delay == .seconds(1) } else { false } })
  }

  @Test func `initial resume cursor is sent as last event ID`() async {
    let transport = MockTransport(scripts: [.frames([frame("e9", envelopeJSON("e9"))], ends: false)], handler: sessionHandler())
    _ = await collect(makeClient(transport).events(resumeFrom: "cursor_synthetic_7")) { envelopeIDs([$0]) == ["e9"] }
    expectEqual(transport.requests.last?.header("Last-Event-ID"), "cursor_synthetic_7")
  }

  @Test func `frame without ID resumes from the envelope event ID`() async {
    let transport = MockTransport(
      scripts: [.frames([frame(nil, envelopeJSON("evt_no_id"))]), .frames([], ends: false)], handler: sessionHandler()
    )
    _ = await collect(makeClient(transport).events()) { if case let .connected(from) = $0 { from == "evt_no_id" } else { false } }
    expectEqual(transport.requests.last?.header("Last-Event-ID"), "evt_no_id")
  }

  @Test func `backoff grows is capped and resets after progress`() async {
    let backoff = RecordingSleeper()
    let down = StreamScript.status(503, body: errorBody("unavailable", retryable: true))
    let transport = MockTransport(
      scripts: [down, down, down, down, frames(["e1"]), down, .frames([frame("e2", envelopeJSON("e2"))], ends: false)],
      handler: sessionHandler()
    )
    var configuration = EventStreamConfiguration()
    configuration.maxBackoff = .seconds(5)
    let result = await collect(makeClient(transport, backoff: backoff).events(configuration: configuration)) { envelopeIDs([$0]) == ["e2"] }
    expectNil(result.error)
    // 1, 2, 4, capped at 5; the stream that delivered e1 ends: the counter restarts at 1; the 503 after it is
    // the second attempt of the new run (2).
    expectEqual(backoff.durations, [.seconds(1), .seconds(2), .seconds(4), .seconds(5), .seconds(1), .seconds(2)])
  }

  @Test func `after a live stream failures keep counting and the backoff grows, past the failure limit`() async {
    let backoff = RecordingSleeper()
    let down = StreamScript.status(503, body: errorBody("unavailable", retryable: true))
    let transport = MockTransport(
      scripts: [frames(["e1"])] + Array(repeating: down, count: 7) + [.frames([frame("e2", envelopeJSON("e2"))], ends: false)],
      handler: sessionHandler()
    )
    var configuration = EventStreamConfiguration()
    configuration.maxConsecutiveFailures = 3
    configuration.maxBackoff = .seconds(16)
    let result = await collect(makeClient(transport, backoff: backoff).events(configuration: configuration)) { envelopeIDs([$0]) == ["e2"] }
    expectNil(result.error, "a stream that was live waits out the outage")
    let attempts = result.updates.compactMap { update -> Int? in
      if case let .reconnecting(attempt, _, _) = update { attempt } else { nil }
    }
    expectEqual(attempts, [1, 2, 3, 4, 5, 6, 7, 8])
    expectEqual(backoff.durations, [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(16), .seconds(16), .seconds(16)])
    expectEqual(envelopeIDs(result.updates), ["e1", "e2"])
  }

  @Test func `a long outage after a live stream stays at the longest backoff`() async {
    let backoff = RecordingSleeper()
    let down = StreamScript.status(503, body: errorBody("unavailable", retryable: true))
    let transport = MockTransport(
      scripts: [frames(["e1"])] + Array(repeating: down, count: 100) + [.frames([frame("e2", envelopeJSON("e2"))], ends: false)],
      handler: sessionHandler()
    )
    var configuration = EventStreamConfiguration()
    configuration.maxBackoff = .seconds(30)
    let result = await collect(makeClient(transport, backoff: backoff).events(configuration: configuration)) { envelopeIDs([$0]) == ["e2"] }
    expectNil(result.error)
    expectEqual(backoff.durations.count, 101)
    expectEqual(backoff.durations.last, .seconds(30))
    expectTrue(backoff.durations.allSatisfy { $0 > .zero && $0 <= .seconds(30) })
  }

  @Test func `gives up after the configured number of consecutive failures`() async {
    let down = StreamScript.status(503, body: errorBody("unavailable", retryable: true))
    let transport = MockTransport(scripts: Array(repeating: down, count: 10), handler: sessionHandler())
    var configuration = EventStreamConfiguration()
    configuration.maxConsecutiveFailures = 3
    let backoff = RecordingSleeper()
    let result = await collect(makeClient(transport, backoff: backoff).events(configuration: configuration))
    guard case let .server(status, _)? = result.error as? ReaderAPIError else { return failTest("\(String(describing: result.error))") }
    expectEqual(status, 503)
    expectEqual(backoff.durations.count, 3)
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 4)
  }

  @Test func `cursor expired on resume stops with gone and does not reconnect`() async throws {
    let backoff = RecordingSleeper()
    let transport = try MockTransport(
      scripts: [frames(["e1"]), .status(410, body: Contract.fixture("error-410-events"))], handler: sessionHandler()
    )
    let result = await collect(makeClient(transport, backoff: backoff).events())
    guard case let .gone(body)? = result.error as? ReaderAPIError else { return failTest("\(String(describing: result.error))") }
    expectEqual(body?.code, "cursor_expired")
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 2)
    expectEqual(backoff.durations, [.seconds(1)], "one backoff before the resume that was refused, none after")
  }

  @Test func `cursor expired on the very first connect`() async throws {
    let transport = try MockTransport(scripts: [.status(410, body: Contract.fixture("error-410-events"))], handler: sessionHandler())
    let result = await collect(makeClient(transport).events(resumeFrom: "old_cursor"))
    guard case .gone? = result.error as? ReaderAPIError else { return failTest() }
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
  }

  @Test func `unauthenticated stops at once and forgets the session`() async throws {
    let backoff = RecordingSleeper()
    let transport = try MockTransport(scripts: [.status(401, body: Contract.fixture("error-401"))], handler: sessionHandler())
    let client = makeClient(transport, backoff: backoff)
    let result = await collect(client.events())
    guard case let .unauthenticated(body)? = result.error as? ReaderAPIError else { return failTest() }
    expectEqual(body?.code, "unauthenticated")
    expectTrue(backoff.durations.isEmpty)
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
    _ = try await client.capabilities() // session is read again
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/session") }.count, 2)
  }

  @Test func `other client errors do not reconnect`() async {
    for status in [403, 404, 422] {
      let transport = MockTransport(scripts: [.status(status, body: errorBody("x"))], handler: sessionHandler())
      let result = await collect(makeClient(transport).events())
      expectNotNil(result.error, "\(status)")
      expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
    }
  }

  @Test func `session revoked ends the stream without reconnecting`() async throws {
    let transport = try MockTransport(
      scripts: [.frames([frame("e1", envelopeJSON("e1")), frame("e2", String(decoding: Contract.fixture("event-session-revoked"), as: UTF8.self).replacingOccurrences(of: "\n", with: "")), frame("e3", envelopeJSON("e3"))])],
      handler: sessionHandler()
    )
    let result = await collect(makeClient(transport).events())
    expectNil(result.error)
    expectEqual(envelopeIDs(result.updates), ["e1", "evc_synthetic_0042"], "nothing after the revocation is delivered")
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
  }

  @Test func `rate limited honours retry after as minimum delay`() async {
    let backoff = RecordingSleeper()
    let limited = StreamScript.status(429, body: errorBody("throttled", retryable: true), headers: ["Retry-After": "12"])
    let transport = MockTransport(scripts: [limited, .frames([frame("e1", envelopeJSON("e1"))], ends: false)], handler: sessionHandler())
    _ = await collect(makeClient(transport, backoff: backoff).events()) { envelopeIDs([$0]) == ["e1"] }
    expectEqual(backoff.durations, [.seconds(12)])
  }

  @Test func `server retry field sets the base delay`() async {
    let backoff = RecordingSleeper()
    let transport = MockTransport(
      scripts: [.frames(["retry: 3000\n", frame("e1", envelopeJSON("e1"))]), .frames([], ends: false)], handler: sessionHandler()
    )
    _ = await collect(makeClient(transport, backoff: backoff).events()) { if case let .connected(from) = $0 { from == "e1" } else { false } }
    expectEqual(backoff.durations, [.seconds(3)])
  }

  @Test func `a zero server retry field still waits, and the wait grows`() async {
    let backoff = RecordingSleeper()
    let unavailable = StreamScript.status(503, body: errorBody("unavailable", retryable: true))
    let transport = MockTransport(
      scripts: [.frames(["retry: 0\n", frame("e1", envelopeJSON("e1"))]), unavailable, unavailable, unavailable,
                .frames([frame("e2", envelopeJSON("e2"))], ends: false)],
      handler: sessionHandler()
    )
    _ = await collect(makeClient(transport, backoff: backoff).events()) { envelopeIDs([$0]) == ["e2"] }
    expectEqual(backoff.durations, [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4)])
  }

  @Test func `transport errors on open are retried`() async {
    let backoff = RecordingSleeper()
    var failing = StreamScript(); failing.openError = URLError(.networkConnectionLost)
    let transport = MockTransport(scripts: [failing, .frames([frame("e1", envelopeJSON("e1"))], ends: false)], handler: sessionHandler())
    let result = await collect(makeClient(transport, backoff: backoff).events()) { envelopeIDs([$0]) == ["e1"] }
    expectNil(result.error)
    expectEqual(backoff.durations, [.seconds(1)])
    expectTrue(result.updates.contains { if case .reconnecting(_, _, .transport) = $0 { true } else { false } })
  }

  @Test func `mid stream failure reconnects from the last ID`() async {
    var broken = StreamScript.frames([frame("e1", envelopeJSON("e1"))])
    broken.failure = .transport("connection reset")
    let transport = MockTransport(scripts: [broken, .frames([frame("e2", envelopeJSON("e2"))], ends: false)], handler: sessionHandler())
    let result = await collect(makeClient(transport).events()) { envelopeIDs([$0]) == ["e2"] }
    expectNil(result.error)
    expectEqual(transport.requests.last?.header("Last-Event-ID"), "e1")
  }

  @Test func `silent stream is dead after the idle timeout and reconnects`() async {
    let transport = MockTransport(
      scripts: [.frames([], ends: false), .frames([frame("e1", envelopeJSON("e1"))], ends: false)],
      handler: sessionHandler()
    )
    // The first connection sends nothing at all. Only the first 50 s idle watch fires (at once); connect timeouts and later idle watches wait.
    let client = makeClient(transport, sleeper: SelectiveSleeper(instantFor: .seconds(50)))
    let result = await collect(client.events()) { envelopeIDs([$0]) == ["e1"] }
    expectNil(result.error)
    expectTrue(result.updates.contains { if case .reconnecting(_, _, .timeout) = $0 { true } else { false } })
  }

  @Test func `malformed frame fails closed with A decoding error`() async {
    let transport = MockTransport(scripts: [.frames([frame("e1", "{\"event_id\":\"e1\"}")])], handler: sessionHandler())
    let result = await collect(makeClient(transport).events())
    guard case .decoding? = result.error as? ReaderAPIError else { return failTest("\(String(describing: result.error))") }
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/events") }.count, 1)
  }

  @Test func `unavailable events capability makes no stream request`() async {
    let transport = MockTransport(handler: sessionHandler(events: "unavailable"))
    let result = await collect(makeClient(transport).events())
    guard case .unsupportedOperation? = result.error as? ReaderAPIError else { return failTest() }
    expectTrue(transport.requests.allSatisfy { $0.url.path.hasSuffix("/session") })
  }

  @Test func `cancelling the consumer stops the stream`() async {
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
