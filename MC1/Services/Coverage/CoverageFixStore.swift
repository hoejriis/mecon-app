import Foundation
import MECONReaderAPI

/// A small, bounded history of recent phone location fixes.
///
/// Captured receptions reach their sink in batches some time after they were heard, so a reception
/// is matched to the fix nearest in time to its own `receivedAtMs`, never to the latest fix.
struct CoverageFixHistory: Sendable, Equatable {
  /// Fixes older than this, measured from the newest fix, are dropped.
  static let maxSpanMs: Int64 = 120_000
  /// The most fixes kept.
  static let maxCount = 300

  /// Ordered by `takenAtMs`, oldest first.
  private(set) var fixes: [CoverageFix] = []

  mutating func add(_ fix: CoverageFix) {
    // Fixes normally arrive in time order; an older one is inserted where it belongs.
    var index = fixes.count
    while index > 0, fixes[index - 1].takenAtMs > fix.takenAtMs {
      index -= 1
    }
    fixes.insert(fix, at: index)
    evict()
  }

  /// The fix taken closest in time to `receivedAtMs`, whether before or after it. An exact tie goes to the earlier fix.
  func closestFix(to receivedAtMs: Int64) -> CoverageFix? {
    var best: CoverageFix?
    var bestDistance = UInt64.max
    for fix in fixes {
      let distance = Self.distance(fix.takenAtMs, receivedAtMs)
      if distance < bestDistance {
        best = fix
        bestDistance = distance
      }
    }
    return best
  }

  mutating func removeAll() {
    fixes.removeAll()
  }

  private mutating func evict() {
    if let newest = fixes.last?.takenAtMs {
      let (cutoff, overflow) = newest.subtractingReportingOverflow(Self.maxSpanMs)
      if !overflow {
        fixes.removeAll { $0.takenAtMs < cutoff }
      }
    }
    if fixes.count > Self.maxCount {
      fixes.removeFirst(fixes.count - Self.maxCount)
    }
  }

  private static func distance(_ lhs: Int64, _ rhs: Int64) -> UInt64 {
    let (delta, overflow) = lhs.subtractingReportingOverflow(rhs)
    return overflow ? UInt64.max : delta.magnitude
  }
}

/// `CoverageFixHistory` behind a lock: location updates add to it on the main actor while the reception sink reads it elsewhere.
final class CoverageFixStore: @unchecked Sendable {
  private let lock = NSLock()
  private var history = CoverageFixHistory()

  func add(_ fix: CoverageFix) {
    lock.lock(); defer { lock.unlock() }
    history.add(fix)
  }

  func closestFix(to receivedAtMs: Int64) -> CoverageFix? {
    lock.lock(); defer { lock.unlock() }
    return history.closestFix(to: receivedAtMs)
  }

  func removeAll() {
    lock.lock(); defer { lock.unlock() }
    history.removeAll()
  }

  var count: Int {
    lock.lock(); defer { lock.unlock() }
    return history.fixes.count
  }
}
