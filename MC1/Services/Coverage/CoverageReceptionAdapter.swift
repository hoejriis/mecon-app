import Foundation
import MC1Services
import MECONReaderAPI
import MeshCore

/// Turns a stored `CapturedReception` into the primitives `CoverageRxBuilder` takes.
///
/// The raw bytes are parsed again here and only what the builder needs is kept: the route type, the path hops,
/// the SNR, whether the device key was refused, and the radio settings when the record carries all four.
/// Nothing else of the record is passed on.
enum CoverageReceptionAdapter {
  static func reception(from record: CapturedReception) -> CoverageReception {
    let radio = radio(from: record)
    let parsedPacket = RxLogParser.parse(snr: record.snrDb, rssi: record.rssiDbm, payload: record.rawBytes)
    guard let packet = parsedPacket, let path = decodePathLen(packet.pathLength) else {
      return CoverageReception(
        receivedAtMs: record.receivedAtMs, parsed: false, isFlood: false, pathHops: [], snrDb: record.snrDb,
        deviceKeyRefused: record.deviceKey == .refused, radio: radio
      )
    }
    return CoverageReception(
      receivedAtMs: record.receivedAtMs, parsed: true, isFlood: packet.routeType.isFlood,
      pathHops: hops(packet.pathNodes, hashSize: path.hashSize), snrDb: record.snrDb,
      deviceKeyRefused: record.deviceKey == .refused, radio: radio
    )
  }

  /// The path's bytes cut into hops of `hashSize` bytes each, in path order.
  static func hops(_ nodes: [UInt8], hashSize: Int) -> [Data] {
    guard hashSize > 0, !nodes.isEmpty, nodes.count.isMultiple(of: hashSize) else { return [] }
    return stride(from: 0, to: nodes.count, by: hashSize).map { Data(nodes[$0..<$0 + hashSize]) }
  }

  private static func radio(from record: CapturedReception) -> CoverageRadio? {
    guard let frequency = record.frequencyMHz, let bandwidth = record.bandwidthKHz,
          let spreadingFactor = record.spreadingFactor, let codingRate = record.codingRate
    else { return nil }
    return CoverageRadio(frequencyMHz: frequency, bandwidthKHz: bandwidth, spreadingFactor: spreadingFactor, codingRate: codingRate)
  }
}
