import Foundation
import MC1Services
import MECONReaderAPI
import MeshCore

/// Builds raw packets and captured records for the coverage tests.
enum CoverageTestSupport {
  static let epoch = UUID()

  /// A packet: header, optional transport code, path length, path hops, then a small payload.
  static func packet(route: RouteType, hashSize: Int = 1, hops: [[UInt8]] = [], payloadType: UInt8 = 4) -> Data {
    var bytes: [UInt8] = [route.rawValue | (payloadType << 2)]
    if route.hasTransportCode { bytes += [0xAA, 0xBB, 0xCC, 0xDD] }
    bytes.append(encodePathLen(hashSize: hashSize, hopCount: hops.count))
    for hop in hops {
      bytes += hop
    }
    bytes += [0x01, 0x02, 0x03]
    return Data(bytes)
  }

  static func record(
    raw: Data, receivedAtMs: Int64 = 1_700_000_000_000, snr: Double? = 6.5, key: DeviceKeyProof = .claimed,
    observation: ObservationFields? = nil, sequence: UInt64 = 1
  ) -> CapturedReception {
    CapturedReception(
      sequence: sequence, sessionEpoch: epoch, deviceKeyHex: nil, deviceKey: key, receivedAtMs: receivedAtMs, rawBytes: raw,
      snrDb: snr, rssiDbm: -90, parsed: true, payloadType: 4, routeType: raw.first.map { $0 & 0x03 },
      source: observation == nil ? .rxLog : .observations, observation: observation
    )
  }

  static func fix(at takenAtMs: Int64, lat: Double = 55.6761, lon: Double = 12.5683, accuracy: Double = 5) -> CoverageFix {
    CoverageFix(lat: lat, lon: lon, horizontalAccuracyM: accuracy, takenAtMs: takenAtMs)
  }
}
