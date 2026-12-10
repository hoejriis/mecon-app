import Foundation
@testable import MECONReaderAPI
import Testing

/// Which of the contract's rules (rules.json) concern a native client, and which only a Backend can keep.
enum CoverageRuleScope {
  /// The client keeps these, or must react to the Backend keeping them. Each has a test named `rule <id>: ...`.
  static let client: Set<String> = [
    "cred-required", "cred-kind", "cred-revocation", "consent", "attribution", "isolation", "batch-bound", "batch-shape",
    "partial-acceptance", "durable-ack", "backpressure", "dedup", "offline-replay", "no-content", "native-strict",
    "heard-repeats", "altitude", "measurements", "discovery", "scopes", "attribution-fields", "contact-opt-in",
  ]
  /// Decided on the Backend: the compatibility route, federation, retention, credential creation, consent records,
  /// evidence classes and who reads what. Nothing a native client does or checks.
  static let serverOnly: Set<String> = [
    "adapter-envelope", "adapter-stable-id", "adapter-fields", "evidence", "fed-credential", "fed-chunked", "fed-cursor",
    "fed-convergence", "fed-tombstone", "fed-source-retire", "fed-retention", "fed-conflict", "retention-max",
    "tombstone-retention", "cred-scope", "consent-record", "read-access",
  ]
}

private let now = 1_768_770_000

private func valid(_ o: CoverageObservation) -> CoverageRejection? {
  CoverageValidator.validate(o, now: now)
}

private func obs(_ kind: CoverageKind, _ edit: (inout CoverageObservation) -> Void = { _ in }) -> CoverageObservation {
  var o = CoverageObservation(observationID: obsID(1), kind: kind, capturedAt: 1_768_762_900, position: CoveragePosition(lat: 10.3, lon: 20.3))
  switch kind {
  case .tx, .rx: o.heard = [CoverageHeard(repeaterID: "4E", idBytes: 1, snrDb: 5)]
  case .disc: o.noneHeard = true
  case .trace: o.node = CoverageNode(repeaterID: "4E", idBytes: 1)
  case .defer_: o.held = .tx
  case .scopes: o.scopes = CoverageScopesReport(publicKey: String(repeating: "AB", count: 32), names: ["*", "alpha"])
  }
  edit(&o)
  return o
}

@Suite(.timeLimit(.minutes(1))) struct CoverageRuleTests {
  @Test func `every rule of the contract is classified exactly once`() throws {
    let ids = try Set(CoverageContract.rules().map(\.id))
    expectEqual(CoverageRuleScope.client.union(CoverageRuleScope.serverOnly), ids)
    expectTrue(CoverageRuleScope.client.isDisjoint(with: CoverageRuleScope.serverOnly))
    expectEqual(CoverageRuleScope.client.count, 22)
    expectEqual(CoverageRuleScope.serverOnly.count, 17)
  }

  @Test func `every client rule has a test that names it`() throws {
    let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    var source = ""
    for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix("Tests.swift") && name != "CoveragePinTests.swift" {
      source += try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }
    for id in CoverageRuleScope.client.sorted() {
      expectTrue(source.contains("`rule \(id):"), "no test named for rule \(id)")
    }
  }

  // MARK: Credentials and consent

  @Test
  func `rule cred-required: without a credential nothing is sent, and a 401 stops the retries`() async throws {
    let none = try await Rig(credentials: [:]) { req, _ in okAnswer(for: req) }
    _ = try await none.uploader.record(rx(1))
    try await check(none.uploader.flush(), .blocked(.noCredential))
    check(none.transport.count, 0)
    let refused = try await Rig { _, _ in errorResponse(401, "unauthenticated") }
    _ = try await refused.uploader.record(rx(1))
    for _ in 0..<3 {
      _ = try await refused.uploader.flush()
    }
    check(refused.transport.count, 1)
  }

  @Test
  func `rule cred-kind: a wrong_credential_kind answer is a refused credential, not retried`() async throws {
    let rig = try await Rig { _, _ in errorResponse(403, "wrong_credential_kind") }
    _ = try await rig.uploader.record(rx(1))
    try await check(rig.uploader.flush(), .blocked(.credentialRefused(code: "wrong_credential_kind")))
    _ = try await rig.uploader.flush()
    check(rig.transport.count, 1)
    check(rig.transport.all.first?.path, CoverageBounds.nativePath)
  }

  @Test
  func `rule cred-revocation: a revoked credential is never retried and the queued data stays`() async throws {
    let rig = try await Rig { _, _ in errorResponse(401, "credential_revoked") }
    for n in 1...3 {
      _ = try await rig.uploader.record(rx(n))
    }
    for _ in 0..<5 {
      _ = try await rig.uploader.flush()
    }
    check(rig.transport.count, 1)
    await check(rig.outbox.count, 3)
  }

  @Test
  func `rule consent: no request without consent, a Backend consent refusal stops the upload, withdrawal purges`() async throws {
    let rig = try await Rig.accepting(consent: false)
    try await check(rig.uploader.record(rx(1)), .notConsented)
    try await check(rig.uploader.flush(), .blocked(.noConsent))
    check(rig.transport.count, 0)
    let refused = try await Rig { _, _ in errorResponse(403, "consent_withdrawn") }
    _ = try await refused.uploader.record(rx(1))
    _ = try await refused.uploader.flush()
    _ = try await refused.uploader.flush()
    check(refused.transport.count, 1)
    let live = try await Rig.accepting()
    _ = try await live.uploader.record(rx(1))
    try await live.uploader.withdrawConsent()
    await check(live.outbox.count, 0)
    try await check(live.uploader.flush(), .blocked(.noConsent))
    check(live.transport.count, 0)
  }

  @Test
  func `rule attribution: a client cannot name a source; the request carries no source, origin or evidence`() throws {
    var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rx(1))) as? [String: Any] ?? [:]
    json["source_id"] = "src_aaaa000000000001"
    try expectThrows(CoverageObservation.decodeStrict(JSONSerialization.data(withJSONObject: json)))
    let body = try CoverageUploader.encode(CoverageUploadRequest(observations: [rx(1)]))
    for key in ["source_id", "origin", "evidence"] {
      expectNil(body.range(of: Data("\"\(key)\"".utf8)))
    }
  }

  @Test
  func `rule isolation: each endpoint is sent only its own credential`() async throws {
    let creds = [endpointA.absoluteString: "cred-for-a", endpointB.absoluteString: "cred-for-b"]
    let rig = try await Rig(endpoints: [endpointA, endpointB], credentials: creds) { _, _ in errorResponse(503, "storage_unavailable") }
    _ = try await rig.uploader.record(rx(1))
    for _ in 0..<2 {
      if case let .retryScheduled(at, _) = try await rig.uploader.flush() { rig.clock.set(at) }
    }
    for r in rig.transport.all {
      check(r.bearer, r.endpoint == endpointA ? "cred-for-a" : "cred-for-b")
    }
  }

  // MARK: Batches and answers

  @Test
  func `rule batch-bound: at most 200 observations and 262144 bytes a request, and a 413 is not resent unchanged`() async throws {
    let rig = try await Rig.accepting(limits: CoverageOutboxLimits(maxCount: 1000, maxBytes: 10_000_000))
    for n in 1...201 {
      _ = try await rig.uploader.record(rx(n))
    }
    _ = try await rig.uploader.flush()
    expectEqual(CoverageBounds.maxBatchObservations, 200)
    expectEqual(CoverageBounds.maxBodyBytes, 262_144)
    try check(rig.transport.all.map { try JSONDecoder().decode(CoverageUploadRequest.self, from: $0.body).observations.count }, [200])
    let big = try await Rig { _, _ in errorResponse(413, "batch_too_large") }
    for n in 1...2 {
      _ = try await big.uploader.record(rx(n))
    }
    try await check(big.uploader.flush(), .batchShrunk(to: 1))
    _ = try await big.uploader.flush()
    expectTrue(Set(big.transport.bodies()).count == big.transport.count, "a 413 batch must not be sent again unchanged")
  }

  @Test
  func `rule batch-shape: an empty batch is never sent, and a 400 is not retried unchanged`() async throws {
    let rig = try await Rig.accepting()
    try await check(rig.uploader.flush(), .idle)
    check(rig.transport.count, 0)
    let bad = try await Rig { _, _ in errorResponse(400, "empty_batch") }
    _ = try await bad.uploader.record(rx(1))
    _ = try await bad.uploader.flush()
    _ = try await bad.uploader.flush()
    check(bad.transport.count, 1)
  }

  @Test
  func `rule partial-acceptance: rejected items are dropped with their reason, accepted and duplicate ones removed, the rest stay`() throws {
    let result = try JSONDecoder().decode(CoverageUploadResult.self, from: CoverageContract.fixture("native-response-partial"))
    let batch = [0x0A, 0x100, 0x0B, 0x101, 0x0A].map { rx($0) }
    let s = CoverageAcknowledgement.settle(result, batch: batch, now: 1)
    check(s.delivered, [obsID(0x0A), obsID(0x0B)])
    check(s.dropped.map(\.reason), ["content_not_accepted", "bad_position"])
    // An answer that covers only part of the batch leaves the other items unsettled, so they stay queued.
    let short = CoverageUploadResult(durable: true, accepted: 1, duplicate: 0, rejected: 0, ignored: 0, results: [result.results[0]])
    let t = CoverageAcknowledgement.settle(short, batch: [rx(0x0A), rx(0x0B), rx(0x0C)], now: 1)
    check(t.unsettled, 2)
    check(t.delivered, [obsID(0x0A)])
  }

  @Test
  func `rule durable-ack: only a durable 200 removes items, and a 503 keeps the same batch queued`() async throws {
    let rig = try await Rig { req, n in n == 0 ? errorResponse(503, "storage_unavailable", retryAfter: 5) : okAnswer(for: req) }
    for n in 1...2 {
      _ = try await rig.uploader.record(rx(n))
    }
    let t = rig.clock.now()
    try await check(rig.uploader.flush(), .retryScheduled(at: t + 5, status: 503))
    await check(rig.outbox.count, 2)
    rig.clock.set(t + 5)
    try await check(rig.uploader.flush(), .delivered(accepted: 2, duplicate: 0, rejected: 0, remaining: 0))
    check(rig.transport.bodies()[0], rig.transport.bodies()[1])
  }

  @Test
  func `rule backpressure: a 429 waits Retry-After and sends the same batch`() async throws {
    let rig = try await Rig { req, n in n == 0 ? errorResponse(429, "rate_limited", retryAfter: 30) : okAnswer(for: req) }
    _ = try await rig.uploader.record(rx(1))
    let t = rig.clock.now()
    _ = try await rig.uploader.flush()
    rig.clock.set(t + 29)
    try await check(rig.uploader.flush(), .blocked(.backingOff(until: t + 30)))
    rig.clock.set(t + 30)
    try await check(rig.uploader.flush(), .delivered(accepted: 1, duplicate: 0, rejected: 0, remaining: 0))
    check(rig.transport.bodies()[0], rig.transport.bodies()[1])
  }

  @Test
  func `rule dedup: one identifier is queued once and travels unchanged through retries, restarts and endpoints`() async throws {
    let rig = try await Rig(endpoints: [endpointA, endpointB]) { _, _ in throw Lost() }
    try await check(rig.uploader.record(rx(1)), .queued)
    try await check(rig.uploader.record(rx(1)), .alreadyQueued)
    for _ in 0..<3 {
      if case let .retryScheduled(at, _) = try await rig.uploader.flush() { rig.clock.set(at) }
    }
    await check(rig.outbox.count, 1)
    check(Set(rig.transport.bodies()).count, 1)
    check(Set(rig.transport.all.map(\.endpoint)), [endpointA, endpointB])
  }

  @Test
  func `rule offline-replay: the original captured_at is kept, a record too far ahead is refused, an expired one is dropped`() async throws {
    let rig = try await Rig { req, _ in
      okAnswer(for: req) { _, _ in .rejected }.with(reason: "expired")
    }
    let captured = 1_768_762_900
    _ = try await rig.uploader.record(rx(1, at: captured - 1))
    rig.clock.advance(3 * 86400)
    _ = try await rig.uploader.flush()
    let sent = try JSONDecoder().decode(CoverageUploadRequest.self, from: rig.transport.bodies()[0])
    check(sent.observations[0].capturedAt, captured)
    await check(rig.outbox.rejections.map(\.reason), ["expired"])
    await check(rig.outbox.count, 0)
    check(valid(obs(.rx) { $0.capturedAt = now + 300 }), nil)
    check(valid(obs(.rx) { $0.capturedAt = now + 301 }), .timeInFuture)
    check(valid(obs(.rx) { $0.capturedAt = CoverageBounds.minCapturedAt - 1 }), .badTime)
    check(valid(obs(.rx) { $0.capturedAt = CoverageBounds.minCapturedAt }), nil)
  }

  // MARK: Item rules

  @Test
  func `rule no-content: no member can carry content, packet bytes or a route, and one in JSON is refused`() throws {
    let base = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rx(1))) as? [String: Any] ?? [:]
    for key in ["text", "message", "msg", "content", "payload", "body", "raw", "packet", "bytes", "decrypted", "plaintext", "ciphertext", "route", "path", "hop", "hops", "relay", "Payload"] {
      var json = base
      json[key] = "x"
      do {
        _ = try CoverageObservation.decodeStrict(JSONSerialization.data(withJSONObject: json))
        failTest("\(key) was accepted")
      } catch { expectEqual(error as? CoverageDecodingError, .contentNotAccepted(key)) }
    }
    // Every member the type can encode is a contract field; none is a content member.
    let names = CoverageObservation.wireNames
    expectEqual(names.count, 16)
    expectTrue(names.allSatisfy { !CoverageObservation.isContentKey($0) })
  }

  @Test
  func `rule native-strict: a bad identifier, an unknown field, an altitude without reference or a foreign field is refused`() throws {
    let badIDs = [
      "", "n_1", "N_" + String(repeating: "0", count: 32), "n_" + String(repeating: "G", count: 32), "n_" + String(repeating: "A", count: 32),
      "a_" + String(repeating: "0", count: 32), "n_" + String(repeating: "0", count: 33),
    ]
    for bad in badIDs {
      check(valid(obs(.rx) { $0.observationID = bad }), .badObservationID, bad)
    }
    var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rx(1))) as? [String: Any] ?? [:]
    json["colour"] = "red"
    expectEqual(try? CoverageObservation.decodeStrict(JSONSerialization.data(withJSONObject: json)), nil)
    check(valid(obs(.defer_) { $0.externalAntenna = true }), .unknownField)
    check(valid(obs(.scopes) { $0.noiseFloorDbm = -100 }), .unknownField)
    check(valid(obs(.rx) { $0.held = .tx }), .unknownField)
    check(valid(obs(.defer_) { $0.held = nil }), .badHeld)
    check(valid(obs(.disc) { $0.noneHeard = nil }), .badNode)
    check(valid(obs(.trace) { $0.node = nil }), .badNode)
    for position in [(0.0, 0.0), (90.1, 0), (0, 180.1), (.nan, 1)] {
      check(valid(obs(.rx) { $0.position = CoveragePosition(lat: position.0, lon: position.1) }), .badPosition)
    }
    for kind in CoverageKind.allCases {
      check(valid(obs(kind)), nil, "\(kind)")
    }
  }

  @Test
  func `rule heard-repeats: a repeater id is a prefix with its length; rx has exactly one; nothing is resolved`() throws {
    check(valid(obs(.tx) { $0.heard = [] }), nil)
    check(valid(obs(.rx) { $0.heard = [] }), .badHeardRepeats)
    check(valid(obs(.rx) { $0.heard = [CoverageHeard(repeaterID: "4E", idBytes: 1), CoverageHeard(repeaterID: "4E", idBytes: 1)] }), .badHeardRepeats)
    check(valid(obs(.tx) { $0.heard = nil }), .badHeardRepeats)
    check(valid(obs(.tx) { $0.heard = [CoverageHeard(repeaterID: "4E2F", idBytes: 1)] }), .badHeardRepeats)
    check(valid(obs(.tx) { $0.heard = [CoverageHeard(repeaterID: "4e", idBytes: 1)] }), .badHeardRepeats)
    check(valid(obs(.tx) { $0.heard = [CoverageHeard(repeaterID: "4E2F6A7B", idBytes: 4)] }), nil)
    check(valid(obs(.tx) { $0.heard = [CoverageHeard(repeaterID: "4E2F6A7B8C", idBytes: 5)] }), .badHeardRepeats)
    check(valid(obs(.tx) { $0.heard = Array(repeating: CoverageHeard(repeaterID: "4E", idBytes: 1), count: 65) }), .badHeardRepeats)
    // The same prefix twice is two entries, as sent.
    let twice = obs(.tx) { $0.heard = [CoverageHeard(repeaterID: "4E", idBytes: 1, snrDb: 1), CoverageHeard(repeaterID: "4E", idBytes: 1, snrDb: 2)] }
    try check(JSONDecoder().decode(CoverageObservation.self, from: JSONEncoder().encode(twice)).heard?.count, 2)
  }

  @Test
  func `rule altitude: an altitude is only expressible with its vertical reference`() throws {
    let noRef = Data(#"{"observation_id":"n_00000000000000000000000000000001","kind":"tx","captured_at":1768762900,"position":{"lat":1,"lon":2},"altitude":{"meters":5},"heard":[]}"#.utf8)
    try expectThrows(JSONDecoder().decode(CoverageObservation.self, from: noRef))
    let badRef = Data((
      #"{"observation_id":"n_00000000000000000000000000000001","kind":"tx","captured_at":1768762900,"position":{"lat":1,"lon":2},"#
        + #""altitude":{"meters":5,"reference":"agl"},"heard":[]}"#
    ).utf8)
    try expectThrows(JSONDecoder().decode(CoverageObservation.self, from: badRef))
    check(valid(obs(.tx) { $0.altitude = CoverageAltitude(meters: 84, reference: .msl, accuracyM: 6) }), nil)
    check(valid(obs(.tx) { $0.altitude = CoverageAltitude(meters: 20001, reference: .msl) }), .badAltitude)
    check(valid(obs(.tx) { $0.altitude = CoverageAltitude(meters: -1001, reference: .ellipsoid) }), .badAltitude)
  }

  @Test
  func `rule measurements: radio preset, power, antenna, noise floor and SNR are checked, 0 dBm RSSI is the top`() {
    let radio = CoverageRadio(frequencyMHz: 910.525, bandwidthKHz: 62.5, spreadingFactor: 7, codingRate: 5)
    check(valid(obs(.tx) { $0.radio = radio }), nil)
    check(valid(obs(.tx) { $0.radio = CoverageRadio(frequencyMHz: 99, bandwidthKHz: 62.5, spreadingFactor: 7, codingRate: 5) }), .badRadioPreset)
    check(valid(obs(.tx) { $0.radio = CoverageRadio(frequencyMHz: 910, bandwidthKHz: 0, spreadingFactor: 7, codingRate: 5) }), .badRadioPreset)
    check(valid(obs(.tx) { $0.radio = CoverageRadio(frequencyMHz: 910, bandwidthKHz: 62.5, spreadingFactor: 13, codingRate: 5) }), .badRadioPreset)
    check(valid(obs(.tx) { $0.radio = CoverageRadio(frequencyMHz: 910, bandwidthKHz: 62.5, spreadingFactor: 7, codingRate: 9) }), .badRadioPreset)
    check(valid(obs(.tx) { $0.noiseFloorDbm = -200 }), nil)
    check(valid(obs(.tx) { $0.noiseFloorDbm = 1 }), .badNoiseFloor)
    check(valid(obs(.tx) { $0.noiseFloorDbm = -201 }), .badNoiseFloor)
    check(valid(obs(.tx) { $0.txPowerW = 1000 }), nil)
    check(valid(obs(.tx) { $0.txPowerW = -0.1 }), .badPower)
    check(valid(obs(.tx) { $0.txPowerW = 1000.1 }), .badPower)
    check(valid(obs(.rx) { $0.heard = [CoverageHeard(repeaterID: "4E", idBytes: 1, snrDb: 60)] }), nil)
    check(valid(obs(.rx) { $0.heard = [CoverageHeard(repeaterID: "4E", idBytes: 1, snrDb: -60.5)] }), .badHeardRepeats)
    let key = String(repeating: "4E", count: 32)
    let node = CoverageNode(repeaterID: "4E", idBytes: 1, nodeType: .REPEATER, publicKey: key, localSnrDb: 3, localRssiDbm: 0, remoteSnrDb: -2)
    check(valid(obs(.disc) { $0.noneHeard = nil; $0.node = node }), nil)
    var tooLoud = node
    tooLoud.localRssiDbm = 1
    check(valid(obs(.disc) { $0.noneHeard = nil; $0.node = tooLoud }), .badNode)
  }

  @Test
  func `rule discovery: a discovered key must begin with its short identifier; a failed discovery says nothing answered`() {
    let key = "4E" + String(repeating: "0", count: 62)
    func disc(_ id: String, _ key: String?) -> CoverageObservation {
      obs(.disc) { $0.noneHeard = nil; $0.node = CoverageNode(repeaterID: id, idBytes: id.count / 2, nodeType: .ROOM, publicKey: key) }
    }
    check(valid(disc("4E", key)), nil)
    check(valid(disc("4E2F", key)), .badNode)
    check(valid(disc("4E", nil)), .badNode)
    check(valid(disc("4E", "4E" + String(repeating: "0", count: 61))), .badNode)
    check(valid(disc("4E", key.lowercased())), .badNode)
    check(valid(obs(.disc)), nil)
    check(valid(obs(.disc) { $0.node = CoverageNode(repeaterID: "4E", idBytes: 1) }), .badNode)
    check(valid(obs(.trace)), nil)
  }

  @Test
  func `rule scopes: at most 33 names, each an asterisk or 1 to 30 bytes not starting with a hash`() {
    func with(_ names: [String]) -> CoverageObservation {
      obs(.scopes) { $0.scopes = CoverageScopesReport(publicKey: String(repeating: "AB", count: 32), names: names) }
    }
    check(valid(with(Array(repeating: "a", count: 33))), nil)
    check(valid(with(Array(repeating: "a", count: 34))), .badScopes)
    check(valid(with([String(repeating: "a", count: 30)])), nil)
    check(valid(with([String(repeating: "a", count: 31)])), .badScopes)
    check(valid(with([String(repeating: "é", count: 16)])), .badScopes)
    check(valid(with([""])), .badScopes)
    check(valid(with(["#hash"])), .badScopes)
    check(valid(with(["*"])), nil)
    check(valid(obs(.scopes) { $0.scopes = CoverageScopesReport(publicKey: "ab", names: ["x"]) }), .badScopes)
  }

  @Test
  func `rule attribution-fields: zone code and contact key are kept only when well formed`() {
    check(valid(obs(.rx) { $0.zoneCode = "AAR" }), nil)
    check(valid(obs(.rx) { $0.zoneCode = "A" }), .badZoneCode)
    check(valid(obs(.rx) { $0.zoneCode = "aar" }), .badZoneCode)
    check(valid(obs(.rx) { $0.zoneCode = "ABCDEFGHI" }), .badZoneCode)
    check(valid(obs(.rx) { $0.contactPrefix = "A1B2C3D4" }), nil)
    check(valid(obs(.rx) { $0.contactPrefix = "A1B2C3" }), .badContactPrefix)
    check(valid(obs(.rx) { $0.contactPrefix = "a1b2c3d4" }), .badContactPrefix)
  }

  @Test
  func `rule contact-opt-in: the contact key leaves the device only for a source that opted in`() async throws {
    var o = rx(1)
    o.contactPrefix = "A1B2C3D4"
    let off = try await Rig(contactOptIn: false) { req, _ in okAnswer(for: req) }
    _ = try await off.uploader.record(o)
    _ = try await off.uploader.flush()
    expectNil(off.transport.bodies()[0].range(of: Data("contact_prefix".utf8)))
    expectNil(off.transport.bodies()[0].range(of: Data("A1B2C3D4".utf8)))
    let on = try await Rig(contactOptIn: true) { req, _ in okAnswer(for: req) }
    _ = try await on.uploader.record(o)
    _ = try await on.uploader.flush()
    expectNotNil(on.transport.bodies()[0].range(of: Data("A1B2C3D4".utf8)))
  }
}

extension CoverageHTTPResponse {
  /// An answer whose rejected items carry a reason, as the Backend writes them.
  func with(reason: String) -> CoverageHTTPResponse {
    guard var r = try? JSONDecoder().decode(CoverageUploadResult.self, from: body) else { return self }
    r.results = r.results.map { CoverageItemResult(index: $0.index, status: $0.status, observationID: nil, reason: reason, retryable: false) }
    r.rejected = r.results.count
    r.accepted = 0
    var copy = self
    copy.body = (try? JSONEncoder().encode(r)) ?? body
    return copy
  }
}
