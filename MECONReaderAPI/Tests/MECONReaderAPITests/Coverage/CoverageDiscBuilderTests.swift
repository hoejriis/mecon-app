import Foundation
@testable import MECONReaderAPI
import Testing

private let t0: Int64 = 1_800_000_123_456

private func key(_ first: UInt8, count: Int = 32) -> Data {
  Data([first] + (1..<max(count, 1)).map { UInt8($0) }).prefix(count)
}

private func response(
  _ k: Data, _ type: CoverageDiscoveryNodeType = .repeater, snr: Double? = 6.5, rssi: Int? = -90, remote: Double? = 4.25
) -> CoverageDiscoveryResponse {
  CoverageDiscoveryResponse(publicKey: k, nodeType: type, localSnrDb: snr, localRssiDbm: rssi, remoteSnrDb: remote)
}

private func fix(lat: Double = 56.1, lon: Double = 10.2, acc: Double = 5, at ms: Int64 = t0) -> CoverageFix {
  CoverageFix(lat: lat, lon: lon, horizontalAccuracyM: acc, takenAtMs: ms)
}

private func build(_ responses: [CoverageDiscoveryResponse], _ f: CoverageFix?, at ms: Int64 = t0, radio: CoverageRadio? = nil) -> CoverageDiscBuildResult {
  CoverageDiscBuilder.build(result: CoverageDiscoveryResult(sentAtMs: ms, responses: responses, radio: radio), fix: f, random: FakeRandom(seed: 1))
}

private func items(_ r: CoverageDiscBuildResult) -> [CoverageObservation] {
  if case let .items(list, _) = r { return list }
  return []
}

private func ignored(_ r: CoverageDiscBuildResult) -> Int? {
  if case let .items(_, n) = r { return n }
  return nil
}

@Suite(.timeLimit(.minutes(1))) struct CoverageDiscBuilderTests {
  @Test func `a repeater answer becomes one valid disc node`() throws {
    let list = items(build([response(key(0xAB))], fix()))
    check(list.count, 1)
    let o = try #require(list.first)
    check(o.kind, .disc)
    check(o.noneHeard, nil)
    check(o.node?.repeaterID, "AB")
    check(o.node?.idBytes, 1)
    check(o.node?.nodeType, .REPEATER)
    check(o.node?.publicKey?.count, 64)
    check(o.node?.publicKey?.hasPrefix("AB"), true)
    check(o.node?.localSnrDb, 6.5)
    check(o.node?.localRssiDbm, -90)
    check(o.node?.remoteSnrDb, 4.25)
    check(o.position, CoveragePosition(lat: 56.1, lon: 10.2))
    check(CoverageValidator.validate(o, now: o.capturedAt), nil)
  }

  @Test func `a room is a ROOM node and other types are ignored`() {
    let r = build([response(key(1), .room), response(key(2), .other), response(key(3))], fix())
    check(items(r).map { $0.node?.nodeType }, [.ROOM, .REPEATER])
    check(ignored(r), 1)
    check(r.nodeCount, 2)
  }

  @Test func `each node gets its own observation id`() {
    let list = items(build([response(key(1)), response(key(2))], fix()))
    check(Set(list.map(\.observationID)).count, 2)
  }

  @Test func `no answer is exactly one none_heard item`() throws {
    let r = build([], fix())
    let list = items(r)
    check(list.count, 1)
    let o = try #require(list.first)
    check(o.kind, .disc)
    check(o.noneHeard, true)
    check(o.node, nil)
    check(r.nodeCount, 0)
    check(CoverageValidator.validate(o, now: o.capturedAt), nil)
  }

  @Test func `only ineligible answers also make one none_heard`() {
    let r = build([response(key(1), .other), response(key(2, count: 8))], fix())
    check(items(r).count, 1)
    check(items(r).first?.noneHeard, true)
    check(ignored(r), 2)
  }

  @Test func `a short key is ignored, a long one too`() {
    check(items(build([response(key(1, count: 8))], fix())).first?.noneHeard, true)
    check(items(build([response(key(1, count: 33))], fix())).first?.noneHeard, true)
    check(items(build([response(key(1, count: 32))], fix())).first?.node != nil, true)
  }

  @Test func `a repeated key is recorded once`() {
    let r = build([response(key(7), snr: 1), response(key(7), snr: 9)], fix())
    check(items(r).count, 1)
    check(items(r).first?.node?.localSnrDb, 1)
    check(ignored(r), 1)
  }

  @Test func `the key is upper-case hex and the id its first byte`() {
    let k = Data([0x0F] + [UInt8](repeating: 0xEF, count: 31))
    let o = items(build([response(k)], fix())).first
    check(o?.node?.repeaterID, "0F")
    check(o?.node?.publicKey, "0F" + String(repeating: "EF", count: 31))
  }

  @Test func `absent and unusable readings are left out`() {
    let o = items(build([response(key(1), snr: nil, rssi: nil, remote: nil)], fix())).first
    check(o?.node?.localSnrDb, nil)
    check(o?.node?.localRssiDbm, nil)
    check(o?.node?.remoteSnrDb, nil)
    let p = items(build([response(key(2), snr: .nan, rssi: 0, remote: .infinity)], fix())).first
    check(p?.node?.localSnrDb, nil)
    check(p?.node?.localRssiDbm, nil)
    check(p?.node?.remoteSnrDb, nil)
    check(items(build([response(key(3), rssi: -1)], fix())).first?.node?.localRssiDbm, -1)
    check(items(build([response(key(3), snr: 0)], fix())).first?.node?.localSnrDb, 0)
  }

  @Test func `no fix or a bad fix skips the whole test`() {
    check(build([response(key(1))], nil), .skipped(.noFix))
    check(build([], nil), .skipped(.noFix))
    check(build([response(key(1))], fix(acc: 50.1)), .skipped(.noFix))
    check(build([response(key(1))], fix(acc: 50)).nodeCount, 1)
    check(build([response(key(1))], fix(lat: 0, lon: 0)), .skipped(.noFix))
    check(build([response(key(1))], fix(at: t0 - 10001)), .skipped(.noFix))
    check(build([response(key(1))], fix(at: t0 + 10001)), .skipped(.noFix))
    check(build([response(key(1))], fix(at: t0 + 10000)).nodeCount, 1)
  }

  @Test func `captured_at is the send time in whole seconds`() {
    let r = build([response(key(1))], fix(at: 1_800_000_000_999), at: 1_800_000_000_999)
    check(items(r).first?.capturedAt, 1_800_000_000)
  }

  @Test func `the radio preset is carried`() {
    let radio = CoverageRadio(frequencyMHz: 869.618, bandwidthKHz: 62.5, spreadingFactor: 8, codingRate: 8)
    check(items(build([response(key(1))], fix(), radio: radio)).first?.radio, radio)
    check(items(build([], fix(), radio: radio)).first?.radio, radio)
  }

  @Test func `a too early send time is the invalid guard`() {
    check(build([response(key(1))], fix(at: 1_000_000), at: 1_000_000), .skipped(.invalid))
  }
}
