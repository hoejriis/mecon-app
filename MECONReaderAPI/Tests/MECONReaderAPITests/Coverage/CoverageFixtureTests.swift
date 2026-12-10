import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct CoverageFixtureTests {
  private func requestFixture() throws -> Data {
    try CoverageContract.fixture("native-request")
  }

  @Test func `the native request fixture decodes, validates and re-encodes to the same JSON`() throws {
    let data = try requestFixture()
    let request = try JSONDecoder().decode(CoverageUploadRequest.self, from: data)
    expectEqual(request.observations.count, 4)
    expectEqual(request.observations.map(\.kind), [.tx, .rx, .defer_, .disc])
    for o in request.observations {
      expectNil(CoverageValidator.validate(o, now: 1_768_770_000), "\(o.observationID)")
      // Every member of the fixture is strictly known to the type.
      _ = try CoverageObservation.decodeStrict(JSONEncoder().encode(o))
    }
    let again = try JSONEncoder().encode(request)
    let a = try JSONSerialization.jsonObject(with: data) as? NSDictionary
    let b = try JSONSerialization.jsonObject(with: again) as? NSDictionary
    expectTrue(a == b, "the re-encoded request differs from the fixture")
  }

  @Test func `the fixture request is within the contract bounds`() throws {
    try expectTrue(requestFixture().count <= CoverageBounds.maxBodyBytes)
    let request = try JSONDecoder().decode(CoverageUploadRequest.self, from: requestFixture())
    expectTrue(request.observations.count <= CoverageBounds.maxBatchObservations)
  }

  @Test func `the full answer fixture settles every item of the request`() throws {
    let request = try JSONDecoder().decode(CoverageUploadRequest.self, from: requestFixture())
    let result = try JSONDecoder().decode(CoverageUploadResult.self, from: CoverageContract.fixture("native-response"))
    expectTrue(result.durable)
    expectEqual(result.results.count, result.accepted + result.duplicate + result.rejected + result.ignored)
    let settled = CoverageAcknowledgement.settle(result, batch: request.observations, now: 1)
    expectEqual(settled.accepted, 4)
    expectEqual(settled.delivered.count, 4)
    expectEqual(settled.dropped.count, 0)
    expectEqual(settled.unsettled, 0)
  }

  @Test func `the partial answer fixture drops two rejected items and removes accepted and duplicate ones`() throws {
    let result = try JSONDecoder().decode(CoverageUploadResult.self, from: CoverageContract.fixture("native-response-partial"))
    // The batch the fixture answers: index 4 repeats the identifier of index 0 (a duplicate within the request).
    let batch = [0x0A, 0x100, 0x0B, 0x101, 0x0A].map { rx($0) }
    expectEqual(batch[0].observationID, "n_0000000000000000000000000000000a")
    let settled = CoverageAcknowledgement.settle(result, batch: batch, now: 42)
    expectEqual(settled.accepted, 2)
    expectEqual(settled.duplicate, 1)
    expectEqual(settled.dropped.map(\.reason), ["content_not_accepted", "bad_position"])
    expectEqual(settled.dropped.map(\.observationID), [obsID(0x100), obsID(0x101)])
    expectEqual(settled.delivered, [obsID(0x0A), obsID(0x0B)])
    expectEqual(settled.unsettled, 0)
  }

  @Test func `applying the partial fixture to an outbox leaves the rest queued and records the reasons`() async throws {
    // Five distinct queued records; the fixture's last result names an identifier that is not the one at index 4,
    // so it is not trusted and that record stays.
    let partial = try fixtureResponse("native-response-partial")
    let rig = try await Rig { _, _ in partial }
    let ids = [0x0A, 0x100, 0x0B, 0x101, 0x200]
    for n in ids {
      _ = try await rig.uploader.record(rx(n))
    }
    let r = try await rig.uploader.flush()
    expectEqual(r, .delivered(accepted: 2, duplicate: 0, rejected: 2, remaining: 1))
    await check(rig.outbox.observationIDs, [obsID(0x200)])
    await check(rig.outbox.rejections.map(\.reason), ["content_not_accepted", "bad_position"])
  }

  @Test func `error fixtures map to the client behaviour`() async throws {
    // 401 unauthenticated: the credential is refused and not retried.
    let e401 = try fixtureResponse("error-401", status: 401)
    var rig = try await Rig { _, _ in e401 }
    _ = try await rig.uploader.record(rx(1))
    try await check(rig.uploader.flush(), .blocked(.credentialRefused(code: "unauthenticated")))
    try await check(rig.uploader.flush(), .blocked(.credentialRefused(code: "unauthenticated")))
    expectEqual(rig.transport.count, 1)
    await check(rig.outbox.count, 1)

    // 403 consent_withdrawn: stop until consent is granted again; the data is kept.
    let e403 = try fixtureResponse("error-403", status: 403)
    rig = try await Rig { _, _ in e403 }
    _ = try await rig.uploader.record(rx(1))
    try await check(rig.uploader.flush(), .blocked(.consentRefusedByBackend(code: "consent_withdrawn")))
    _ = try await rig.uploader.flush()
    expectEqual(rig.transport.count, 1)

    // 413 batch_too_large: the batch is split, never resent unchanged.
    let e413 = try fixtureResponse("error-413", status: 413)
    rig = try await Rig { _, _ in e413 }
    for n in 1...6 {
      _ = try await rig.uploader.record(rx(n))
    }
    try await check(rig.uploader.flush(), .batchShrunk(to: 3))
    try await check(rig.uploader.flush(), .batchShrunk(to: 1))
    expectEqual(rig.transport.all.map { (try? JSONDecoder().decode(CoverageUploadRequest.self, from: $0.body).observations.count) ?? -1 }, [6, 3])

    // 429 rate_limited with Retry-After: the same batch after the wait.
    let e429 = try fixtureResponse("error-429", status: 429, retryAfter: 30)
    rig = try await Rig { _, _ in e429 }
    _ = try await rig.uploader.record(rx(1))
    let now = rig.clock.now()
    try await check(rig.uploader.flush(), .retryScheduled(at: now + 30, status: 429))
  }

  @Test func `the cursor_expired fixture is a federation answer and never an upload answer`() throws {
    let body = try JSONDecoder().decode(CoverageErrorBody.self, from: CoverageContract.fixture("error-410-cursor-expired"))
    expectEqual(body.code, "cursor_expired")
  }
}
