import Foundation
@testable import MECONReaderAPI
import Testing

private let t0: Int64 = 1_800_000_123_456

private func reception(
  at ms: Int64 = t0, parsed: Bool = true, flood: Bool = true, hops: [[UInt8]] = [[0xAB]], snr: Double? = nil,
  refused: Bool = false, radio: CoverageRadio? = nil
) -> CoverageReception {
  CoverageReception(receivedAtMs: ms, parsed: parsed, isFlood: flood, pathHops: hops.map { Data($0) }, snrDb: snr, deviceKeyRefused: refused, radio: radio)
}

private func fix(lat: Double = 56.1, lon: Double = 10.2, acc: Double = 5, at ms: Int64 = t0) -> CoverageFix {
  CoverageFix(lat: lat, lon: lon, horizontalAccuracyM: acc, takenAtMs: ms)
}

private func build(_ r: CoverageReception, _ f: CoverageFix?, seed: UInt64 = 1) -> CoverageRxBuildResult {
  CoverageRxBuilder.build(reception: r, fix: f, random: FakeRandom(seed: seed))
}

private func item(_ r: CoverageReception, _ f: CoverageFix?) -> CoverageObservation? {
  if case let .item(o) = build(r, f) { return o }
  return nil
}

private func skip(_ r: CoverageReception, _ f: CoverageFix?) -> CoverageRxSkip? {
  if case let .skipped(s) = build(r, f) { return s }
  return nil
}

@Suite(.timeLimit(.minutes(1))) struct CoverageRxBuilderTests {
  @Test func `a good reception becomes one valid rx item`() throws {
    let o = try #require(item(reception(snr: 7.5), fix()))
    check(o.kind, .rx)
    check(o.heard, [CoverageHeard(repeaterID: "AB", idBytes: 1, snrDb: 7.5)])
    check(o.position, CoveragePosition(lat: 56.1, lon: 10.2))
    check(CoverageValidator.validate(o, now: o.capturedAt), nil)
  }

  @Test func `each skip reason is reported`() {
    check(skip(reception(parsed: false), fix()), .notParsed)
    check(skip(reception(flood: false), fix()), .notFlood)
    check(skip(reception(hops: []), fix()), .noHops)
    check(skip(reception(hops: [[]]), fix()), .badHopSize)
    check(skip(reception(refused: true), fix()), .deviceKeyRefused)
    check(skip(reception(), nil), .noFix)
  }

  @Test func `hop sizes one to four pass and others are refused`() throws {
    for n in 1...4 {
      let bytes = (0..<n).map { UInt8(0x10 + $0) }
      let o = try #require(item(reception(hops: [bytes]), fix()))
      check(o.heard?.first?.idBytes, n)
      check(o.heard?.first?.repeaterID.count, n * 2)
    }
    check(skip(reception(hops: [[1, 2, 3, 4, 5]]), fix()), .badHopSize)
    check(skip(reception(hops: [[1], [2, 3]]), fix()), .badHopSize)
    check(skip(reception(hops: [[1, 2], [3]]), fix()), .badHopSize)
  }

  @Test func `the last hop is the repeater`() {
    check(item(reception(hops: [[0x01], [0x02]]), fix())?.heard?.first?.repeaterID, "02")
    check(item(reception(hops: [[0x01, 0x02], [0x03, 0x04], [0x05, 0x06]]), fix())?.heard?.first?.repeaterID, "0506")
  }

  @Test func `the repeater id is upper-case hex`() {
    check(item(reception(hops: [[0xAB, 0xCD, 0xEF, 0x0A]]), fix())?.heard?.first?.repeaterID, "ABCDEF0A")
  }

  @Test func `snr is present only when given`() {
    check(item(reception(snr: nil), fix())?.heard?.first?.snrDb, nil)
    check(item(reception(snr: -3.25), fix())?.heard?.first?.snrDb, -3.25)
  }

  @Test func `captured_at is whole seconds rounded down`() {
    check(item(reception(at: 1_800_000_000_999), fix(at: 1_800_000_000_999))?.capturedAt, 1_800_000_000)
    check(item(reception(at: 1_800_000_001_000), fix(at: 1_800_000_001_000))?.capturedAt, 1_800_000_001)
    check(item(reception(at: 1_800_000_000_001), fix(at: 1_800_000_000_001))?.capturedAt, 1_800_000_000)
  }

  @Test func `a fix 10 s away passes and 10.001 s fails, before or after`() {
    check(item(reception(), fix(at: t0 - 10000)) != nil, true)
    check(item(reception(), fix(at: t0 + 10000)) != nil, true)
    check(skip(reception(), fix(at: t0 - 10001)), .noFix)
    check(skip(reception(), fix(at: t0 + 10001)), .noFix)
    check(item(reception(), fix(at: t0 + 3000)) != nil, true)
  }

  @Test func `accuracy 50 m passes and 50.1 m fails`() {
    check(item(reception(), fix(acc: 50)) != nil, true)
    check(item(reception(), fix(acc: 0)) != nil, true)
    check(skip(reception(), fix(acc: 50.1)), .noFix)
    check(skip(reception(), fix(acc: -1)), .noFix)
    check(skip(reception(), fix(acc: .nan)), .noFix)
    check(skip(reception(), fix(acc: .infinity)), .noFix)
  }

  @Test func `an unusable position is no fix`() {
    check(skip(reception(), fix(lat: 0, lon: 0)), .noFix)
    check(item(reception(), fix(lat: 0, lon: 5)) != nil, true)
    check(item(reception(), fix(lat: 5, lon: 0)) != nil, true)
    check(skip(reception(), fix(lat: 90.1)), .noFix)
    check(skip(reception(), fix(lat: -90.1)), .noFix)
    check(skip(reception(), fix(lon: 180.1)), .noFix)
    check(skip(reception(), fix(lon: -180.1)), .noFix)
    check(skip(reception(), fix(lat: .nan)), .noFix)
    check(skip(reception(), fix(lon: .infinity)), .noFix)
    check(item(reception(), fix(lat: 90, lon: 180)) != nil, true)
  }

  @Test func `a too early capture time is the invalid guard`() {
    check(skip(reception(at: 1_000_000), fix(at: 1_000_000)), .invalid)
  }

  @Test func `skips are checked in order`() {
    check(skip(reception(parsed: false, flood: false, hops: []), nil), .notParsed)
    check(skip(reception(flood: false, hops: []), nil), .notFlood)
    check(skip(reception(hops: [[1, 2, 3, 4, 5]], refused: true), nil), .badHopSize)
    check(skip(reception(refused: true), nil), .deviceKeyRefused)
  }

  @Test func `radio is passed through when given`() {
    let radio = CoverageRadio(frequencyMHz: 869.618, bandwidthKHz: 62.5, spreadingFactor: 8, codingRate: 8)
    check(item(reception(radio: radio), fix())?.radio, radio)
    check(item(reception(radio: nil), fix())?.radio, nil)
  }

  @Test func `the id comes from the injected source and not from the inputs`() throws {
    let a = try #require(item(reception(), fix()))
    let b = try #require(item(reception(), fix()))
    check(a.observationID, b.observationID) // same seed, same id, whatever the inputs
    check(a.observationID, "n_00000000000000020000000000000003")
    guard case let .item(c) = build(reception(), fix(), seed: 100), case let .item(d) = build(reception(hops: [[0x01]]), fix(lat: 1), seed: 100) else {
      Issue.record("expected items")
      return
    }
    check(c.observationID, d.observationID)
    check(c.observationID == a.observationID, false)
    let random = FakeRandom()
    var ids = Set<String>()
    for _ in 0..<50 {
      guard case let .item(o) = CoverageRxBuilder.build(reception: reception(), fix: fix(), random: random) else { continue }
      expectTrue(CoverageValidator.isValidObservationID(o.observationID))
      ids.insert(o.observationID)
    }
    check(ids.count, 50)
  }

  @Test func `the default random source gives distinct valid ids`() {
    guard case let .item(a) = CoverageRxBuilder.build(reception: reception(), fix: fix()),
          case let .item(b) = CoverageRxBuilder.build(reception: reception(), fix: fix()) else {
      Issue.record("expected items")
      return
    }
    expectTrue(CoverageValidator.isValidObservationID(a.observationID))
    check(a.observationID == b.observationID, false)
  }

  @Test func `the encoded item has exactly the rx keys`() throws {
    let radio = CoverageRadio(frequencyMHz: 869.618, bandwidthKHz: 62.5, spreadingFactor: 8, codingRate: 8)
    let with = try #require(item(reception(snr: 1, radio: radio), fix()))
    let without = try #require(item(reception(), fix()))
    func keys(_ o: CoverageObservation) throws -> Set<String> {
      let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(o)) as? [String: Any]
      return try Set(#require(obj).keys)
    }
    try check(keys(with), ["observation_id", "kind", "captured_at", "position", "heard", "radio"])
    try check(keys(without), ["observation_id", "kind", "captured_at", "position", "heard"])
    let heard = try #require((JSONSerialization.jsonObject(with: JSONEncoder().encode(without)) as? [String: Any])?["heard"] as? [[String: Any]])
    try check(Set(#require(heard.first).keys), ["repeater_id", "id_bytes"])
    _ = try CoverageObservation.decodeStrict(JSONEncoder().encode(with))
  }

  @Test func `skip counts record each reason`() {
    var counts = CoverageRxSkipCounts()
    counts.record(.noFix)
    counts.record(.noFix)
    counts.record(.notFlood)
    check(counts[.noFix], 2)
    check(counts[.notFlood], 1)
    check(counts[.invalid], 0)
    check(counts.total, 3)
  }
}
