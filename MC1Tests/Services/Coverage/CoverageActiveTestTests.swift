import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

@MainActor
private final class Harness {
  var clock = Date(timeIntervalSince1970: 1_800_000_000)
  var consent = true
  var companion = true
  var location = true
  var locationNeedsRequest = false
  private(set) var locationRequests = 0
  var fix: CoverageFix? = CoverageFix(lat: 56.1, lon: 10.2, horizontalAccuracyM: 5, takenAtMs: 1_800_000_000_000)
  var answers: [CoverageDiscoveryResponse] = []
  var sentAtMs: Int64 = 1_800_000_000_500
  var discoverFails = false
  var storeResult: Int?
  private(set) var discoverCalls = 0
  private(set) var fixCalls = 0
  private(set) var enqueued: [[CoverageObservation]] = []

  func makeTest() -> CoverageActiveTest {
    CoverageActiveTest(dependencies: CoverageActiveTest.Dependencies(
      hasConsent: { self.consent },
      hasCompanion: { self.companion },
      locationAuthorized: { self.location },
      locationNeedsRequest: { self.locationNeedsRequest },
      requestLocation: { self.locationRequests += 1 },
      fix: {
        self.fixCalls += 1
        return self.fix
      },
      discover: {
        self.discoverCalls += 1
        if self.discoverFails { throw CancellationError() }
        return CoverageDiscoveryResult(sentAtMs: self.sentAtMs, responses: self.answers)
      },
      enqueue: { items in
        self.enqueued.append(items)
        return self.storeResult ?? items.count
      },
      now: { self.clock }
    ))
  }

  static func repeater(_ first: UInt8) -> CoverageDiscoveryResponse {
    CoverageDiscoveryResponse(
      publicKey: Data([first] + [UInt8](repeating: 7, count: 31)), nodeType: .repeater, localSnrDb: 5, localRssiDbm: -80, remoteSnrDb: 3
    )
  }
}

@Suite("Coverage active test")
@MainActor
struct CoverageActiveTestTests {
  @Test
  func `each missing requirement is named in order`() {
    let h = Harness()
    let test = h.makeTest()
    #expect(test.missingRequirements().isEmpty)
    h.consent = false
    #expect(test.missingRequirements() == [.consent])
    h.companion = false
    #expect(test.missingRequirements() == [.consent, .companion])
    h.location = false
    #expect(test.missingRequirements() == [.consent, .companion, .location])
  }

  @Test
  func `location not determined asks for access and runs nothing`() async {
    let h = Harness()
    h.location = false
    h.locationNeedsRequest = true
    let test = h.makeTest()
    #expect(!test.missingRequirements().contains(.location))
    #expect(test.canStart())
    await test.start()
    #expect(h.locationRequests == 1)
    #expect(h.discoverCalls == 0)
    #expect(h.fixCalls == 0)
    #expect(test.state == .idle)
    #expect(test.lastStartedAt == nil)
  }

  @Test
  func `location denied names the requirement and does not ask`() async {
    let h = Harness()
    h.location = false
    h.locationNeedsRequest = false
    let test = h.makeTest()
    #expect(test.missingRequirements() == [.location])
    #expect(!test.canStart())
    await test.start()
    #expect(h.locationRequests == 0)
    #expect(h.discoverCalls == 0)
    #expect(test.state == .idle)
  }

  @Test
  func `location allowed starts the test without asking`() async {
    let h = Harness()
    h.location = true
    h.locationNeedsRequest = false
    let test = h.makeTest()
    #expect(test.canStart())
    await test.start()
    #expect(h.locationRequests == 0)
    #expect(h.discoverCalls == 1)
    #expect(test.lastStartedAt != nil)
  }

  @Test(arguments: CoverageActiveTest.Requirement.allCases)
  func `a missing requirement blocks the test and sends nothing`(requirement: CoverageActiveTest.Requirement) async {
    let h = Harness()
    switch requirement {
    case .consent: h.consent = false
    case .companion: h.companion = false
    case .location: h.location = false
    }
    let test = h.makeTest()
    #expect(!test.canStart())
    await test.start()
    #expect(h.discoverCalls == 0)
    #expect(h.fixCalls == 0)
    #expect(test.state == .idle)
    #expect(test.lastStartedAt == nil)
    #expect(test.secondsUntilNextTest() == 0)
  }

  @Test
  func `one tap runs one discovery and queues one item per repeater`() async {
    let h = Harness()
    h.answers = [Harness.repeater(1), Harness.repeater(2)]
    let test = h.makeTest()
    await test.start()
    #expect(h.discoverCalls == 1)
    #expect(h.enqueued.count == 1)
    #expect(h.enqueued.first?.count == 2)
    #expect(h.enqueued.first?.allSatisfy { $0.kind == .disc && $0.node != nil } == true)
    #expect(test.state == .finished(.heard(nodes: 2, queued: 2)))
  }

  @Test
  func `no answer queues one none heard item`() async {
    let h = Harness()
    let test = h.makeTest()
    await test.start()
    #expect(h.enqueued.count == 1)
    #expect(h.enqueued.first?.count == 1)
    #expect(h.enqueued.first?.first?.noneHeard == true)
    #expect(test.state == .finished(.noneHeard))
  }

  @Test
  func `no position sends no request`() async {
    let h = Harness()
    h.fix = nil
    let test = h.makeTest()
    await test.start()
    #expect(h.discoverCalls == 0)
    #expect(h.enqueued.isEmpty)
    #expect(test.state == .finished(.skipped(.noFix)))
  }

  @Test
  func `a position too far from the send time is skipped and stores nothing`() async {
    let h = Harness()
    h.answers = [Harness.repeater(1)]
    h.sentAtMs = 1_800_000_000_000 + 10001
    let test = h.makeTest()
    await test.start()
    #expect(h.discoverCalls == 1)
    #expect(h.enqueued.isEmpty)
    #expect(test.state == .finished(.skipped(.noFix)))
  }

  @Test
  func `a failed request is reported`() async {
    let h = Harness()
    h.discoverFails = true
    let test = h.makeTest()
    await test.start()
    #expect(test.state == .finished(.failed))
    #expect(h.enqueued.isEmpty)
  }

  @Test
  func `an outbox that stores nothing is reported`() async {
    let h = Harness()
    h.answers = [Harness.repeater(1)]
    h.storeResult = 0
    let test = h.makeTest()
    await test.start()
    #expect(test.state == .finished(.notStored))
  }

  @Test
  func `a second test within sixty seconds does not run`() async {
    let h = Harness()
    let test = h.makeTest()
    await test.start()
    #expect(h.discoverCalls == 1)
    #expect(test.secondsUntilNextTest() == 60)
    #expect(!test.canStart())

    h.clock = h.clock.addingTimeInterval(59.5)
    #expect(test.secondsUntilNextTest() == 1)
    await test.start()
    #expect(h.discoverCalls == 1)

    h.clock = h.clock.addingTimeInterval(0.5)
    #expect(test.secondsUntilNextTest() == 0)
    #expect(test.canStart())
    await test.start()
    #expect(h.discoverCalls == 2)
  }

  @Test
  func `a failed test also starts the limit`() async {
    let h = Harness()
    h.discoverFails = true
    let test = h.makeTest()
    await test.start()
    #expect(test.secondsUntilNextTest() == 60)
    await test.start()
    #expect(h.discoverCalls == 1)
  }

  @Test
  func `a test with no position starts the limit too`() async {
    let h = Harness()
    h.fix = nil
    let test = h.makeTest()
    await test.start()
    #expect(test.secondsUntilNextTest() == 60)
  }

  @Test
  func `nothing runs until the user starts it`() {
    let h = Harness()
    let test = h.makeTest()
    #expect(test.state == .idle)
    #expect(h.discoverCalls == 0)
    #expect(h.fixCalls == 0)
  }

  @Test
  func `the result can be cleared`() async {
    let h = Harness()
    let test = h.makeTest()
    await test.start()
    test.clearResult()
    #expect(test.state == .idle)
    #expect(test.lastStartedAt != nil)
  }
}
