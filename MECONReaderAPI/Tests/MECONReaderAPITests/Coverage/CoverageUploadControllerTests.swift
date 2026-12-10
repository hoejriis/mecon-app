import Foundation
@testable import MECONReaderAPI
import Testing

// The controller: stored consent (off by default), no request without consent or a credential, withdrawal that
// purges the outbox and the sealing key, and flushes on demand and after a backoff on an injected timer.

/// Holds scheduled flushes until the test fires them; nothing sleeps.
final class ManualScheduler: CoverageFlushScheduler {
  struct Entry: Sendable {
    let seconds: Int
    let action: @Sendable () async -> Void
    let cancelled: Lock<Bool>
  }

  struct Handle: CoverageScheduledFlush {
    let cancelled: Lock<Bool>
    func cancel() {
      cancelled.with { $0 = true }
    }
  }

  let entries = Lock([Entry]())

  func schedule(after seconds: Int, _ action: @escaping @Sendable () async -> Void) -> any CoverageScheduledFlush {
    let cancelled = Lock(false)
    entries.with { $0.append(Entry(seconds: seconds, action: action, cancelled: cancelled)) }
    return Handle(cancelled: cancelled)
  }

  var live: [Entry] {
    entries.with { $0.filter { !$0.cancelled.with { $0 } } }
  }

  /// Runs the live entries once, as a timer would, and forgets them. `includingCancelled` also runs entries whose
  /// cancel came too late (the action had already started); `cancelledOnly` runs only those.
  func fire(includingCancelled: Bool = false, cancelledOnly: Bool = false) async {
    let due = entries.with { all in
      let pick: (Entry) -> Bool = { entry in
        let cancelled = entry.cancelled.with { $0 }
        return cancelledOnly ? cancelled : (includingCancelled || !cancelled)
      }
      let picked = all.filter(pick)
      all.removeAll(where: pick)
      return picked
    }
    for entry in due {
      await entry.action()
    }
  }
}

/// Fails the test on any call: proves that no network request was attempted.
final class ForbiddenTransport: CoverageTransport {
  let calls = Lock(0)
  func send(_ request: CoverageHTTPRequest) async throws -> CoverageHTTPResponse {
    calls.with { $0 += 1 }
    Issue.record("no request may be made here")
    throw Lost()
  }
}

private let sealingKey = Data(repeating: 7, count: 32)

struct ControllerRig {
  let clock = FakeClock()
  let storage = MemoryStorage()
  let keyStore = InMemoryCoverageKeyStore(key: sealingKey)
  let consentStore: InMemoryCoverageConsentStore
  let scheduler = ManualScheduler()
  let outbox: CoverageOutbox
  let controller: CoverageUploadController

  init(
    consent: Bool, transport: any CoverageTransport, credentials: any CoverageCredentialProvider = FakeCredentials([endpointA.absoluteString: "tok"]),
    endpoints: [URL] = [endpointA]
  ) async throws {
    consentStore = InMemoryCoverageConsentStore(granted: consent)
    outbox = try await CoverageOutbox(storage: storage, sealer: TestSealer(), keyStore: keyStore)
    controller = CoverageUploadController(
      outbox: outbox, transport: transport, credentials: credentials, consentStore: consentStore,
      configuration: CoverageUploaderConfiguration(endpoints: endpoints), clock: clock, random: FakeRandom(fixed: 0), scheduler: scheduler
    )
  }

  /// Puts records straight into the outbox, as if queued in an earlier session with consent.
  func seed(_ ns: ClosedRange<Int>) async throws {
    for n in ns {
      try await outbox.enqueue(rx(n))
    }
  }
}

@Suite(.timeLimit(.minutes(1))) struct CoverageUploadControllerTests {
  // MARK: Consent storage

  @Test func `consent is off by default in every store`() throws {
    check(InMemoryCoverageConsentStore().load(), false)
    let suite = "coverage-consent-test-\(UUID().uuidString)"
    let defaults = try unwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    check(UserDefaultsCoverageConsentStore(defaults: defaults).load(), false)
  }

  @Test func `consent persists across store instances`() throws {
    let suite = "coverage-consent-test-\(UUID().uuidString)"
    let defaults = try unwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    UserDefaultsCoverageConsentStore(defaults: defaults).save(true)
    check(UserDefaultsCoverageConsentStore(defaults: defaults).load(), true)
    UserDefaultsCoverageConsentStore(defaults: defaults).save(false)
    check(UserDefaultsCoverageConsentStore(defaults: defaults).load(), false)
  }

  @Test func `granting consent is stored`() async throws {
    let rig = try await ControllerRig(consent: false, transport: ForbiddenTransport())
    await rig.controller.grantConsent()
    check(rig.consentStore.load(), true)
    await check(rig.controller.status().consent, true)
  }

  // MARK: No consent, no request

  @Test func `without consent no request is made even with records queued`() async throws {
    let transport = ForbiddenTransport()
    let rig = try await ControllerRig(consent: false, transport: transport)
    try await rig.seed(1...3)
    try await check(rig.controller.flushNow(), .blocked(.noConsent))
    await rig.scheduler.fire(includingCancelled: true)
    try await check(rig.controller.record(rx(9)), .notConsented)
    check(transport.calls.with { $0 }, 0)
    check(rig.scheduler.entries.with { $0.count }, 0)
    let status = await rig.controller.status()
    check(status, CoverageUploadStatus(consent: false, queued: 3, lastResult: .blocked(.noConsent), fault: nil, nextFlushAt: nil))
  }

  // MARK: Withdrawal

  @Test func `withdrawing consent purges the outbox and deletes the sealing key`() async throws {
    let transport = ForbiddenTransport()
    let rig = try await ControllerRig(consent: true, transport: transport, credentials: UnavailableCoverageCredentialProvider())
    try await rig.seed(1...3)
    try expectNotNil(rig.storage.load())
    try check(rig.keyStore.existingKey(), sealingKey)
    try await rig.controller.withdrawConsent()
    check(rig.consentStore.load(), false)
    await check(rig.outbox.count, 0)
    try expectNil(rig.storage.load())
    try expectNil(rig.keyStore.existingKey())
    try await check(rig.controller.flushNow(), .blocked(.noConsent))
    check(transport.calls.with { $0 }, 0)
  }

  @Test func `withdrawing consent cancels a pending retry and a late timer does nothing`() async throws {
    let transport = ScriptedTransport { _, _ in throw Lost() }
    let rig = try await ControllerRig(consent: true, transport: transport)
    try await rig.seed(1...1)
    _ = try await rig.controller.flushNow()
    check(rig.scheduler.live.count, 1)
    try await rig.controller.withdrawConsent()
    check(rig.scheduler.live.count, 0)
    await check(rig.controller.status().nextFlushAt, nil)
    // A timer whose cancel came too late must still not send.
    await rig.scheduler.fire(includingCancelled: true)
    check(transport.count, 1)
  }

  // MARK: Credential

  @Test func `with no credential nothing is uploaded and the status says so`() async throws {
    let transport = ForbiddenTransport()
    let rig = try await ControllerRig(consent: true, transport: transport, credentials: UnavailableCoverageCredentialProvider())
    try await check(rig.controller.record(rx(1)), .queued)
    try await check(rig.controller.flushNow(), .blocked(.noCredential))
    let status = await rig.controller.status()
    expectTrue(status.noCredential)
    check(status.queued, 1)
    check(status.nextFlushAt, nil)
    check(transport.calls.with { $0 }, 0)
  }

  // MARK: Flushing

  @Test func `flush on demand delivers what is queued`() async throws {
    let transport = ScriptedTransport { req, _ in okAnswer(for: req) }
    let rig = try await ControllerRig(consent: true, transport: transport)
    for n in 1...3 {
      try await check(rig.controller.record(rx(n)), .queued)
    }
    try await check(rig.controller.flushNow(), .delivered(accepted: 3, duplicate: 0, rejected: 0, remaining: 0))
    check(transport.count, 1)
    let status = await rig.controller.status()
    check(status.queued, 0)
    expectFalse(status.noCredential)
    check(rig.scheduler.live.count, 0)
  }

  @Test func `flush on demand sends batch after batch until the outbox is empty`() async throws {
    let transport = ScriptedTransport { req, _ in okAnswer(for: req) }
    let rig = try await ControllerRig(consent: true, transport: transport)
    try await rig.seed(1...(CoverageBounds.maxBatchObservations + 5))
    try await check(rig.controller.flushNow(), .delivered(accepted: 5, duplicate: 0, rejected: 0, remaining: 0))
    check(transport.count, 2)
    await check(rig.outbox.count, 0)
  }

  @Test func `a retriable failure arms a timer for the backoff and the timer flushes`() async throws {
    let transport = ScriptedTransport { req, n in
      if n == 0 { throw Lost() }
      return okAnswer(for: req)
    }
    let rig = try await ControllerRig(consent: true, transport: transport)
    try await rig.seed(1...2)
    let t0 = rig.clock.now()
    try await check(rig.controller.flushNow(), .retryScheduled(at: t0 + 5, status: nil))
    check(rig.scheduler.live.map(\.seconds), [5])
    await check(rig.controller.status().nextFlushAt, t0 + 5)
    rig.clock.set(t0 + 5)
    await rig.scheduler.fire()
    check(transport.count, 2)
    let status = await rig.controller.status()
    check(status.lastResult, .delivered(accepted: 2, duplicate: 0, rejected: 0, remaining: 0))
    check(status.nextFlushAt, nil)
    check(status.queued, 0)
  }

  @Test func `a timer that fires early waits again for the rest of the backoff`() async throws {
    let transport = ScriptedTransport { req, n in
      if n == 0 { throw Lost() }
      return okAnswer(for: req)
    }
    let rig = try await ControllerRig(consent: true, transport: transport)
    try await rig.seed(1...1)
    let t0 = rig.clock.now()
    _ = try await rig.controller.flushNow()
    rig.clock.set(t0 + 2)
    await rig.scheduler.fire()
    check(transport.count, 1)
    check(rig.scheduler.live.map(\.seconds), [3])
    await check(rig.controller.status().lastResult, .blocked(.backingOff(until: t0 + 5)))
  }

  @Test func `flush on demand replaces a pending timer`() async throws {
    let transport = ScriptedTransport { _, _ in throw Lost() }
    let rig = try await ControllerRig(consent: true, transport: transport)
    try await rig.seed(1...1)
    _ = try await rig.controller.flushNow()
    _ = try await rig.controller.flushNow()
    // The second call was inside the backoff: no request, one live timer.
    check(transport.count, 1)
    check(rig.scheduler.live.count, 1)
  }

  @Test func `a stale timer that fires after a newer one was armed changes nothing`() async throws {
    let transport = ScriptedTransport { _, _ in throw Lost() }
    let rig = try await ControllerRig(consent: true, transport: transport)
    try await rig.seed(1...1)
    let t0 = rig.clock.now()
    _ = try await rig.controller.flushNow()
    rig.clock.set(t0 + 5)
    try await check(rig.controller.flushNow(), .retryScheduled(at: t0 + 15, status: nil))
    // The first timer was cancelled but its action runs anyway: it must neither flush nor touch the newer timer.
    await rig.scheduler.fire(cancelledOnly: true)
    check(transport.count, 2)
    check(rig.scheduler.entries.with { $0.count }, 1)
    check(rig.scheduler.live.map(\.seconds), [10])
    await check(rig.controller.status().nextFlushAt, t0 + 15)
  }

  // MARK: Configuration fault

  @Test func `an insecure endpoint shows as a fault, arms no timer and clears when the endpoints change`() async throws {
    let insecure = try unwrap(URL(string: "http://a.example.invalid"))
    let transport = ScriptedTransport { req, _ in
      if req.endpoint.scheme != "https" { throw CoverageTransportError.insecureEndpoint }
      return okAnswer(for: req)
    }
    let credentials = FakeCredentials([insecure.absoluteString: "tok", endpointA.absoluteString: "tok"])
    let rig = try await ControllerRig(consent: true, transport: transport, credentials: credentials, endpoints: [insecure])
    try await rig.seed(1...1)
    try await check(rig.controller.flushNow(), .blocked(.configurationFault(.insecureEndpoint)))
    var status = await rig.controller.status()
    check(status.fault, .insecureEndpoint)
    check(status.nextFlushAt, nil)
    check(rig.scheduler.live.count, 0)
    await rig.controller.updateEndpoints([endpointA])
    await check(rig.controller.status().fault, nil)
    try await check(rig.controller.flushNow(), .delivered(accepted: 1, duplicate: 0, rejected: 0, remaining: 0))
    status = await rig.controller.status()
    check(status.queued, 0)
  }

  // MARK: Production scheduler

  @Test func `the task scheduler runs its action`() async {
    let ran = Lock(false)
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      _ = TaskCoverageFlushScheduler().schedule(after: 0) {
        ran.with { $0 = true }
        done.resume()
      }
    }
    check(ran.with { $0 }, true)
  }
}
