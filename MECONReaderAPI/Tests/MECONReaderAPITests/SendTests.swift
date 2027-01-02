import Foundation
@testable import MECONReaderAPI
import Testing

/// The send operations: `GET /send-options`, `POST /send-attempts`, `GET /send-attempts/{id}`
/// and `POST /local-send-reports`. A send is irreversible, so these tests pin what is sent,
/// what is withheld, and which failures may be followed by a repeat of the same request.
@Suite(.timeLimit(.minutes(1))) struct SendTests {
  private func router(_ routes: [String: @Sendable (HTTPRequest) -> HTTPResponse]) -> MockTransport.Handler {
    { request in
      for (suffix, handler) in routes where request.url.path.hasSuffix(suffix) {
        return handler(request)
      }
      return HTTPResponse(status: 500)
    }
  }

  private static let csrf = "csrf_synthetic_0123456789abcdef"
  private static let target = Target(kind: .contact, id: "cnt_synthetic_bob")

  private func sendSession(send: String = "available", extensions: String = "available") -> Data {
    sessionData(extra: ["send": send, "send_extensions": extensions])
  }

  private func request(scope: String? = nil, text: String = "hello") -> SendRequest {
    SendRequest(clientDraftID: "drf_synthetic_1", clientAttemptID: "att_synthetic_1",
                identityID: "idn_synthetic_alice", target: Self.target, text: text, scopeID: scope)
  }

  private func attemptJSON(id: String = "att_synthetic_1", status: String = "queued") -> Data {
    jsonData([
      "id": "sa_synthetic_1", "client_attempt_id": id, "path": "backend",
      "identity_id": "idn_synthetic_alice", "status": status,
      "status_evidence": ["accepted_at": "2030-01-01T00:00:00Z", "source": "device"],
      "created_at": "2030-01-01T00:00:00Z", "updated_at": "2030-01-01T00:00:00Z",
    ] as [String: Any])
  }

  private func body(_ request: HTTPRequest) throws -> [String: Any] {
    try unwrap(JSONSerialization.jsonObject(with: unwrap(request.body)) as? [String: Any])
  }

  // MARK: createSendAttempt

  @Test func `a send posts the contract body with the attempt id as idempotency key`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession()) },
      "/send-attempts": { _ in jsonResponse(201, self.attemptJSON()) },
    ]))
    let attempt = try await makeClient(transport).createSendAttempt(request())
    expectEqual(attempt.status, .queued)
    let post = try unwrap(transport.requests.last)
    expectEqual(post.method, .post)
    expectEqual(post.url.path, "/api/reader/v1/send-attempts")
    expectEqual(post.header("Idempotency-Key"), "att_synthetic_1")
    expectEqual(post.header("X-CSRF-Token"), Self.csrf)
    expectEqual(post.header("Origin"), "https://reader.example.invalid")
    let sent = try body(post)
    expectEqual(Set(sent.keys), ["client_draft_id", "client_attempt_id", "identity_id", "target", "content"])
    expectEqual(sent["client_attempt_id"] as? String, "att_synthetic_1")
    expectEqual(sent["client_draft_id"] as? String, "drf_synthetic_1")
    expectEqual(sent["identity_id"] as? String, "idn_synthetic_alice")
    expectEqual(sent["target"] as? [String: String], ["kind": "contact", "id": "cnt_synthetic_bob"])
    expectEqual(sent["content"] as? [String: String], ["kind": "text", "text": "hello"])
  }

  @Test func `the send body is encoded with sorted keys, so a repeat is byte for byte the same`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession()) },
      "/send-attempts": { _ in jsonResponse(201, self.attemptJSON()) },
    ]))
    _ = try await makeClient(transport).createSendAttempt(request())
    let sent = try String(decoding: unwrap(unwrap(transport.requests.last).body), as: UTF8.self)
    expectEqual(sent, #"{"client_attempt_id":"att_synthetic_1","client_draft_id":"drf_synthetic_1","#
      + #""content":{"kind":"text","text":"hello"},"identity_id":"idn_synthetic_alice","#
      + #""target":{"id":"cnt_synthetic_bob","kind":"contact"}}"#)
  }

  @Test func `a scoped send carries scope_id when send extensions are available`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession()) },
      "/send-attempts": { _ in jsonResponse(201, self.attemptJSON()) },
    ]))
    _ = try await makeClient(transport).createSendAttempt(request(scope: "scp_synthetic_regional"))
    try expectEqual(body(unwrap(transport.requests.last))["scope_id"] as? String, "scp_synthetic_regional")
  }

  @Test func `a scoped send without send extensions is refused before anything is sent`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession(extensions: "unavailable")) },
      "/send-attempts": { _ in jsonResponse(201, self.attemptJSON()) },
    ]))
    do {
      _ = try await makeClient(transport).createSendAttempt(request(scope: "scp_synthetic_regional"))
      failTest("a scope must never be dropped silently")
    } catch let ReaderAPIError.unsupportedOperation(message) {
      expectTrue(message.contains("send_extensions"), message)
    }
    expectFalse(transport.requests.contains { $0.url.path.hasSuffix("/send-attempts") })
  }

  @Test func `an unscoped send needs only the send capability`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession(extensions: "unavailable")) },
      "/send-attempts": { _ in jsonResponse(201, self.attemptJSON()) },
    ]))
    _ = try await makeClient(transport).createSendAttempt(request())
    try expectNil(body(unwrap(transport.requests.last))["scope_id"])
  }

  @Test func `sending switched off makes no request`() async throws {
    let transport = MockTransport(handler: router(["/session": { _ in jsonResponse(self.sendSession(send: "unavailable")) }]))
    do {
      _ = try await makeClient(transport).createSendAttempt(request())
      failTest()
    } catch let ReaderAPIError.unsupportedOperation(message) {
      expectTrue(message.contains("send"), message)
    }
    expectEqual(transport.requests.map(\.url.path), ["/api/reader/v1/session"])
  }

  @Test func `invalid send fields are refused locally`() async throws {
    let transport = MockTransport(handler: router(["/session": { _ in jsonResponse(self.sendSession()) }]))
    let client = makeClient(transport)
    let long = String(repeating: "a", count: 129)
    let bad: [SendRequest] = [
      request(text: ""),
      SendRequest(clientDraftID: "", clientAttemptID: "a", identityID: "i", target: Self.target, text: "t"),
      SendRequest(clientDraftID: "d", clientAttemptID: long, identityID: "i", target: Self.target, text: "t"),
      SendRequest(clientDraftID: "d", clientAttemptID: "a", identityID: "", target: Self.target, text: "t"),
      SendRequest(clientDraftID: "d", clientAttemptID: "a", identityID: "i", target: Target(kind: .channel, id: ""), text: "t"),
      request(scope: ""),
    ]
    for candidate in bad {
      do {
        _ = try await client.createSendAttempt(candidate); failTest()
      } catch ReaderAPIError.invalidArgument {}
    }
    expectEqual(transport.requests.count, 0)
    // The bounds are inclusive.
    let edge = String(repeating: "a", count: 128)
    let ok = SendRequest(clientDraftID: edge, clientAttemptID: "a", identityID: "i", target: Self.target, text: "t")
    let accepting = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession()) },
      "/send-attempts": { _ in jsonResponse(201, self.attemptJSON(id: "a")) },
    ]))
    _ = try await makeClient(accepting).createSendAttempt(ok)
  }

  @Test func `an answer for another attempt is not taken as this one`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession()) },
      "/send-attempts": { _ in jsonResponse(200, self.attemptJSON(id: "att_synthetic_other")) },
    ]))
    do {
      _ = try await makeClient(transport).createSendAttempt(request()); failTest()
    } catch let error as ReaderAPIError {
      guard case .decoding = error else { failTest("\(error)"); return }
      expectFalse(error.isDefiniteSendRefusal, "an unreadable answer may hide an attempt")
    }
  }

  @Test func `a repeat after an ambiguous failure posts the identical request`() async throws {
    let calls = Lock(0)
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession()) },
      "/send-attempts": { _ in
        calls.with { $0 += 1; return $0 } == 1
          ? jsonResponse(503, errorBody("unavailable", retryable: true))
          : jsonResponse(200, self.attemptJSON(status: "transmitted"))
      },
    ]))
    let client = makeClient(transport)
    let send = request()
    do {
      _ = try await client.createSendAttempt(send); failTest()
    } catch let error as ReaderAPIError {
      expectFalse(error.isDefiniteSendRefusal)
    }
    expectEqual(calls.with { $0 }, 1, "a 5xx is never retried automatically")
    let attempt = try await client.createSendAttempt(send)
    expectEqual(attempt.status, .transmitted)
    let posts = transport.requests.filter { $0.url.path.hasSuffix("/send-attempts") }
    expectEqual(posts.count, 2)
    expectEqual(posts[0].body, posts[1].body)
    expectEqual(posts[0].header("Idempotency-Key"), posts[1].header("Idempotency-Key"))
  }

  @Test func `a repeat is posted after sending was switched off, and a new send is not`() async throws {
    let off = Lock(false)
    let posts = Lock(0)
    let transport = MockTransport(handler: router([
      "/session": { _ in
        let state = off.with { $0 } ? "unavailable" : "available"
        return jsonResponse(self.sendSession(send: state, extensions: state))
      },
      "/send-attempts": { _ in
        posts.with { $0 += 1; return $0 } == 1
          ? jsonResponse(503, errorBody("unavailable", retryable: true))
          : jsonResponse(200, self.attemptJSON(status: "transmitted"))
      },
    ]))
    let client = makeClient(transport)
    let send = request(scope: "scp_synthetic_regional")
    do {
      _ = try await client.createSendAttempt(send); failTest()
    } catch let error as ReaderAPIError {
      expectFalse(error.isDefiniteSendRefusal)
    }
    off.with { $0 = true }
    try await client.session()

    do {
      _ = try await client.createSendAttempt(send); failTest("a new send needs the capability")
    } catch let error as ReaderAPIError {
      guard case .unsupportedOperation = error else { failTest("\(error)"); return }
      expectTrue(error.isDefiniteSendRefusal)
      expectFalse(error.isDefiniteRepeatRefusal)
    }
    expectEqual(posts.with { $0 }, 1)

    let attempt = try await client.createSendAttempt(send, repeating: true)
    expectEqual(attempt.status, .transmitted)
    let sent = transport.requests.filter { $0.url.path.hasSuffix("/send-attempts") }
    expectEqual(sent.count, 2)
    expectEqual(sent[0].body, sent[1].body)
    expectEqual(sent[0].header("Idempotency-Key"), sent[1].header("Idempotency-Key"))
  }

  @Test func `a CSRF refusal is retried once with the same key`() async throws {
    let tokens = Lock(["csrf_synthetic_OLD_OLD_OLD_", "csrf_synthetic_NEW_NEW_NEW_"])
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData(extra: ["send": "available"], csrf: tokens.with { $0.removeFirst() })) },
      "/send-attempts": { request in
        request.header("X-CSRF-Token") == "csrf_synthetic_NEW_NEW_NEW_"
          ? jsonResponse(201, self.attemptJSON()) : jsonResponse(403, errorBody("csrf_failed"))
      },
    ]))
    _ = try await makeClient(transport).createSendAttempt(request())
    let posts = transport.requests.filter { $0.url.path.hasSuffix("/send-attempts") }
    expectEqual(posts.count, 2)
    expectEqual(posts.compactMap { $0.header("Idempotency-Key") }, ["att_synthetic_1", "att_synthetic_1"])
  }

  @Test func `a revoked session ends the send as definite and forgets the session`() async throws {
    let sessions = Lock(0)
    let transport = MockTransport(handler: router([
      "/session": { _ in sessions.with { $0 += 1 }; return jsonResponse(self.sendSession()) },
      "/send-attempts": { _ in jsonResponse(401, errorBody("unauthenticated")) },
    ]))
    let client = makeClient(transport)
    do {
      _ = try await client.createSendAttempt(request()); failTest()
    } catch let error as ReaderAPIError {
      guard case .unauthenticated = error else { failTest("\(error)"); return }
      expectTrue(error.isDefiniteSendRefusal)
    }
    expectEqual(transport.requests.filter { $0.url.path.hasSuffix("/send-attempts") }.count, 1, "never retried")
    let before = sessions.with { $0 }
    _ = try? await client.createSendAttempt(request())
    expectGreater(sessions.with { $0 }, before)
  }

  @Test func `over budget carries the budget and bytes used`() async throws {
    let refusal = try Contract.fixture("send-refusal-over-budget")
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession()) },
      "/send-attempts": { _ in jsonResponse(422, refusal) },
    ]))
    do {
      _ = try await makeClient(transport).createSendAttempt(request()); failTest()
    } catch let error as ReaderAPIError {
      guard case let .overBudget(budget, used, body) = error else { failTest("\(error)"); return }
      expectEqual(budget?.maxBytes, 85)
      expectEqual(used, 93)
      expectEqual(body?.code, "over_budget")
      expectTrue(error.isDefiniteSendRefusal)
    }
  }

  @Test func `every status maps to its error`() {
    let cases: [(Int, String, (ReaderAPIError) -> Bool)] = [
      (409, "conflict", { if case .conflict = $0 { true } else { false } }),
      (409, "path_conflict", { if case .conflict = $0 { true } else { false } }),
      (422, "scope_not_available", { if case .invalidRequest = $0 { true } else { false } }),
      (422, "over_budget", { if case .overBudget = $0 { true } else { false } }),
      (403, "sending_disabled", { if case .forbidden = $0 { true } else { false } }),
    ]
    for (status, code, matches) in cases {
      let error = apiError(status: status, headers: [:], body: errorBody(code))
      expectTrue(matches(error), "\(status) \(code) → \(error)")
    }
  }

  // MARK: Definite and ambiguous

  @Test func `only 4xx answers and local refusals are definite`() {
    let definite: [ReaderAPIError] = [
      .unauthenticated(nil), .forbidden(nil), .notFound(nil), .conflict(nil), .invalidRequest(nil),
      .overBudget(budget: nil, usedBytes: nil, nil), .rateLimited(retryAfter: 5, nil),
      .unexpectedStatus(400, nil), .invalidArgument("x"), .unsupportedOperation("x"), .insecureBaseURL("x"),
    ]
    let ambiguous: [ReaderAPIError] = [
      .server(status: 500, nil), .server(status: 503, nil), .timeout, .transport("x"),
      .decoding("x"), .gone(nil), .limitExceeded(.body), .unexpectedStatus(302, nil), .unexpectedStatus(418, nil),
    ]
    for error in definite {
      expectTrue(error.isDefiniteSendRefusal, "\(error)")
    }
    for error in ambiguous {
      expectFalse(error.isDefiniteSendRefusal, "\(error)")
      expectFalse(error.isDefiniteRepeatRefusal, "\(error)")
    }
  }

  @Test func `a repeat is refused for certain only by an answer that no attempt is held`() {
    let proving: [(Int, String)] = [
      (403, "sending_disabled"), (403, "forbidden"), (404, "not_found"),
      (422, "scope_not_available"), (422, "over_budget"), (400, "invalid"),
    ]
    for (status, code) in proving {
      expectTrue(apiError(status: status, headers: [:], body: errorBody(code)).isDefiniteRepeatRefusal, "\(status) \(code)")
    }
    let unproven: [(Int, String)] = [
      (409, "conflict"), (409, "path_conflict"),
      (401, "unauthenticated"), (403, "csrf_failed"), (403, "origin_rejected"),
      (429, "throttled"), (429, "rate_limited"), (503, "unavailable"),
    ]
    for (status, code) in unproven {
      expectFalse(apiError(status: status, headers: [:], body: errorBody(code)).isDefiniteRepeatRefusal, "\(status) \(code)")
    }
    for error: ReaderAPIError in [.forbidden(nil), .unsupportedOperation("x"), .invalidArgument("x"), .insecureBaseURL("x")] {
      expectFalse(error.isDefiniteRepeatRefusal, "\(error)")
    }
  }

  // MARK: Status

  @Test func `acked on a channel reads as transmitted`() {
    expectEqual(SendStatus.acked.shown(for: .channel), .transmitted)
    expectEqual(SendStatus.acked.shown(for: .contact), .acked)
    for status in [SendStatus.queued, .dutyHeld, .transmitted, .timedOut, .failed, .unknown] {
      expectEqual(status.shown(for: .channel), status)
    }
  }

  @Test func `an unknown status value decodes as unknown, never failed`() throws {
    let decoded = try JSONDecoder().decode([SendStatus].self, from: Data(#"["exploded","duty_held","timed_out"]"#.utf8))
    expectEqual(decoded, [.unknown, .dutyHeld, .timedOut])
  }

  @Test func `only queued and held attempts are still open`() {
    expectFalse(SendStatus.queued.isFinal)
    expectFalse(SendStatus.dutyHeld.isFinal)
    for status in [SendStatus.transmitted, .acked, .timedOut, .failed, .unknown] {
      expectTrue(status.isFinal, "\(status)")
    }
  }

  @Test func `an attempt off the backend path is rejected`() throws {
    var object = try unwrap(JSONSerialization.jsonObject(with: attemptJSON()) as? [String: Any])
    object["path"] = "ble"
    try expectThrows(JSONDecoder().decode(SendAttempt.self, from: jsonData(object)))
    object["path"] = nil
    try expectThrows(JSONDecoder().decode(SendAttempt.self, from: jsonData(object)))
  }

  @Test func `fixtures decode with their evidence`() throws {
    let relayed = try JSONDecoder().decode(SendAttempt.self, from: Contract.fixture("send-attempt-relayed"))
    expectEqual(relayed.statusEvidence.relayOrigin?.label, "Hilltop repeater (synthetic)")
    expectEqual(relayed.scopeID, "scp_demo_regional")
    let unknown = try JSONDecoder().decode(SendAttempt.self, from: Contract.fixture("send-attempt-device-unknown"))
    expectEqual(unknown.status, .unknown)
    expectNil(unknown.statusEvidence.reasonCode)
  }

  @Test func `the reason code is the part before the colon`() throws {
    func evidence(_ detail: String?) throws -> SendAttempt.Evidence {
      var object: [String: Any] = ["accepted_at": "2030-01-01T00:00:00Z", "source": "device"]
      object["detail"] = detail
      return try JSONDecoder().decode(SendAttempt.Evidence.self, from: jsonData(object))
    }
    try expectEqual(evidence("contact_not_held: Bob").reasonCode, "contact_not_held")
    try expectEqual(evidence("duty_cycle_hold: Hilltop").reasonCode, "duty_cycle_hold")
    try expectNil(evidence("Device reported: unknown").reasonCode)
    try expectNil(evidence(": nothing").reasonCode)
    try expectNil(evidence("no colon").reasonCode)
    try expectNil(evidence(nil).reasonCode)
  }

  // MARK: Budget

  @Test func `the budget counts UTF-8 bytes, not characters`() throws {
    let options = try JSONDecoder().decode(SendOptions.self, from: Contract.fixture("send-options"))
    let budget = try unwrap(options.budget)
    expectEqual(budget.maxBytes, 85)
    let ascii = String(repeating: "a", count: 85)
    expectTrue(budget.fits(ascii))
    expectEqual(budget.remaining(for: ascii), 0)
    expectFalse(budget.fits(ascii + "a"))
    // 43 two-byte characters are 86 bytes: one over, though only 43 characters.
    let accented = String(repeating: "é", count: 43)
    expectEqual(budget.remaining(for: accented), -1)
    expectFalse(budget.fits(accented))
    expectFalse(budget.fits(""))
  }

  @Test func `a budget in other units is rejected`() throws {
    let good: [String: Any] = ["unit": "bytes", "encoding": "utf-8", "max_bytes": 10, "native_payload_bytes": 20,
                               "overhead": ["sender_label_bytes": 1, "scope_bytes": 1, "framing_bytes": 1]]
    try expectNoThrow(JSONDecoder().decode(SendBudget.self, from: jsonData(good)))
    for (key, value) in [("unit", "characters"), ("encoding", "utf-16")] as [(String, Any)] {
      var bad = good; bad[key] = value
      try expectThrows(JSONDecoder().decode(SendBudget.self, from: jsonData(bad)), key)
    }
    var zero = good; zero["max_bytes"] = 0
    try expectThrows(JSONDecoder().decode(SendBudget.self, from: jsonData(zero)))
    var one = good; one["max_bytes"] = 1
    try expectNoThrow(JSONDecoder().decode(SendBudget.self, from: jsonData(one)))
  }

  // MARK: sendOptions

  @Test func `send options query the identity, target and scope`() async throws {
    let options = try Contract.fixture("send-options-relay")
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession()) },
      "/send-options": { _ in jsonResponse(options) },
    ]))
    let answer = try await makeClient(transport).sendOptions(identityID: "idn_synthetic_alice", target: Self.target, scopeID: "scp 1")
    let get = try unwrap(transport.requests.last)
    expectEqual(get.method, .get)
    expectEqual(get.url.path, "/api/reader/v1/send-options")
    expectEqual(get.url.query, "identity_id=idn_synthetic_alice&target_kind=contact&target_id=cnt_synthetic_bob&scope_id=scp%201")
    expectNil(get.header("X-CSRF-Token"))
    expectNotNil(answer.paths.relay)
  }

  @Test func `send options need send extensions`() async throws {
    let transport = MockTransport(handler: router(["/session": { _ in jsonResponse(self.sendSession(extensions: "unavailable")) }]))
    do {
      _ = try await makeClient(transport).sendOptions(identityID: "i", target: Self.target); failTest()
    } catch ReaderAPIError.unsupportedOperation {}
    expectEqual(transport.requests.count, 1)
  }

  @Test func `send options without a scope omit it`() async throws {
    let options = try Contract.fixture("send-options")
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession()) },
      "/send-options": { _ in jsonResponse(options) },
    ]))
    let answer = try await makeClient(transport).sendOptions(identityID: "i", target: Target(kind: .channel, id: "c"))
    try expectEqual(unwrap(transport.requests.last).url.query, "identity_id=i&target_kind=channel&target_id=c")
    expectEqual(answer.defaultScope?.id, "scp_synthetic_regional")
    expectTrue(answer.paths.backend.isAvailable)
    expectTrue(answer.paths.direct.isPermitted)
    expectNil(answer.paths.relay)
    expectTrue(answer.scopes.contains { $0.widerThanDefault })
  }

  // MARK: Local send reports

  private func report(hash: String? = "0123456789abcdEF") -> LocalSendReport {
    LocalSendReport(clientDraftID: "drf_synthetic_2", clientAttemptID: "att_synthetic_local",
                    identityID: "idn_synthetic_alice", target: Self.target, text: "hi", packetHash: hash,
                    localPath: .ble, status: .unknown, sentAt: Date(timeIntervalSince1970: 1_893_456_000))
  }

  @Test func `a local report posts its body with the attempt id as key`() async throws {
    let record = try Contract.fixture("local-send-record")
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData(extra: ["send_extensions": "available"])) },
      "/local-send-reports": { _ in jsonResponse(201, record) },
    ]))
    let saved = try await makeClient(transport).reportLocalSend(report())
    expectEqual(saved.path, .ble)
    let post = try unwrap(transport.requests.last)
    expectEqual(post.url.path, "/api/reader/v1/local-send-reports")
    expectEqual(post.header("Idempotency-Key"), "att_synthetic_local")
    expectEqual(post.header("X-CSRF-Token"), Self.csrf)
    let sent = try body(post)
    expectEqual(sent["packet_hash"] as? String, "0123456789abcdEF")
    expectEqual(sent["local_path"] as? String, "ble")
    expectEqual(sent["status"] as? String, "unknown")
    expectEqual(sent["content"] as? [String: String], ["kind": "text", "text": "hi"])
    expectEqual(sent["sent_at"] as? String, "2030-01-01T00:00:00.000Z")
    expectNil(sent["scope_id"])
  }

  @Test func `a report does not need the send capability`() async throws {
    let record = try Contract.fixture("local-send-record")
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession(send: "unavailable")) },
      "/local-send-reports": { _ in jsonResponse(201, record) },
    ]))
    _ = try await makeClient(transport).reportLocalSend(report(hash: nil))
    try expectNil(body(unwrap(transport.requests.last))["packet_hash"])
  }

  @Test func `a report needs send extensions`() async throws {
    let transport = MockTransport(handler: router(["/session": { _ in jsonResponse(self.sendSession(extensions: "unavailable")) }]))
    do {
      _ = try await makeClient(transport).reportLocalSend(report()); failTest()
    } catch let ReaderAPIError.unsupportedOperation(message) {
      expectTrue(message.contains("send_extensions"), message)
    }
    expectEqual(transport.requests.map(\.url.path), ["/api/reader/v1/session"])
  }

  @Test func `a malformed packet hash is refused locally`() async throws {
    let transport = MockTransport(handler: router(["/session": { _ in jsonResponse(self.sendSession()) }]))
    let client = makeClient(transport)
    for hash in ["0123456789abcde", "0123456789abcdef0", "0123456789abcdeg", "0123456789abcdé", "", "0123456789ABCD-F"] {
      do {
        _ = try await client.reportLocalSend(report(hash: hash)); failTest(hash)
      } catch ReaderAPIError.invalidArgument {}
    }
    expectEqual(transport.requests.count, 0)
  }

  @Test func `a record that claims a transmission is rejected`() throws {
    var object = try unwrap(JSONSerialization.jsonObject(with: Contract.fixture("local-send-record")) as? [String: Any])
    try expectNoThrow(JSONDecoder().decode(LocalSendRecord.self, from: jsonData(object)))
    object["backend_transmissions"] = 1
    try expectThrows(JSONDecoder().decode(LocalSendRecord.self, from: jsonData(object)))
    object["backend_transmissions"] = nil
    try expectThrows(JSONDecoder().decode(LocalSendRecord.self, from: jsonData(object)))
  }

  @Test func `a record keeps its status and the message it became`() throws {
    var object = try unwrap(JSONSerialization.jsonObject(with: Contract.fixture("local-send-record")) as? [String: Any])
    for (wire, status) in [("timed_out", SendStatus.timedOut), ("a_later_status", .unknown)] {
      object["status"] = wire
      try expectEqual(JSONDecoder().decode(LocalSendRecord.self, from: jsonData(object)).status, status)
    }
    for id in ["msg_synthetic_1", nil] {
      object["message_id"] = id ?? NSNull()
      try expectEqual(JSONDecoder().decode(LocalSendRecord.self, from: jsonData(object)).messageID, id)
    }
  }

  @Test func `a record for another attempt is not taken as this one`() async throws {
    var object = try unwrap(JSONSerialization.jsonObject(with: Contract.fixture("local-send-record")) as? [String: Any])
    object["client_attempt_id"] = "att_synthetic_other"
    let other = jsonData(object)
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession()) },
      "/local-send-reports": { _ in jsonResponse(200, other) },
    ]))
    do {
      _ = try await makeClient(transport).reportLocalSend(report()); failTest()
    } catch ReaderAPIError.decoding {}
  }

  // MARK: sendAttempt

  @Test func `reading an attempt needs messaging only`() async throws {
    let transport = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.sendSession(send: "unavailable", extensions: "unavailable")) },
      "/send-attempts/sa_1": { _ in jsonResponse(self.attemptJSON(status: "acked")) },
    ]))
    let attempt = try await makeClient(transport).sendAttempt(id: "sa_1")
    expectEqual(attempt.status, .acked)
    try expectEqual(unwrap(transport.requests.last).method, .get)
  }
}
