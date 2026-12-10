import Foundation
@testable import MECONReaderAPI
import Testing

// An insecure endpoint is a configuration fault, not a lost answer: the uploader halts without backoff or retry and
// stays halted until the endpoint configuration changes.

private let insecureEndpoint = URL(string: "http://a.example.invalid")!

/// Answers as `URLSessionCoverageTransport` does for a non-https endpoint (the first test checks that it does).
private func insecureRig() async throws -> Rig {
  try await Rig(endpoints: [insecureEndpoint]) { req, _ in
    if req.endpoint.scheme != "https" { throw CoverageTransportError.insecureEndpoint }
    return okAnswer(for: req)
  }
}

@Suite(.timeLimit(.minutes(1))) struct CoverageConfigurationFaultTests {
  @Test func `the URLSession transport refuses an insecure endpoint with its own error`() async throws {
    let request = CoverageHTTPRequest(endpoint: insecureEndpoint, bearer: "tok", idempotencyKey: "k", body: Data("{}".utf8))
    do {
      _ = try await URLSessionCoverageTransport().send(request)
      Issue.record("expected a refusal")
    } catch let error as CoverageTransportError {
      check(error, .insecureEndpoint)
    }
  }

  @Test func `an insecure endpoint halts as a configuration fault without a retry`() async throws {
    let rig = try await insecureRig()
    _ = try await rig.uploader.record(rx(1))
    try await check(rig.uploader.flush(), .blocked(.configurationFault(.insecureEndpoint)))
    await check(rig.uploader.configurationFault, .insecureEndpoint)
    // No backoff is scheduled and time does not clear it: the next flushes make no request at all.
    rig.clock.advance(100_000)
    try await check(rig.uploader.flush(), .blocked(.configurationFault(.insecureEndpoint)))
    try await check(rig.uploader.flush(), .blocked(.configurationFault(.insecureEndpoint)))
    check(rig.transport.count, 1)
    // The record is kept for when the configuration is fixed.
    await check(rig.outbox.count, 1)
  }

  @Test func `resume does not clear a configuration fault`() async throws {
    let rig = try await insecureRig()
    _ = try await rig.uploader.record(rx(1))
    _ = try await rig.uploader.flush()
    await rig.uploader.resume()
    try await check(rig.uploader.flush(), .blocked(.configurationFault(.insecureEndpoint)))
    check(rig.transport.count, 1)
  }

  @Test func `the same endpoints again do not clear the fault`() async throws {
    let rig = try await insecureRig()
    _ = try await rig.uploader.record(rx(1))
    _ = try await rig.uploader.flush()
    await rig.uploader.updateEndpoints([insecureEndpoint])
    await check(rig.uploader.configurationFault, .insecureEndpoint)
    try await check(rig.uploader.flush(), .blocked(.configurationFault(.insecureEndpoint)))
    check(rig.transport.count, 1)
  }

  @Test func `changed endpoints clear the fault and the queued record is sent`() async throws {
    let rig = try await insecureRig()
    _ = try await rig.uploader.record(rx(1))
    _ = try await rig.uploader.flush()
    rig.credentials.set(endpointA, "tok-a")
    await rig.uploader.updateEndpoints([endpointA])
    await check(rig.uploader.configurationFault, nil)
    try await check(rig.uploader.flush(), .delivered(accepted: 1, duplicate: 0, rejected: 0, remaining: 0))
    check(rig.transport.all.map(\.endpoint), [insecureEndpoint, endpointA])
  }

  @Test func `a lost answer is still retried with backoff`() async throws {
    let rig = try await Rig { _, _ in throw CoverageTransportError.connectionFailed }
    _ = try await rig.uploader.record(rx(1))
    let result = try await rig.uploader.flush()
    guard case .retryScheduled = result else {
      Issue.record("expected a retry, got \(result)")
      return
    }
    await check(rig.uploader.configurationFault, nil)
  }
}
