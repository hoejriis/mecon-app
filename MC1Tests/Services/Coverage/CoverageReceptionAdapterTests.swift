import Foundation
@testable import MC1
import MC1Services
import MECONReaderAPI
import Testing

@Suite("Coverage reception adapter")
struct CoverageReceptionAdapterTests {
  typealias Support = CoverageTestSupport

  @Test
  func `a flood packet is flood and carries its hops in order`() {
    let raw = Support.packet(route: .flood, hashSize: 1, hops: [[0x11], [0x22], [0x33]])
    let reception = CoverageReceptionAdapter.reception(from: Support.record(raw: raw))
    #expect(reception.parsed)
    #expect(reception.isFlood)
    #expect(reception.pathHops == [Data([0x11]), Data([0x22]), Data([0x33])])
  }

  @Test
  func `a transport flood packet is flood`() {
    let raw = Support.packet(route: .tcFlood, hashSize: 1, hops: [[0x44]])
    let reception = CoverageReceptionAdapter.reception(from: Support.record(raw: raw))
    #expect(reception.isFlood)
    #expect(reception.pathHops == [Data([0x44])])
  }

  @Test(arguments: [RouteType.direct, RouteType.tcDirect])
  func `a direct packet is not flood`(route: RouteType) {
    let raw = Support.packet(route: route, hashSize: 1, hops: [[0x11], [0x22]])
    let reception = CoverageReceptionAdapter.reception(from: Support.record(raw: raw))
    #expect(reception.parsed)
    #expect(!reception.isFlood)
  }

  @Test(arguments: [1, 2, 3])
  func `hops are split by the hash size in the path length`(hashSize: Int) {
    let hops: [[UInt8]] = (1...3).map { hop in (0..<hashSize).map { UInt8(hop * 16 + $0) } }
    let raw = Support.packet(route: .flood, hashSize: hashSize, hops: hops)
    let reception = CoverageReceptionAdapter.reception(from: Support.record(raw: raw))
    #expect(reception.pathHops.count == 3)
    #expect(reception.pathHops.allSatisfy { $0.count == hashSize })
    #expect(reception.pathHops == hops.map { Data($0) })
  }

  @Test
  func `a flood packet with no hops has an empty path`() {
    let raw = Support.packet(route: .flood, hashSize: 2, hops: [])
    let reception = CoverageReceptionAdapter.reception(from: Support.record(raw: raw))
    #expect(reception.parsed)
    #expect(reception.pathHops.isEmpty)
  }

  @Test
  func `bytes that do not parse give an unparsed reception`() {
    // An empty frame, a frame cut inside its path, and the reserved path mode 3.
    let cut = Data([0x11, 0x42, 0xAA])
    let reserved = Data([0x11, 0xC1, 0xAA, 0xBB])
    for raw in [Data(), cut, reserved] {
      let reception = CoverageReceptionAdapter.reception(from: Support.record(raw: raw))
      #expect(!reception.parsed)
      #expect(!reception.isFlood)
      #expect(reception.pathHops.isEmpty)
    }
  }

  @Test
  func `a refused device key is passed on and the other proofs are not`() {
    let raw = Support.packet(route: .flood, hops: [[0x11]])
    #expect(CoverageReceptionAdapter.reception(from: Support.record(raw: raw, key: .refused)).deviceKeyRefused)
    #expect(!CoverageReceptionAdapter.reception(from: Support.record(raw: raw, key: .proven)).deviceKeyRefused)
    #expect(!CoverageReceptionAdapter.reception(from: Support.record(raw: raw, key: .claimed)).deviceKeyRefused)
  }

  @Test
  func `snr and receive time are passed on`() {
    let raw = Support.packet(route: .flood, hops: [[0x11]])
    let reception = CoverageReceptionAdapter.reception(from: Support.record(raw: raw, receivedAtMs: 1234, snr: -3.25))
    #expect(reception.snrDb == -3.25)
    #expect(reception.receivedAtMs == 1234)
    let none = CoverageReceptionAdapter.reception(from: Support.record(raw: raw, snr: nil))
    #expect(none.snrDb == nil)
  }

  @Test
  func `radio is present only when all four fields are`() {
    let raw = Support.packet(route: .flood, hops: [[0x11]])
    let full = ObservationFields(frequencyMHz: 869.525, bandwidthKHz: 250, spreadingFactor: 11, codingRate: 5)
    let radio = CoverageReceptionAdapter.reception(from: Support.record(raw: raw, observation: full)).radio
    #expect(radio == CoverageRadio(frequencyMHz: 869.525, bandwidthKHz: 250, spreadingFactor: 11, codingRate: 5))

    let partials = [
      ObservationFields(bandwidthKHz: 250, spreadingFactor: 11, codingRate: 5),
      ObservationFields(frequencyMHz: 869.525, spreadingFactor: 11, codingRate: 5),
      ObservationFields(frequencyMHz: 869.525, bandwidthKHz: 250, codingRate: 5),
      ObservationFields(frequencyMHz: 869.525, bandwidthKHz: 250, spreadingFactor: 11),
      ObservationFields(),
    ]
    for partial in partials {
      #expect(CoverageReceptionAdapter.reception(from: Support.record(raw: raw, observation: partial)).radio == nil)
    }
    #expect(CoverageReceptionAdapter.reception(from: Support.record(raw: raw)).radio == nil)
  }

  @Test
  func `hops rejects a path that does not divide into whole hops`() {
    #expect(CoverageReceptionAdapter.hops([1, 2, 3], hashSize: 2).isEmpty)
    #expect(CoverageReceptionAdapter.hops([], hashSize: 1).isEmpty)
    #expect(CoverageReceptionAdapter.hops([1, 2], hashSize: 0).isEmpty)
  }
}
