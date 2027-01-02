import Foundation

// The native upload of mecon-backend's coverage-ingestion v1 contract (`POST /api/coverage/v1/observations`).
//
// The types carry exactly the contract's native item fields and nothing else: there is no member that could hold
// packet bytes, message text, a path, a hop or a source, so such a record cannot be built, encoded or stored.

public enum CoverageBounds {
  /// Observations in one request (`batch-bound`).
  public static let maxBatchObservations = 200
  /// Bytes in one request body (`batch-bound`).
  public static let maxBodyBytes = 262_144
  /// Earliest `captured_at`, 2020-01-01T00:00:00Z.
  public static let minCapturedAt = 1_577_836_800
  /// A record may be at most this far ahead of the Backend's clock (`offline-replay`).
  public static let maxFutureSkewSeconds = 300
  public static let maxHeard = 64
  public static let maxScopeNames = 33
  public static let maxScopeNameBytes = 30
  /// The route, relative to the endpoint's base URL.
  public static let nativePath = "/api/coverage/v1/observations"
}

public struct CoveragePosition: Codable, Sendable, Equatable {
  public var lat: Double
  public var lon: Double
  public init(lat: Double, lon: Double) {
    self.lat = lat
    self.lon = lon
  }
}

public struct CoverageAltitude: Codable, Sendable, Equatable {
  public enum Reference: String, Codable, Sendable { case msl, ellipsoid }
  public var meters: Int
  /// Not optional: an altitude without its vertical reference cannot be built (`altitude`).
  public var reference: Reference
  public var accuracyM: Int?
  public init(meters: Int, reference: Reference, accuracyM: Int? = nil) {
    self.meters = meters
    self.reference = reference
    self.accuracyM = accuracyM
  }

  enum CodingKeys: String, CodingKey { case meters, reference, accuracyM = "accuracy_m" }
}

public struct CoverageRadio: Codable, Sendable, Equatable {
  public var frequencyMHz: Double
  public var bandwidthKHz: Double
  public var spreadingFactor: Int
  public var codingRate: Int
  public init(frequencyMHz: Double, bandwidthKHz: Double, spreadingFactor: Int, codingRate: Int) {
    self.frequencyMHz = frequencyMHz
    self.bandwidthKHz = bandwidthKHz
    self.spreadingFactor = spreadingFactor
    self.codingRate = codingRate
  }

  enum CodingKeys: String, CodingKey {
    case frequencyMHz = "frequency_mhz", bandwidthKHz = "bandwidth_khz", spreadingFactor = "spreading_factor", codingRate = "coding_rate"
  }
}

/// A repeater heard, by the short identifier the radio reports. A prefix of a key, never an identity (`heard-repeats`).
public struct CoverageHeard: Codable, Sendable, Equatable {
  public var repeaterID: String
  public var idBytes: Int
  public var snrDb: Double?
  public init(repeaterID: String, idBytes: Int, snrDb: Double? = nil) {
    self.repeaterID = repeaterID
    self.idBytes = idBytes
    self.snrDb = snrDb
  }

  enum CodingKeys: String, CodingKey { case repeaterID = "repeater_id", idBytes = "id_bytes", snrDb = "snr_db" }
}

public struct CoverageNode: Codable, Sendable, Equatable {
  public enum NodeType: String, Codable, Sendable { case REPEATER, ROOM }
  public var repeaterID: String
  public var idBytes: Int
  public var nodeType: NodeType?
  public var publicKey: String?
  public var localSnrDb: Double?
  public var localRssiDbm: Int?
  public var remoteSnrDb: Double?
  public init(repeaterID: String, idBytes: Int, nodeType: NodeType? = nil, publicKey: String? = nil, localSnrDb: Double? = nil, localRssiDbm: Int? = nil, remoteSnrDb: Double? = nil) {
    self.repeaterID = repeaterID
    self.idBytes = idBytes
    self.nodeType = nodeType
    self.publicKey = publicKey
    self.localSnrDb = localSnrDb
    self.localRssiDbm = localRssiDbm
    self.remoteSnrDb = remoteSnrDb
  }

  enum CodingKeys: String, CodingKey {
    case repeaterID = "repeater_id", idBytes = "id_bytes", nodeType = "node_type", publicKey = "public_key"
    case localSnrDb = "local_snr_db", localRssiDbm = "local_rssi_dbm", remoteSnrDb = "remote_snr_db"
  }
}

public struct CoverageScopesReport: Codable, Sendable, Equatable {
  public var publicKey: String
  public var names: [String]
  public init(publicKey: String, names: [String]) {
    self.publicKey = publicKey
    self.names = names
  }

  enum CodingKeys: String, CodingKey { case publicKey = "public_key", names }
}

public enum CoverageKind: String, Codable, Sendable, CaseIterable {
  case tx, rx, disc, trace, defer_ = "defer", scopes
}

public enum CoverageHeld: String, Codable, Sendable { case tx, disc }

/// One native observation. The observer's own position and what its radio measured; never content.
public struct CoverageObservation: Codable, Sendable, Equatable {
  public var observationID: String
  public var kind: CoverageKind
  public var capturedAt: Int
  public var position: CoveragePosition
  public var altitude: CoverageAltitude?
  public var radio: CoverageRadio?
  public var externalAntenna: Bool?
  public var noiseFloorDbm: Int?
  public var txPowerW: Double?
  public var contactPrefix: String?
  public var zoneCode: String?
  public var heard: [CoverageHeard]?
  public var node: CoverageNode?
  /// Only `true` is ever valid; it marks a discovery nothing answered.
  public var noneHeard: Bool?
  public var held: CoverageHeld?
  public var scopes: CoverageScopesReport?

  public init(
    observationID: String, kind: CoverageKind, capturedAt: Int, position: CoveragePosition,
    altitude: CoverageAltitude? = nil, radio: CoverageRadio? = nil, externalAntenna: Bool? = nil, noiseFloorDbm: Int? = nil,
    txPowerW: Double? = nil, contactPrefix: String? = nil, zoneCode: String? = nil, heard: [CoverageHeard]? = nil,
    node: CoverageNode? = nil, noneHeard: Bool? = nil, held: CoverageHeld? = nil, scopes: CoverageScopesReport? = nil
  ) {
    self.observationID = observationID
    self.kind = kind
    self.capturedAt = capturedAt
    self.position = position
    self.altitude = altitude
    self.radio = radio
    self.externalAntenna = externalAntenna
    self.noiseFloorDbm = noiseFloorDbm
    self.txPowerW = txPowerW
    self.contactPrefix = contactPrefix
    self.zoneCode = zoneCode
    self.heard = heard
    self.node = node
    self.noneHeard = noneHeard
    self.held = held
    self.scopes = scopes
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case observationID = "observation_id", kind, capturedAt = "captured_at", position, altitude, radio
    case externalAntenna = "external_antenna", noiseFloorDbm = "noise_floor_dbm", txPowerW = "tx_power_w"
    case contactPrefix = "contact_prefix", zoneCode = "zone_code", heard, node, noneHeard = "none_heard", held, scopes
  }

  /// The wire names of every member this type has. Anything else in a JSON object is not an observation field.
  static let wireNames = Set(CodingKeys.allCases.map(\.rawValue))

  /// A key whose name says message content, packet bytes, a path, a hop or a relay. The contract rejects these
  /// with `content_not_accepted` (`no-content`); this client never encodes one and refuses to decode one.
  static func isContentKey(_ key: String) -> Bool {
    ["text", "message", "msg", "content", "payload", "body", "raw", "packet", "bytes", "decrypted", "plaintext", "ciphertext", "route", "path", "hop", "hops", "relay"]
      .contains(key.lowercased())
  }
}

/// A failure to read an observation from JSON written by something else.
public enum CoverageDecodingError: Error, Equatable, Sendable {
  case notAnObject
  /// A key that says content, packet bytes or a route (`no-content`).
  case contentNotAccepted(String)
  /// A key this version of the contract does not know, `source_id` included (`native-strict`, `attribution`).
  case unknownField(String)
}

public extension CoverageObservation {
  /// Decodes one observation and refuses an object with a member the contract does not have, as the Backend does.
  static func decodeStrict(_ data: Data) throws -> CoverageObservation {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CoverageDecodingError.notAnObject }
    for key in object.keys.sorted() {
      if isContentKey(key) { throw CoverageDecodingError.contentNotAccepted(key) }
      if !wireNames.contains(key) { throw CoverageDecodingError.unknownField(key) }
    }
    return try JSONDecoder().decode(CoverageObservation.self, from: data)
  }
}

/// `{"observations": [...]}`.
public struct CoverageUploadRequest: Codable, Sendable, Equatable {
  public var observations: [CoverageObservation]
  public init(observations: [CoverageObservation]) {
    self.observations = observations
  }
}

public struct CoverageItemResult: Encodable, Sendable, Equatable {
  public enum Status: String, Codable, Sendable { case accepted, duplicate, rejected, ignored }
  public var index: Int
  public var status: Status
  /// Absent on a rejected item, so a result is matched to the batch by `index`.
  public var observationID: String?
  public var reason: String?
  public var retryable: Bool?

  enum CodingKeys: String, CodingKey { case index, status, observationID = "observation_id", reason, retryable }
}

public struct CoverageUploadResult: Encodable, Sendable, Equatable {
  public var durable: Bool
  public var accepted: Int
  public var duplicate: Int
  public var rejected: Int
  public var ignored: Int
  public var results: [CoverageItemResult]
}

/// The Reader API's error body, `{code, message, request_id, retryable}`.
public struct CoverageErrorBody: Encodable, Sendable, Equatable {
  public var code: String
  public var message: String?
  public var requestID: String?
  public var retryable: Bool?

  enum CodingKeys: String, CodingKey { case code, message, requestID = "request_id", retryable }
}
