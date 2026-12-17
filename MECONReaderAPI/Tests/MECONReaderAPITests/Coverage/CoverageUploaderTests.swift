import Foundation
@testable import MECONReaderAPI
import Testing

private func sentIDs(_ r: CoverageHTTPRequest) -> [String] {
  ((try? JSONDecoder().decode(CoverageUploadRequest.self, from: r.body))?.observations ?? []).map(\.observationID)
}

/// Runs a hook while a request is out, to interleave a consent withdrawal with an upload.
final class HookTransport: CoverageTransport {
  let hook: Lock<(@Sendable () async throws -> Void)?> = Lock(nil)
  let count = Lock(0)
  func send(_ request: CoverageHTTPRequest) async throws -> CoverageHTTPResponse {
    count.with { $0 += 1 }
    if let h = hook.with({ $0 }) { try await h() }
    return okAnswer(for: request)
  }
}

@Suite(.timeLimit(.minutes(1))) struct CoverageUploaderTests {
  @Test func `a delivered batch leaves the outbox empty`() async throws {
    let rig = try await Rig.accepting()
    for n in 1...3 {
      try await check(rig.uploader.record(rx(n)), .queued)
    }
    try await check(rig.uploader.flush(), .delivered(accepted: 3, duplicate: 0, rejected: 0, remaining: 0))
    try await check(rig.uploader.flush(), .idle)
    check(rig.transport.count, 1)
    let sent = try unwrap(rig.transport.all.first)
    check(sent.bearer, "tok-a.example.invalid")
    check(sent.path, "/api/coverage/v1/observations")
    expectFalse(sent.description.contains("tok-"), "the credential must not appear in a description")
  }

  @Test func `no request is made without consent`() async throws {
    let rig = try await Rig.accepting(consent: false)
    try await check(rig.uploader.record(rx(1)), .notConsented)
    await check(rig.outbox.count, 0)
    try await check(rig.uploader.flush(), .blocked(.noConsent))
    check(rig.transport.count, 0)
    check(rig.credentials.askedCount, 0)
  }

  @Test func `consent switched off after queueing stops the upload at once`() async throws {
    let rig = try await Rig.accepting()
    _ = try await rig.uploader.record(rx(1))
    rig.consent.set(false)
    try await check(rig.uploader.flush(), .blocked(.noConsent))
    check(rig.transport.count, 0)
    await check(rig.outbox.count, 1)
  }

  @Test func `no request is made without a credential`() async throws {
    let rig = try await Rig(credentials: [:]) { req, _ in okAnswer(for: req) }
    _ = try await rig.uploader.record(rx(1))
    try await check(rig.uploader.flush(), .blocked(.noCredential))
    check(rig.transport.count, 0)
    rig.credentials.set(endpointA, "tok-late")
    try await check(rig.uploader.flush(), .delivered(accepted: 1, duplicate: 0, rejected: 0, remaining: 0))
    check(rig.transport.all.map(\.bearer), ["tok-late"])
  }

  @Test func `an empty credential counts as none`() async throws {
    let rig = try await Rig(credentials: [endpointA.absoluteString: ""]) { req, _ in okAnswer(for: req) }
    _ = try await rig.uploader.record(rx(1))
    try await check(rig.uploader.flush(), .blocked(.noCredential))
    check(rig.transport.count, 0)
  }

  @Test func `consent withdrawal purges the outbox and no request follows`() async throws {
    let rig = try await Rig.accepting()
    for n in 1...3 {
      _ = try await rig.uploader.record(rx(n))
    }
    try await rig.uploader.withdrawConsent()
    await check(rig.outbox.count, 0)
    try expectNil(rig.storage.load())
    try await check(rig.uploader.flush(), .blocked(.noConsent))
    try await check(rig.uploader.record(rx(9)), .notConsented)
    check(rig.transport.count, 0)
    // Consent given again: recording works again, with a clean outbox.
    await rig.uploader.grantConsent()
    try await check(rig.uploader.record(rx(9)), .queued)
    await check(rig.outbox.observationIDs, [obsID(9)])
  }

  @Test func `a withdrawal while a request is out discards the answer and leaves nothing behind`() async throws {
    let storage = MemoryStorage()
    let clock = FakeClock()
    let outbox = try await CoverageOutbox(storage: storage, sealer: TestSealer())
    let transport = HookTransport()
    let uploader = CoverageUploader(
      outbox: outbox, transport: transport, credentials: FakeCredentials([endpointA.absoluteString: "tok"]), consent: FakeConsent(true),
      clock: clock, random: FakeRandom(), configuration: CoverageUploaderConfiguration(endpoints: [endpointA])
    )
    for n in 1...3 {
      _ = try await uploader.record(rx(n))
    }
    transport.hook.with { $0 = { try await uploader.withdrawConsent() } }
    try await check(uploader.flush(), .blocked(.noConsent))
    await check(outbox.count, 0)
    await check(outbox.rejections.count, 0)
    try expectNil(storage.load())
    check(transport.count.with { $0 }, 1)
    try await check(uploader.flush(), .blocked(.noConsent))
    check(transport.count.with { $0 }, 1)
  }

  @Test func `partial acknowledgement removes accepted and duplicate items, drops rejected ones and keeps the rest`() async throws {
    let rig = try await Rig { req, _ in
      let ids = sentIDs(req)
      // 0 accepted, 1 rejected, 2 duplicate, 3 and 4 not mentioned at all.
      let results = [
        CoverageItemResult(index: 0, status: .accepted, observationID: ids[0], reason: nil, retryable: nil),
        CoverageItemResult(index: 1, status: .rejected, observationID: nil, reason: "bad_position", retryable: false),
        CoverageItemResult(index: 2, status: .duplicate, observationID: ids[2], reason: nil, retryable: nil),
      ]
      let r = CoverageUploadResult(durable: true, accepted: 1, duplicate: 1, rejected: 1, ignored: 0, results: results)
      return try CoverageHTTPResponse(status: 200, body: JSONEncoder().encode(r))
    }
    for n in 1...5 {
      _ = try await rig.uploader.record(rx(n))
    }
    try await check(rig.uploader.flush(), .delivered(accepted: 1, duplicate: 1, rejected: 1, remaining: 2))
    await check(rig.outbox.observationIDs, [obsID(4), obsID(5)])
    await check(rig.outbox.rejections.map(\.reason), ["bad_position"])
    await check(rig.outbox.rejections.map(\.observationID), [obsID(2)])
  }

  @Test func `a lost answer is retried with the identical batch after the backoff`() async throws {
    let rig = try await Rig { req, n in
      if n < 2 { throw Lost() }
      return okAnswer(for: req)
    }
    for n in 1...3 {
      _ = try await rig.uploader.record(rx(n))
    }
    let t0 = rig.clock.now()
    try await check(rig.uploader.flush(), .retryScheduled(at: t0 + 5, status: nil))
    try await check(rig.uploader.flush(), .blocked(.backingOff(until: t0 + 5)))
    check(rig.transport.count, 1)
    // Records queued meanwhile do not change the batch that is in flight.
    _ = try await rig.uploader.record(rx(4))
    rig.clock.set(t0 + 5)
    try await check(rig.uploader.flush(), .retryScheduled(at: t0 + 5 + 10, status: nil))
    rig.clock.set(t0 + 15)
    try await check(rig.uploader.flush(), .delivered(accepted: 3, duplicate: 0, rejected: 0, remaining: 1))
    let bodies = rig.transport.bodies()
    check(bodies.count, 3)
    check(bodies[0], bodies[1])
    check(bodies[1], bodies[2])
    check(rig.transport.all.map(\.idempotencyKey), Array(repeating: "\(obsID(1)).3", count: 3))
  }

  @Test func `backoff doubles up to its cap and resets after a delivery`() async throws {
    let policy = CoverageRetryPolicy(baseSeconds: 5, maxSeconds: 60, jitter: 0)
    let rig = try await Rig(retry: policy) { req, n in n < 6 ? errorResponse(503, "storage_unavailable") : okAnswer(for: req) }
    _ = try await rig.uploader.record(rx(1))
    var delays = [Int]()
    for _ in 0..<6 {
      let before = rig.clock.now()
      guard case let .retryScheduled(at, status) = try await rig.uploader.flush() else { failTest("expected a retry"); return }
      check(status, 503)
      delays.append(at - before)
      rig.clock.set(at)
    }
    check(delays, [5, 10, 20, 40, 60, 60])
    try await check(rig.uploader.flush(), .delivered(accepted: 1, duplicate: 0, rejected: 0, remaining: 0))
  }

  @Test func `jitter only shortens the delay and comes from the injected random source`() async throws {
    let policy = CoverageRetryPolicy(baseSeconds: 100, maxSeconds: 1000, jitter: 0.5)
    // A random source stuck at the top of its range: the unit value is just under 1, so the delay is cut by half.
    let rig = try await Rig(retry: policy, randomFixed: UInt64.max) { _, _ in errorResponse(503, "storage_unavailable") }
    _ = try await rig.uploader.record(rx(1))
    let t0 = rig.clock.now()
    guard case let .retryScheduled(at, _) = try await rig.uploader.flush() else { failTest("expected a retry"); return }
    check(at - t0, 50)
    let plain = try await Rig(retry: policy) { _, _ in errorResponse(503, "storage_unavailable") }
    _ = try await plain.uploader.record(rx(1))
    let t1 = plain.clock.now()
    guard case let .retryScheduled(at1, _) = try await plain.uploader.flush() else { failTest("expected a retry"); return }
    check(at1 - t1, 100)
  }

  @Test func `Retry-After is honoured on 429 and 503, and bounded`() async throws {
    let rig = try await Rig { _, n in
      switch n {
      case 0: errorResponse(429, "rate_limited", retryAfter: 30)
      case 1: errorResponse(503, "storage_unavailable", retryAfter: 7)
      default: errorResponse(503, "storage_unavailable", retryAfter: 999_999)
      }
    }
    _ = try await rig.uploader.record(rx(1))
    var t = rig.clock.now()
    try await check(rig.uploader.flush(), .retryScheduled(at: t + 30, status: 429))
    t += 30; rig.clock.set(t)
    try await check(rig.uploader.flush(), .retryScheduled(at: t + 7, status: 503))
    t += 7; rig.clock.set(t)
    try await check(rig.uploader.flush(), .retryScheduled(at: t + 3600, status: 503))
    check(rig.transport.count, 3)
    check(Set(rig.transport.bodies()).count, 1)
  }

  @Test func `a Proxy's lost-request answers are retried with the same batch`() async throws {
    for status in [502, 504, 500] {
      let code = status == 502 ? "outcome_unknown" : "upstream_timeout"
      let rig = try await Rig { _, n in n == 0 ? errorResponse(status, code) : errorResponse(200, "x") }
      _ = try await rig.uploader.record(rx(1))
      let t = rig.clock.now()
      try await check(rig.uploader.flush(), .retryScheduled(at: t + 5, status: status))
    }
  }

  @Test func `a 200 that is not durable is not an acknowledgement`() async throws {
    let rig = try await Rig { req, n in
      if n > 0 { return okAnswer(for: req) }
      let item = CoverageItemResult(index: 0, status: .accepted, observationID: obsID(1), reason: nil, retryable: nil)
      let r = CoverageUploadResult(durable: false, accepted: 1, duplicate: 0, rejected: 0, ignored: 0, results: [item])
      return try CoverageHTTPResponse(status: 200, body: JSONEncoder().encode(r))
    }
    _ = try await rig.uploader.record(rx(1))
    guard case .retryScheduled = try await rig.uploader.flush() else { failTest("expected a retry"); return }
    await check(rig.outbox.count, 1)
    // An unreadable 200 is the same.
    let rig2 = try await Rig { _, _ in CoverageHTTPResponse(status: 200, body: Data("not json".utf8)) }
    _ = try await rig2.uploader.record(rx(1))
    guard case .retryScheduled = try await rig2.uploader.flush() else { failTest("expected a retry"); return }
    await check(rig2.outbox.count, 1)
  }

  @Test func `a result that names another observation than its index is not trusted`() async throws {
    let rig = try await Rig { _, _ in
      let item = CoverageItemResult(index: 0, status: .accepted, observationID: obsID(99), reason: nil, retryable: nil)
      let r = CoverageUploadResult(durable: true, accepted: 1, duplicate: 0, rejected: 0, ignored: 0, results: [item])
      return try CoverageHTTPResponse(status: 200, body: JSONEncoder().encode(r))
    }
    _ = try await rig.uploader.record(rx(1))
    guard case .retryScheduled = try await rig.uploader.flush() else { failTest("expected a retry"); return }
    await check(rig.outbox.observationIDs, [obsID(1)])
  }

  @Test func `a failed batch goes to the next endpoint with the same identifiers and its own credential`() async throws {
    // Endpoint A stores the batch and loses the answer; endpoint B has not seen it yet and answers duplicate only
    // for what A stored (the peers have caught up).
    let storedOnA = Lock(Set<String>())
    let caughtUp = Lock(true)
    let rig = try await Rig(endpoints: [endpointA, endpointB]) { req, _ in
      if req.endpoint == endpointA {
        storedOnA.with { $0.formUnion(sentIDs(req)) }
        throw Lost()
      }
      let known = caughtUp.with { $0 } ? storedOnA.with { $0 } : []
      return okAnswer(for: req) { _, id in known.contains(id) ? .duplicate : .accepted }
    }
    for n in 1...3 {
      _ = try await rig.uploader.record(rx(n))
    }
    guard case let .retryScheduled(at, _) = try await rig.uploader.flush() else { failTest("expected a retry"); return }
    rig.clock.set(at)
    try await check(rig.uploader.flush(), .delivered(accepted: 0, duplicate: 3, rejected: 0, remaining: 0))
    check(rig.transport.all.map(\.endpoint), [endpointA, endpointB])
    check(rig.transport.all.map(\.bearer), ["tok-a.example.invalid", "tok-b.example.invalid"])
    check(rig.transport.bodies()[0], rig.transport.bodies()[1])
    await check(rig.outbox.count, 0)
  }

  @Test func `one batch is never in flight at two endpoints`() async throws {
    let rig = try await Rig(endpoints: [endpointA, endpointB]) { _, _ in errorResponse(503, "storage_unavailable") }
    _ = try await rig.uploader.record(rx(1))
    for _ in 0..<4 {
      let before = rig.transport.count
      let result = try await rig.uploader.flush()
      check(rig.transport.count - before, 1)
      if case let .retryScheduled(at, _) = result { rig.clock.set(at) }
    }
    check(rig.transport.all.map(\.endpoint), [endpointA, endpointB, endpointA, endpointB])
  }

  @Test func `an endpoint with no credential is skipped`() async throws {
    let rig = try await Rig(endpoints: [endpointA, endpointB], credentials: [endpointB.absoluteString: "tok-b"]) { req, _ in okAnswer(for: req) }
    _ = try await rig.uploader.record(rx(1))
    try await check(rig.uploader.flush(), .delivered(accepted: 1, duplicate: 0, rejected: 0, remaining: 0))
    check(rig.transport.all.map(\.endpoint), [endpointB])
  }

  /// Storage already holding `observations`, sealed as the outbox writes it. Seeding it once keeps
  /// large-queue tests fast: recording one by one re-encodes the whole queue on every record.
  private func seeded(_ observations: [CoverageObservation]) throws -> MemoryStorage {
    let entries = try observations.map { try CoverageOutbox.Entry(observation: $0, bytes: CoverageOutbox.encodedSize($0)) }
    let sealed = try TestSealer().seal(JSONEncoder().encode(CoverageOutbox.State(entries: entries)))
    let storage = MemoryStorage()
    storage.blob.with { $0 = sealed }
    return storage
  }

  @Test func `batches respect the count bound and the byte bound`() async throws {
    let limits = CoverageOutboxLimits(maxCount: 10000, maxBytes: 50_000_000)
    let rig = try await Rig(limits: limits, storage: seeded((1...450).map { rx($0) })) { req, _ in okAnswer(for: req) }
    await check(rig.outbox.count, 450)
    var delivered = 0
    for _ in 0..<5 {
      if case let .delivered(a, _, _, _) = try await rig.uploader.flush() { delivered += a }
    }
    check(delivered, 450)
    check(rig.transport.all.map { sentIDs($0).count }, [200, 200, 50])
    // Heavy records: 33 scope names of 30 bytes each.
    let names = (0..<33).map { _ in String(repeating: "a", count: 30) }
    let heavyRecords = (1...200).map { n in
      CoverageObservation(
        observationID: obsID(n), kind: .scopes, capturedAt: 1_768_762_900, position: CoveragePosition(lat: 10.3, lon: 20.3),
        scopes: CoverageScopesReport(publicKey: String(repeating: "AB", count: 32), names: names)
      )
    }
    let heavy = try await Rig(limits: limits, storage: seeded(heavyRecords)) { req, _ in okAnswer(for: req) }
    await check(heavy.outbox.count, 200)
    var rounds = 0
    while await heavy.outbox.count > 0, rounds < 10 {
      _ = try await heavy.uploader.flush(); rounds += 1
    }
    await check(heavy.outbox.count, 0)
    for body in heavy.transport.bodies() {
      expectTrue(body.count <= CoverageBounds.maxBodyBytes, "body of \(body.count) bytes")
    }
    expectGreater(heavy.transport.count, 1)
  }

  @Test func `a 413 splits the batch and a single record that is too large is dropped`() async throws {
    let rig = try await Rig { _, _ in errorResponse(413, "payload_too_large") }
    for n in 1...4 {
      _ = try await rig.uploader.record(rx(n))
    }
    try await check(rig.uploader.flush(), .batchShrunk(to: 2))
    try await check(rig.uploader.flush(), .batchShrunk(to: 1))
    try await check(rig.uploader.flush(), .delivered(accepted: 0, duplicate: 0, rejected: 1, remaining: 3))
    await check(rig.outbox.rejections.map(\.reason), ["payload_too_large"])
    check(rig.transport.all.map { sentIDs($0).count }, [4, 2, 1])
  }

  @Test func `a refused credential stops until the provider gives another`() async throws {
    let rig = try await Rig { req, _ in
      req.bearer == "new" ? okAnswer(for: req) : errorResponse(401, "credential_revoked")
    }
    _ = try await rig.uploader.record(rx(1))
    try await check(rig.uploader.flush(), .blocked(.credentialRefused(code: "credential_revoked")))
    for _ in 0..<3 {
      try await check(rig.uploader.flush(), .blocked(.credentialRefused(code: "credential_revoked")))
    }
    check(rig.transport.count, 1)
    await check(rig.outbox.count, 1)
    rig.credentials.set(endpointA, "new")
    try await check(rig.uploader.flush(), .delivered(accepted: 1, duplicate: 0, rejected: 0, remaining: 0))
  }

  @Test func `a consent refusal by the Backend stops until consent is granted again`() async throws {
    let rig = try await Rig { req, n in n == 0 ? errorResponse(403, "consent_required") : okAnswer(for: req) }
    _ = try await rig.uploader.record(rx(1))
    try await check(rig.uploader.flush(), .blocked(.consentRefusedByBackend(code: "consent_required")))
    try await check(rig.uploader.flush(), .blocked(.consentRefusedByBackend(code: "consent")))
    check(rig.transport.count, 1)
    await rig.uploader.grantConsent()
    try await check(rig.uploader.flush(), .delivered(accepted: 1, duplicate: 0, rejected: 0, remaining: 0))
  }

  @Test func `a malformed-request answer is not retried unchanged`() async throws {
    let rig = try await Rig { _, _ in errorResponse(400, "bad_request") }
    _ = try await rig.uploader.record(rx(1))
    try await check(rig.uploader.flush(), .blocked(.requestRefused(code: "bad_request")))
    try await check(rig.uploader.flush(), .blocked(.requestRefused(code: "bad_request")))
    check(rig.transport.count, 1)
    await check(rig.outbox.count, 1)
  }

  @Test func `an identifier is assigned once and stays through retries and a restart`() async throws {
    let storage = MemoryStorage()
    let rig = try await Rig(storage: storage) { _, _ in errorResponse(503, "storage_unavailable") }
    var made = [String]()
    try await check(rig.uploader.record { id in made.append(id); return rx(0).with(id: id) }, .queued)
    let id = try unwrap(made.first)
    expectTrue(CoverageValidator.isValidObservationID(id))
    guard case let .retryScheduled(at, _) = try await rig.uploader.flush() else { failTest("expected a retry"); return }
    rig.clock.set(at)
    _ = try await rig.uploader.flush()
    check(rig.transport.all.map(sentIDs), [[id], [id]])
    // A restart: a new outbox and uploader over the same storage send the same identifier.
    let again = try await Rig(storage: storage) { req, _ in okAnswer(for: req) }
    try await check(again.uploader.flush(), .delivered(accepted: 1, duplicate: 0, rejected: 0, remaining: 0))
    check(again.transport.all.map(sentIDs), [[id]])
  }

  @Test func `generated identifiers have the contract's shape and differ`() {
    let random = FakeRandom()
    let a = CoverageObservationID.make(random: random)
    let b = CoverageObservationID.make(random: random)
    expectTrue(CoverageValidator.isValidObservationID(a))
    expectTrue(CoverageValidator.isValidObservationID(b))
    expectTrue(a != b)
    expectTrue(CoverageValidator.isValidObservationID(CoverageObservationID.make(random: SystemCoverageRandom())))
    check(CoverageObservationID.make(random: FakeRandom(fixed: 0)), "n_" + String(repeating: "0", count: 32))
  }

  @Test func `a record that fails the item rules is refused locally`() async throws {
    let rig = try await Rig.accepting()
    var o = rx(1)
    o.position = CoveragePosition(lat: 0, lon: 0)
    try await check(rig.uploader.record(o), .invalid(.badPosition))
    await check(rig.outbox.count, 0)
  }

  @Test func `the contact key is removed unless the source opted in`() async throws {
    var o = rx(1)
    o.contactPrefix = "A1B2C3D4"
    let off = try await Rig(contactOptIn: false) { req, _ in okAnswer(for: req) }
    _ = try await off.uploader.record(o)
    await check(off.outbox.head(limit: 1).first?.contactPrefix, nil)
    let on = try await Rig(contactOptIn: true) { req, _ in okAnswer(for: req) }
    _ = try await on.uploader.record(o)
    await check(on.outbox.head(limit: 1).first?.contactPrefix, "A1B2C3D4")
  }
}

extension CoverageObservation {
  func with(id: String) -> CoverageObservation {
    var o = self
    o.observationID = id
    return o
  }
}
