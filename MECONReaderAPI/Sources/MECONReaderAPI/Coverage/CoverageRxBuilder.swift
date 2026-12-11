import Foundation

// Turns one captured radio reception and a phone location fix into one native `rx` observation, or says why not.
// It takes primitives so the package needs no radio library, and it carries nothing but the contract's `rx` fields:
// no RSSI, no packet bytes, no path beyond the one relaying hop's prefix.

/// One reception as the radio capture reports it.
public struct CoverageReception: Sendable, Equatable {
  public var receivedAtMs: Int64
  /// The packet header was read.
  public var parsed: Bool
  /// Flood or transport flood: the path lists who relayed the packet, not the route still to go.
  public var isFlood: Bool
  /// Each hop's bytes in path order; all the same length.
  public var pathHops: [Data]
  public var snrDb: Double?
  /// The connected device's key was refused, so the reception cannot be vouched for.
  public var deviceKeyRefused: Bool
  public var radio: CoverageRadio?

  public init(
    receivedAtMs: Int64, parsed: Bool, isFlood: Bool, pathHops: [Data], snrDb: Double? = nil,
    deviceKeyRefused: Bool = false, radio: CoverageRadio? = nil
  ) {
    self.receivedAtMs = receivedAtMs
    self.parsed = parsed
    self.isFlood = isFlood
    self.pathHops = pathHops
    self.snrDb = snrDb
    self.deviceKeyRefused = deviceKeyRefused
    self.radio = radio
  }
}

/// A phone location fix (WGS84).
public struct CoverageFix: Sendable, Equatable {
  public var lat: Double
  public var lon: Double
  public var horizontalAccuracyM: Double
  public var takenAtMs: Int64

  public init(lat: Double, lon: Double, horizontalAccuracyM: Double, takenAtMs: Int64) {
    self.lat = lat
    self.lon = lon
    self.horizontalAccuracyM = horizontalAccuracyM
    self.takenAtMs = takenAtMs
  }
}

public enum CoverageRxSkip: String, Sendable, Equatable, CaseIterable {
  case notParsed, notFlood, noHops, badHopSize, deviceKeyRefused, noFix
  /// The built item failed `CoverageValidator`. Not expected; kept as a guard.
  case invalid
}

public enum CoverageRxBuildResult: Sendable, Equatable {
  case item(CoverageObservation)
  case skipped(CoverageRxSkip)
}

/// How many receptions were skipped, by reason.
public struct CoverageRxSkipCounts: Sendable, Equatable {
  public private(set) var counts: [CoverageRxSkip: Int] = [:]
  public init() {}

  public mutating func record(_ reason: CoverageRxSkip) {
    counts[reason, default: 0] += 1
  }

  public subscript(reason: CoverageRxSkip) -> Int {
    counts[reason] ?? 0
  }

  public var total: Int {
    counts.values.reduce(0, +)
  }
}

public enum CoverageRxBuilder {
  /// A fix counts when it was taken at most this long before or after the reception.
  public static let maxFixAgeMs: Int64 = 10000
  /// A fix counts when its horizontal accuracy is at most this many metres.
  public static let maxFixAccuracyM: Double = 50
  public static let minHopBytes = 1
  public static let maxHopBytes = 4

  public static func build(
    reception: CoverageReception, fix: CoverageFix?, random: any CoverageRandom = SystemCoverageRandom()
  ) -> CoverageRxBuildResult {
    guard reception.parsed else { return .skipped(.notParsed) }
    guard reception.isFlood else { return .skipped(.notFlood) }
    guard let last = reception.pathHops.last else { return .skipped(.noHops) }
    let size = last.count
    guard (minHopBytes...maxHopBytes).contains(size), reception.pathHops.allSatisfy({ $0.count == size }) else {
      return .skipped(.badHopSize)
    }
    guard !reception.deviceKeyRefused else { return .skipped(.deviceKeyRefused) }
    guard let fix, fixUsable(fix, receivedAtMs: reception.receivedAtMs) else { return .skipped(.noFix) }

    let capturedAt = Int(reception.receivedAtMs >= 0 ? reception.receivedAtMs / 1000 : (reception.receivedAtMs - 999) / 1000)
    let heard = CoverageHeard(repeaterID: last.map { String(format: "%02X", $0) }.joined(), idBytes: size, snrDb: reception.snrDb)
    let item = CoverageObservation(
      observationID: CoverageObservationID.make(random: random), kind: .rx, capturedAt: capturedAt,
      position: CoveragePosition(lat: fix.lat, lon: fix.lon), radio: reception.radio, heard: [heard]
    )
    guard CoverageValidator.validate(item, now: capturedAt) == nil else { return .skipped(.invalid) }
    return .item(item)
  }

  private static func fixUsable(_ fix: CoverageFix, receivedAtMs: Int64) -> Bool {
    guard fix.lat.isFinite, fix.lon.isFinite, fix.lat >= -90, fix.lat <= 90, fix.lon >= -180, fix.lon <= 180 else { return false }
    if fix.lat == 0, fix.lon == 0 { return false }
    guard fix.horizontalAccuracyM.isFinite, fix.horizontalAccuracyM >= 0, fix.horizontalAccuracyM <= maxFixAccuracyM else { return false }
    let (delta, overflow) = fix.takenAtMs.subtractingReportingOverflow(receivedAtMs)
    return !overflow && delta.magnitude <= UInt64(maxFixAgeMs)
  }
}
