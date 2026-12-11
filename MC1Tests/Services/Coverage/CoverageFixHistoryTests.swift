@testable import MC1
import MECONReaderAPI
import Testing

@Suite("Coverage fix history")
struct CoverageFixHistoryTests {
  private func fix(_ ms: Int64, lat: Double = 55) -> CoverageFix {
    CoverageTestSupport.fix(at: ms, lat: lat)
  }

  @Test
  func `empty history has no closest fix`() {
    #expect(CoverageFixHistory().closestFix(to: 1000) == nil)
  }

  @Test
  func `closest fix is the nearest in time before or after the reception`() {
    var history = CoverageFixHistory()
    history.add(fix(10000, lat: 1))
    history.add(fix(20000, lat: 2))
    history.add(fix(30000, lat: 3))

    #expect(history.closestFix(to: 10400)?.lat == 1)
    #expect(history.closestFix(to: 14900)?.lat == 1)
    #expect(history.closestFix(to: 15100)?.lat == 2)
    #expect(history.closestFix(to: 29000)?.lat == 3)
    // Before every fix and after every fix.
    #expect(history.closestFix(to: 0)?.lat == 1)
    #expect(history.closestFix(to: 90000)?.lat == 3)
  }

  @Test
  func `a reception is matched by its own time, not the latest fix`() {
    var history = CoverageFixHistory()
    history.add(fix(10000, lat: 1))
    history.add(fix(60000, lat: 2))
    #expect(history.closestFix(to: 10500)?.lat == 1)
  }

  @Test
  func `an exact tie goes to the earlier fix`() {
    var history = CoverageFixHistory()
    history.add(fix(10000, lat: 1))
    history.add(fix(20000, lat: 2))
    #expect(history.closestFix(to: 15000)?.lat == 1)
  }

  @Test
  func `an older fix arriving late is ordered by its time`() {
    var history = CoverageFixHistory()
    history.add(fix(30000, lat: 3))
    history.add(fix(10000, lat: 1))
    history.add(fix(20000, lat: 2))
    #expect(history.fixes.map(\.takenAtMs) == [10000, 20000, 30000])
    #expect(history.closestFix(to: 19000)?.lat == 2)
  }

  @Test
  func `fixes older than the span behind the newest are dropped`() {
    var history = CoverageFixHistory()
    history.add(fix(0))
    history.add(fix(60000))
    history.add(fix(CoverageFixHistory.maxSpanMs))
    // Exactly at the span is kept.
    #expect(history.fixes.map(\.takenAtMs) == [0, 60000, CoverageFixHistory.maxSpanMs])
    history.add(fix(CoverageFixHistory.maxSpanMs + 1))
    #expect(history.fixes.map(\.takenAtMs) == [60000, CoverageFixHistory.maxSpanMs, CoverageFixHistory.maxSpanMs + 1])
  }

  @Test
  func `the count is capped and the oldest go first`() {
    var history = CoverageFixHistory()
    let total = CoverageFixHistory.maxCount + 50
    for index in 0..<total {
      history.add(fix(Int64(index) * 10))
    }
    #expect(history.fixes.count == CoverageFixHistory.maxCount)
    #expect(history.fixes.first?.takenAtMs == Int64(50) * 10)
    #expect(history.fixes.last?.takenAtMs == Int64(total - 1) * 10)
  }

  @Test
  func `removeAll empties the history`() {
    var history = CoverageFixHistory()
    history.add(fix(1000))
    history.removeAll()
    #expect(history.fixes.isEmpty)
    #expect(history.closestFix(to: 1000) == nil)
  }

  @Test
  func `the locked store matches the history`() {
    let store = CoverageFixStore()
    store.add(fix(10000, lat: 1))
    store.add(fix(20000, lat: 2))
    #expect(store.count == 2)
    #expect(store.closestFix(to: 19000)?.lat == 2)
    store.removeAll()
    #expect(store.closestFix(to: 19000) == nil)
  }
}
