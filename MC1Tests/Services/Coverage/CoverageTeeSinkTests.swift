import Foundation
@testable import MC1
import MC1Services
import MECONReaderAPI
import Testing

private actor ItemCollector {
  private(set) var items: [CoverageObservation] = []
  private(set) var calls = 0
  private var results: [CoverageRecordResult]
  private let failure: Bool

  init(results: [CoverageRecordResult] = [], failing: Bool = false) {
    self.results = results
    failure = failing
  }

  struct Failure: Error {}

  func record(_ item: CoverageObservation) throws -> CoverageRecordResult {
    calls += 1
    if failure { throw Failure() }
    items.append(item)
    return results.isEmpty ? .queued : results.removeFirst()
  }
}

private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  func bump() {
    lock.lock(); defer { lock.unlock() }
    value += 1
  }

  var count: Int {
    lock.lock(); defer { lock.unlock() }
    return value
  }
}

private final class Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Bool
  init(_ value: Bool) {
    self.value = value
  }

  func set(_ new: Bool) {
    lock.lock(); defer { lock.unlock() }
    value = new
  }

  var isOn: Bool {
    lock.lock(); defer { lock.unlock() }
    return value
  }
}

@Suite("Coverage tee sink")
struct CoverageTeeSinkTests {
  typealias Support = CoverageTestSupport
  private let t0: Int64 = 1_700_000_000_000

  private struct Harness {
    let sink: CoverageTeeSink
    let original: InMemoryReceptionSink
    let collector: ItemCollector
    let ledger: CoverageIntakeLedger
    let fixes: CoverageFixStore
    let active: Flag
    let queuedCalls: Counter
  }

  private func harness(
    active: Bool = true, results: [CoverageRecordResult] = [], failing: Bool = false, withFix: Bool = true
  ) -> Harness {
    let original = InMemoryReceptionSink()
    let collector = ItemCollector(results: results, failing: failing)
    let ledger = CoverageIntakeLedger()
    let fixes = CoverageFixStore()
    if withFix { fixes.add(Support.fix(at: t0)) }
    let flag = Flag(active)
    let queuedCalls = Counter()
    let sink = CoverageTeeSink(
      forward: original, isActive: { flag.isOn }, fixes: fixes, ledger: ledger,
      enqueue: { try await collector.record($0) }, didQueue: { queuedCalls.bump() }
    )
    return Harness(sink: sink, original: original, collector: collector, ledger: ledger, fixes: fixes, active: flag, queuedCalls: queuedCalls)
  }

  private func floodRecord(sequence: UInt64 = 1, at ms: Int64? = nil, hops: [[UInt8]] = [[0x11], [0xA7]]) -> CapturedReception {
    Support.record(raw: Support.packet(route: .flood, hops: hops), receivedAtMs: ms ?? t0, sequence: sequence)
  }

  @Test
  func `off forwards the batch unchanged and builds nothing`() async throws {
    let h = harness(active: false)
    let batch = [floodRecord(sequence: 1), floodRecord(sequence: 2)]
    try await h.sink.deliver(batch)

    #expect(await h.original.received == batch)
    #expect(await h.original.batchSizes == [2])
    #expect(await h.collector.calls == 0)
    #expect(await h.ledger.counts == CoverageIntakeCounts())
    #expect(h.queuedCalls.count == 0)
  }

  @Test
  func `passive with consent queues one observation per eligible reception`() async throws {
    let h = harness()
    let batch = [floodRecord(sequence: 1), floodRecord(sequence: 2, hops: [[0x01], [0x02], [0xBE]])]
    try await h.sink.deliver(batch)

    #expect(await h.original.received == batch)
    let items = await h.collector.items
    #expect(items.count == 2)
    #expect(items.map { $0.heard?.first?.repeaterID } == ["A7", "BE"])
    #expect(items.allSatisfy { $0.kind == .rx })
    #expect(Set(items.map(\.observationID)).count == 2)
    #expect(await h.ledger.counts.queued == 2)
    #expect(h.queuedCalls.count == 1)
  }

  @Test
  func `the fix is matched by the record's own time`() async throws {
    let h = harness(withFix: false)
    h.fixes.add(Support.fix(at: t0, lat: 10, lon: 20))
    h.fixes.add(Support.fix(at: t0 + 60000, lat: 30, lon: 40))
    // Delivered late, after the later fix exists: the record belongs to the earlier one.
    try await h.sink.deliver([floodRecord(at: t0 + 2000)])
    let item = try #require(await h.collector.items.first)
    #expect(item.position.lat == 10)
    #expect(item.position.lon == 20)
  }

  @Test
  func `ineligible receptions are skipped and counted by reason`() async throws {
    let h = harness()
    let direct = Support.record(raw: Support.packet(route: .direct, hops: [[0x11]]), receivedAtMs: t0)
    let noHops = Support.record(raw: Support.packet(route: .flood, hops: []), receivedAtMs: t0)
    let refused = Support.record(raw: Support.packet(route: .flood, hops: [[0x11]]), receivedAtMs: t0, key: .refused)
    let garbage = Support.record(raw: Data([0x11]), receivedAtMs: t0)
    let noFix = floodRecord(at: t0 + 600_000)
    try await h.sink.deliver([direct, noHops, refused, garbage, noFix, floodRecord()])

    let counts = await h.ledger.counts
    #expect(counts.skips[.notFlood] == 1)
    #expect(counts.skips[.noHops] == 1)
    #expect(counts.skips[.deviceKeyRefused] == 1)
    #expect(counts.skips[.notParsed] == 1)
    #expect(counts.skips[.noFix] == 1)
    #expect(counts.skips.total == 5)
    #expect(counts.queued == 1)
    #expect(await h.collector.calls == 1)
  }

  @Test
  func `a failing outbox does not fail or change the original delivery`() async throws {
    let h = harness(failing: true)
    let batch = [floodRecord(sequence: 1), floodRecord(sequence: 2)]
    try await h.sink.deliver(batch)

    #expect(await h.original.received == batch)
    let counts = await h.ledger.counts
    #expect(counts.failed == 2)
    #expect(counts.queued == 0)
    #expect(h.queuedCalls.count == 0)
  }

  @Test
  func `a refused observation is counted and the rest go on`() async throws {
    let h = harness(results: [.tooLarge, .queued])
    try await h.sink.deliver([floodRecord(sequence: 1), floodRecord(sequence: 2)])
    let counts = await h.ledger.counts
    #expect(counts.failed == 1)
    #expect(counts.queued == 1)
  }

  @Test
  func `a failure of the original sink is rethrown and coverage never sees the batch`() async {
    let h = harness()
    await h.original.failNext(1)
    await #expect(throws: InMemoryReceptionSinkError.self) {
      try await h.sink.deliver([floodRecord()])
    }
    #expect(await h.collector.calls == 0)
    #expect(await h.ledger.counts == CoverageIntakeCounts())
  }

  @Test
  func `consent withdrawn mid batch stops the building`() async throws {
    let h = harness(results: [.queued, .notConsented, .queued])
    try await h.sink.deliver([floodRecord(sequence: 1), floodRecord(sequence: 2), floodRecord(sequence: 3)])
    #expect(await h.collector.calls == 2)
    #expect(await h.ledger.counts.queued == 1)
    #expect(h.queuedCalls.count == 1)
  }

  @Test
  func `switching off between batches stops building at once`() async throws {
    let h = harness()
    try await h.sink.deliver([floodRecord(sequence: 1)])
    h.active.set(false)
    try await h.sink.deliver([floodRecord(sequence: 2)])
    #expect(await h.collector.calls == 1)
    #expect(await h.original.received.count == 2)
  }

  @Test
  func `the gate needs passive, consent and location together`() {
    let gate = CoverageGate()
    #expect(!gate.isPassiveActive)
    gate.update(mode: .passive)
    #expect(!gate.isPassiveActive)
    gate.update(consent: true)
    #expect(!gate.isPassiveActive)
    gate.update(locationAuthorized: true)
    #expect(gate.isPassiveActive)
    gate.update(mode: .active)
    #expect(!gate.isPassiveActive)
    gate.update(mode: .passive, consent: false)
    #expect(!gate.isPassiveActive)
  }
}

@Suite("Coverage mode")
struct CoverageModeTests {
  private func defaults() -> UserDefaults {
    let name = "coverage-mode-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  @Test
  func `a missing or unknown stored mode reads as off`() {
    let store = defaults()
    #expect(CoverageMode.load(from: store) == .off)
    store.set("loud", forKey: CoverageMode.defaultsKey)
    #expect(CoverageMode.load(from: store) == .off)
  }

  @Test
  func `a saved mode is read back`() {
    let store = defaults()
    CoverageMode.passive.save(to: store)
    #expect(CoverageMode.load(from: store) == .passive)
  }

  @Test
  func `active is not available`() {
    #expect(CoverageMode.off.isAvailable)
    #expect(CoverageMode.passive.isAvailable)
    #expect(!CoverageMode.active.isAvailable)
  }
}
