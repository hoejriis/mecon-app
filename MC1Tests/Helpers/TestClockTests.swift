import Foundation
import Testing

@Suite("TestClock cancellation")
struct TestClockTests {
  @Test
  func `already-cancelled sleep throws and does not park`() async {
    let clock = TestClock()
    let task = Task {
      try await clock.sleep(for: .seconds(2))
    }
    task.cancel()
    var threwCancellation = false
    do {
      try await task.value
    } catch is CancellationError {
      threwCancellation = true
    } catch {
      Issue.record("expected CancellationError, got \(error)")
    }
    #expect(threwCancellation)
    #expect(clock.sleeperCount == 0)
  }

  @Test
  func `cancel after park throws and clears sleeperCount`() async throws {
    let clock = TestClock()
    let task = Task {
      try await clock.sleep(for: .seconds(2))
    }
    try await waitUntil("sleep should park") {
      clock.sleeperCount == 1
    }
    task.cancel()
    var threwCancellation = false
    do {
      try await task.value
    } catch is CancellationError {
      threwCancellation = true
    } catch {
      Issue.record("expected CancellationError, got \(error)")
    }
    #expect(threwCancellation)
    #expect(clock.sleeperCount == 0)
  }

  @Test
  func `advance still wakes an uncancelled sleeper`() async throws {
    let clock = TestClock()
    let task = Task {
      try await clock.sleep(for: .seconds(2))
    }
    try await waitUntil("sleep should park") {
      clock.sleeperCount == 1
    }
    clock.advance(by: .seconds(2))
    try await task.value
    #expect(clock.sleeperCount == 0)
  }

  @Test
  func `conditional advance refuses when a sleep parked after the count was read`() async throws {
    let clock = TestClock()
    let first = Task { try await clock.sleep(for: .seconds(5)) }
    try await waitUntil("first sleep should park") { clock.sleeperCount == 1 }
    let countBeforeSecond = clock.parkCount
    let second = Task { try await clock.sleep(for: .seconds(5)) }
    try await waitUntil("second sleep should park") { clock.sleeperCount == 2 }

    #expect(clock.parkCount == countBeforeSecond + 1)
    #expect(!clock.advanceToNextSleep(ifParkCountIs: countBeforeSecond))
    #expect(clock.sleeperCount == 2)
    #expect(clock.now.offset == .zero)

    #expect(clock.advanceToNextSleep(ifParkCountIs: clock.parkCount))
    try await first.value
    try await second.value
    #expect(clock.sleeperCount == 0)
  }

  @Test
  func `park count does not grow for a sleep that returns at once`() async throws {
    let clock = TestClock()
    try await clock.sleep(for: .zero)
    #expect(clock.parkCount == 0)
    #expect(!clock.advanceToNextSleep(ifParkCountIs: 0))
  }
}
