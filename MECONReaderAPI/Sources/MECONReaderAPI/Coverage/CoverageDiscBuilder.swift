import Foundation

// Turns the answers to one node discovery request and a phone location fix into native `disc` observations.
// It takes primitives so the package needs no radio library. A repeater or room that answered becomes one `node`
// with its short identifier and full key; a discovery nothing eligible answered becomes one `none_heard` item.

/// What kind of node answered a discovery.
public enum CoverageDiscoveryNodeType: Sendable, Equatable {
  case repeater, room
  /// Any other kind of node (a chat client, a sensor); it is not coverage and is not recorded.
  case other
}

/// One node's answer to a discovery request.
public struct CoverageDiscoveryResponse: Sendable, Equatable {
  /// The node's public key. Only a full 32-byte key is recorded.
  public var publicKey: Data
  public var nodeType: CoverageDiscoveryNodeType
  /// What this phone's radio measured of the answer.
  public var localSnrDb: Double?
  public var localRssiDbm: Int?
  /// What the node measured of the request.
  public var remoteSnrDb: Double?

  public init(
    publicKey: Data, nodeType: CoverageDiscoveryNodeType, localSnrDb: Double? = nil, localRssiDbm: Int? = nil, remoteSnrDb: Double? = nil
  ) {
    self.publicKey = publicKey
    self.nodeType = nodeType
    self.localSnrDb = localSnrDb
    self.localRssiDbm = localRssiDbm
    self.remoteSnrDb = remoteSnrDb
  }
}

/// A finished discovery: when the request was sent and everything that answered within the window.
public struct CoverageDiscoveryResult: Sendable, Equatable {
  public var sentAtMs: Int64
  public var responses: [CoverageDiscoveryResponse]
  public var radio: CoverageRadio?

  public init(sentAtMs: Int64, responses: [CoverageDiscoveryResponse], radio: CoverageRadio? = nil) {
    self.sentAtMs = sentAtMs
    self.responses = responses
    self.radio = radio
  }
}

public enum CoverageDiscSkip: String, Sendable, Equatable, CaseIterable {
  case noFix
  /// A built item failed `CoverageValidator`. Not expected; kept as a guard.
  case invalid
}

public enum CoverageDiscBuildResult: Sendable, Equatable {
  /// The items to queue: one per eligible node, or exactly one `none_heard`. `ignoredResponses` counts answers not recorded
  /// (other node types, short keys, a repeated key).
  case items([CoverageObservation], ignoredResponses: Int)
  case skipped(CoverageDiscSkip)

  /// The number of repeaters and rooms recorded.
  public var nodeCount: Int {
    guard case let .items(items, _) = self else { return 0 }
    return items.filter { $0.node != nil }.count
  }
}

public enum CoverageDiscBuilder {
  /// The bytes of the key kept as the short identifier.
  public static let idBytes = 1
  public static let keyBytes = 32

  public static func build(
    result: CoverageDiscoveryResult, fix: CoverageFix?, random: any CoverageRandom = SystemCoverageRandom()
  ) -> CoverageDiscBuildResult {
    guard let fix, CoverageRxBuilder.fixUsable(fix, receivedAtMs: result.sentAtMs) else { return .skipped(.noFix) }
    let sentSeconds = result.sentAtMs >= 0 ? result.sentAtMs / 1000 : (result.sentAtMs - 999) / 1000
    guard let capturedAt = Int(exactly: sentSeconds) else { return .skipped(.invalid) }
    let position = CoveragePosition(lat: fix.lat, lon: fix.lon)

    var items: [CoverageObservation] = []
    var seen = Set<Data>()
    var ignored = 0
    for response in result.responses {
      guard let nodeType = nodeType(response.nodeType), response.publicKey.count == keyBytes, seen.insert(response.publicKey).inserted else {
        ignored += 1
        continue
      }
      let key = response.publicKey.map { String(format: "%02X", $0) }.joined()
      let node = CoverageNode(
        repeaterID: String(key.prefix(idBytes * 2)), idBytes: idBytes, nodeType: nodeType, publicKey: key,
        localSnrDb: finite(response.localSnrDb), localRssiDbm: response.localRssiDbm.flatMap { $0 < 0 ? $0 : nil },
        remoteSnrDb: finite(response.remoteSnrDb)
      )
      items.append(CoverageObservation(
        observationID: CoverageObservationID.make(random: random), kind: .disc, capturedAt: capturedAt, position: position,
        radio: result.radio, node: node
      ))
    }
    if items.isEmpty {
      items.append(CoverageObservation(
        observationID: CoverageObservationID.make(random: random), kind: .disc, capturedAt: capturedAt, position: position,
        radio: result.radio, noneHeard: true
      ))
    }
    guard items.allSatisfy({ CoverageValidator.validate($0, now: capturedAt) == nil }) else { return .skipped(.invalid) }
    return .items(items, ignoredResponses: ignored)
  }

  private static func nodeType(_ type: CoverageDiscoveryNodeType) -> CoverageNode.NodeType? {
    switch type {
    case .repeater: .REPEATER
    case .room: .ROOM
    case .other: nil
    }
  }

  private static func finite(_ value: Double?) -> Double? {
    guard let value, value.isFinite else { return nil }
    return value
  }
}
