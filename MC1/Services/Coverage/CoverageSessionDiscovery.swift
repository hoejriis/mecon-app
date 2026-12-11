import Foundation
import MECONReaderAPI
import MeshCore

/// The radio side of the Active test: the same discovery request as the Node Discovery tool, asking repeaters and rooms,
/// with the full public key in each answer.
enum CoverageSessionDiscovery {
  /// One bit per contact type: repeaters and rooms.
  static let filter: UInt8 = (UInt8(1) << ContactType.repeater.rawValue) | (UInt8(1) << ContactType.room.rawValue)

  private static let discoverFilter = EventFilter.eventType { event in
    if case .discoverResponse = event { return true }
    return false
  }

  /// Subscribes, sends one request, collects answers carrying its tag for `window` seconds, and returns them.
  static func run(session: MeshCoreSession, window: TimeInterval) async throws -> CoverageDiscoveryResult {
    let events = await session.events(filter: discoverFilter)
    let tag = try await session.sendNodeDiscoverRequest(filter: filter, prefixOnly: false, tag: UInt32.random(in: 1...UInt32.max))
    let sentAtMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
    let tagData = withUnsafeBytes(of: tag.littleEndian) { Data($0) }
    let collector = Task { () -> [CoverageDiscoveryResponse] in
      var answers: [CoverageDiscoveryResponse] = []
      for await event in events {
        if case let .discoverResponse(response) = event, response.tag == tagData {
          answers.append(answer(from: response))
        }
      }
      return answers
    }
    defer { collector.cancel() }
    try await Task.sleep(for: .seconds(window))
    collector.cancel()
    return await CoverageDiscoveryResult(sentAtMs: sentAtMs, responses: collector.value)
  }

  static func answer(from response: DiscoverResponse) -> CoverageDiscoveryResponse {
    let type: CoverageDiscoveryNodeType = switch ContactType(rawValue: response.nodeType) {
    case .repeater: .repeater
    case .room: .room
    default: .other
    }
    // `snr` and `rssi` are what this phone's radio measured of the answer; `snrIn` is what the node measured of the request.
    return CoverageDiscoveryResponse(
      publicKey: response.publicKey, nodeType: type, localSnrDb: response.snr, localRssiDbm: response.rssi, remoteSnrDb: response.snrIn
    )
  }
}
