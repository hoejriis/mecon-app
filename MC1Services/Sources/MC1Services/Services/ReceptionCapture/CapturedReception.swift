import Foundation

/// Where a captured reception came from.
public enum ReceptionSource: String, Codable, Sendable, Equatable {
  /// The Companion's raw-log push (0x88): SNR, RSSI and the raw bytes.
  case rxLog = "rx_log"
  /// The MECON device interface's `observations` stream: the raw bytes with the device's fingerprint,
  /// radio settings, handling outcome and its own sequence numbers.
  case observations
}

/// How far the device key on a captured record is proven.
public enum DeviceKeyProof: String, Codable, Sendable, Equatable {
  /// The device signed a fresh challenge from this app with this key, or signed this event with it.
  case proven
  /// Only what the device reports about itself: no proof was offered or asked for.
  case claimed
  /// A proof was offered and failed: a bad signature, a different key, a wrong challenge or a replayed event.
  case refused
}

/// One packet heard by the connected Companion, recorded locally for later observation.
///
/// Holds the raw RF bytes exactly as pushed by the device plus the radio metadata.
/// It carries no decrypted content and no location.
///
/// Records written before `source` existed decode as `.rxLog`, every field added with the
/// observations source is optional, and records written before `deviceKey` existed decode as `.claimed`,
/// so files stored by earlier versions still load.
public struct CapturedReception: Codable, Sendable, Equatable, Identifiable {
  /// Stable id of this reception.
  public let id: UUID
  /// Sequence number within the capture session, starting at 1 and rising by 1 per captured frame.
  public let sequence: UInt64
  /// Identifies one enabled-to-disabled capture session; `sequence` restarts with each epoch.
  public let sessionEpoch: UUID
  /// Hex of the public key the device reports for itself; `deviceKey` says whether it is proven.
  public let deviceKeyHex: String?
  /// Whether `deviceKeyHex` is proven for this record.
  public let deviceKey: DeviceKeyProof
  /// True only when `deviceKey` is `.proven`. Still written so that earlier versions of the app read new files.
  public let deviceKeyAuthenticated: Bool
  /// Receive time in milliseconds since the Unix epoch (UTC), from the service clock.
  public let receivedAtMs: Int64
  /// The raw RF packet bytes, unchanged.
  public let rawBytes: Data
  /// Signal-to-noise ratio in dB, when the frame carried one.
  public let snrDb: Double?
  /// Received signal strength in dBm, when the frame carried one.
  public let rssiDbm: Int?
  /// Whether the packet parser understood the frame.
  public let parsed: Bool
  /// Wire payload-type nibble (0-15), present only when parsed.
  public let payloadType: UInt8?
  /// Route type raw value (0 = transport flood, 1 = flood, 2 = direct, 3 = transport direct), present only when parsed.
  /// For an observation both this and `payloadType` are what the frame's header claims, as the device read it.
  public let routeType: UInt8?
  /// Which device push produced this record.
  public let source: ReceptionSource
  /// Observations only: the device's packet fingerprint (16 hex digits), absent when the frame was not a valid packet.
  public let fingerprintHex: String?
  /// Observations only: the radio frequency in MHz the device last applied.
  public let frequencyMHz: Double?
  /// Observations only: the radio bandwidth in kHz the device last applied.
  public let bandwidthKHz: Double?
  /// Observations only: the spreading factor (5-12) the device last applied.
  public let spreadingFactor: Int?
  /// Observations only: the coding-rate denominator (5-8) the device last applied.
  public let codingRate: Int?
  /// Observations only: what handling the packet came to on the device (`forwarded`, `duplicate`, ...), as sent.
  public let outcome: String?
  /// Observations only: the hops recorded in the frame's path, as the device read them.
  public let pathLength: Int?
  /// Observations only: the device's boot counter for this event.
  public let deviceEpoch: Int64?
  /// Observations only: the device's sequence number of this event within `deviceEpoch`.
  public let deviceSequence: Int64?
  /// Observations only: the device's clock in Unix seconds, when it was set.
  public let deviceTimestamp: Int64?
  /// Observations only: packets the device did not send since its previous observation event.
  public let deviceDropped: Int?

  public init(
    id: UUID = UUID(),
    sequence: UInt64,
    sessionEpoch: UUID,
    deviceKeyHex: String?,
    deviceKey: DeviceKeyProof = .claimed,
    receivedAtMs: Int64,
    rawBytes: Data,
    snrDb: Double?,
    rssiDbm: Int?,
    parsed: Bool,
    payloadType: UInt8?,
    routeType: UInt8?,
    source: ReceptionSource = .rxLog,
    observation: ObservationFields? = nil
  ) {
    self.id = id
    self.sequence = sequence
    self.sessionEpoch = sessionEpoch
    self.deviceKeyHex = deviceKeyHex
    self.deviceKey = deviceKey
    deviceKeyAuthenticated = deviceKey == .proven
    self.receivedAtMs = receivedAtMs
    self.rawBytes = rawBytes
    self.snrDb = snrDb
    self.rssiDbm = rssiDbm
    self.parsed = parsed
    self.payloadType = payloadType
    self.routeType = routeType
    self.source = source
    fingerprintHex = observation?.fingerprintHex
    frequencyMHz = observation?.frequencyMHz
    bandwidthKHz = observation?.bandwidthKHz
    spreadingFactor = observation?.spreadingFactor
    codingRate = observation?.codingRate
    outcome = observation?.outcome
    pathLength = observation?.pathLength
    deviceEpoch = observation?.deviceEpoch
    deviceSequence = observation?.deviceSequence
    deviceTimestamp = observation?.deviceTimestamp
    deviceDropped = observation?.deviceDropped
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    sequence = try container.decode(UInt64.self, forKey: .sequence)
    sessionEpoch = try container.decode(UUID.self, forKey: .sessionEpoch)
    deviceKeyHex = try container.decodeIfPresent(String.self, forKey: .deviceKeyHex)
    // Written before the proof existed: nothing was proven then. The stored flag is not trusted on its own.
    deviceKey = try container.decodeIfPresent(DeviceKeyProof.self, forKey: .deviceKey) ?? .claimed
    deviceKeyAuthenticated = deviceKey == .proven
    receivedAtMs = try container.decode(Int64.self, forKey: .receivedAtMs)
    rawBytes = try container.decode(Data.self, forKey: .rawBytes)
    snrDb = try container.decodeIfPresent(Double.self, forKey: .snrDb)
    rssiDbm = try container.decodeIfPresent(Int.self, forKey: .rssiDbm)
    parsed = try container.decode(Bool.self, forKey: .parsed)
    payloadType = try container.decodeIfPresent(UInt8.self, forKey: .payloadType)
    routeType = try container.decodeIfPresent(UInt8.self, forKey: .routeType)
    // Written before the observations source existed: those records all came from the raw-log push.
    source = try container.decodeIfPresent(ReceptionSource.self, forKey: .source) ?? .rxLog
    fingerprintHex = try container.decodeIfPresent(String.self, forKey: .fingerprintHex)
    frequencyMHz = try container.decodeIfPresent(Double.self, forKey: .frequencyMHz)
    bandwidthKHz = try container.decodeIfPresent(Double.self, forKey: .bandwidthKHz)
    spreadingFactor = try container.decodeIfPresent(Int.self, forKey: .spreadingFactor)
    codingRate = try container.decodeIfPresent(Int.self, forKey: .codingRate)
    outcome = try container.decodeIfPresent(String.self, forKey: .outcome)
    pathLength = try container.decodeIfPresent(Int.self, forKey: .pathLength)
    deviceEpoch = try container.decodeIfPresent(Int64.self, forKey: .deviceEpoch)
    deviceSequence = try container.decodeIfPresent(Int64.self, forKey: .deviceSequence)
    deviceTimestamp = try container.decodeIfPresent(Int64.self, forKey: .deviceTimestamp)
    deviceDropped = try container.decodeIfPresent(Int.self, forKey: .deviceDropped)
  }

  enum CodingKeys: String, CodingKey {
    case id
    case sequence
    case sessionEpoch = "session_epoch"
    case deviceKeyHex = "device_key_hex"
    case deviceKey = "device_key"
    case deviceKeyAuthenticated = "device_key_authenticated"
    case receivedAtMs = "received_at_ms"
    case rawBytes = "raw_bytes"
    case snrDb = "snr_db"
    case rssiDbm = "rssi_dbm"
    case parsed
    case payloadType = "payload_type"
    case routeType = "route_type"
    case source
    case fingerprintHex = "fp"
    case frequencyMHz = "freq_mhz"
    case bandwidthKHz = "bw_khz"
    case spreadingFactor = "sf"
    case codingRate = "cr"
    case outcome
    case pathLength = "path_len"
    case deviceEpoch = "device_epoch"
    case deviceSequence = "device_seq"
    case deviceTimestamp = "device_ts"
    case deviceDropped = "device_dropped"
  }
}

/// The fields only an observations event carries, grouped so the record's initializer stays short.
public struct ObservationFields: Sendable, Equatable {
  public var fingerprintHex: String?
  public var frequencyMHz: Double?
  public var bandwidthKHz: Double?
  public var spreadingFactor: Int?
  public var codingRate: Int?
  public var outcome: String?
  public var pathLength: Int?
  public var deviceEpoch: Int64?
  public var deviceSequence: Int64?
  public var deviceTimestamp: Int64?
  public var deviceDropped: Int?

  public init(
    fingerprintHex: String? = nil,
    frequencyMHz: Double? = nil,
    bandwidthKHz: Double? = nil,
    spreadingFactor: Int? = nil,
    codingRate: Int? = nil,
    outcome: String? = nil,
    pathLength: Int? = nil,
    deviceEpoch: Int64? = nil,
    deviceSequence: Int64? = nil,
    deviceTimestamp: Int64? = nil,
    deviceDropped: Int? = nil
  ) {
    self.fingerprintHex = fingerprintHex
    self.frequencyMHz = frequencyMHz
    self.bandwidthKHz = bandwidthKHz
    self.spreadingFactor = spreadingFactor
    self.codingRate = codingRate
    self.outcome = outcome
    self.pathLength = pathLength
    self.deviceEpoch = deviceEpoch
    self.deviceSequence = deviceSequence
    self.deviceTimestamp = deviceTimestamp
    self.deviceDropped = deviceDropped
  }
}

/// Counters and identity of the reception capture, for a status surface or a test.
public struct ReceptionCaptureStatus: Sendable, Equatable {
  public var enabled: Bool
  public var capturedCount: Int
  public var deliveredCount: Int
  /// Records discarded because the buffer was full.
  public var droppedCount: Int
  public var sinkFailureCount: Int
  public var lastReceivedAtMs: Int64?
  /// Public key the device reports for itself.
  public var deviceKeyHex: String?
  /// Whether the device proved `deviceKeyHex` on this capture session.
  public var deviceKeyProof: DeviceKeyProof
  /// Signatures that failed: a refused device-key proof, and observation events whose signature failed or was replayed.
  public var signatureFailureCount: Int
  /// Whether the device advertised the `observations` stream and the subscription to it is running.
  public var observationsActive: Bool
  /// Observations the device reported it did not send (its own `dropped` counts, over the stream's rate).
  public var deviceDroppedCount: Int
  /// Observation events missing from the device's sequence (dropped on the link's queue), within one device epoch.
  public var deviceSequenceGapCount: Int

  public init(
    enabled: Bool = false,
    capturedCount: Int = 0,
    deliveredCount: Int = 0,
    droppedCount: Int = 0,
    sinkFailureCount: Int = 0,
    lastReceivedAtMs: Int64? = nil,
    deviceKeyHex: String? = nil,
    deviceKeyProof: DeviceKeyProof = .claimed,
    signatureFailureCount: Int = 0,
    observationsActive: Bool = false,
    deviceDroppedCount: Int = 0,
    deviceSequenceGapCount: Int = 0
  ) {
    self.enabled = enabled
    self.capturedCount = capturedCount
    self.deliveredCount = deliveredCount
    self.droppedCount = droppedCount
    self.sinkFailureCount = sinkFailureCount
    self.lastReceivedAtMs = lastReceivedAtMs
    self.deviceKeyHex = deviceKeyHex
    self.deviceKeyProof = deviceKeyProof
    self.signatureFailureCount = signatureFailureCount
    self.observationsActive = observationsActive
    self.deviceDroppedCount = deviceDroppedCount
    self.deviceSequenceGapCount = deviceSequenceGapCount
  }
}

/// Receives batches of captured receptions. Implementations may be slow or fail; the capture never waits on them in its event loop.
public protocol ReceptionSink: Sendable {
  func deliver(_ batch: [CapturedReception]) async throws
}

/// Keeps delivered batches in memory. For tests and diagnostics.
public actor InMemoryReceptionSink: ReceptionSink {
  public private(set) var received: [CapturedReception] = []
  public private(set) var batchSizes: [Int] = []
  private var failuresRemaining = 0

  public init() {}

  /// Makes the next `count` deliveries throw.
  public func failNext(_ count: Int) {
    failuresRemaining = count
  }

  public func deliver(_ batch: [CapturedReception]) async throws {
    if failuresRemaining > 0 {
      failuresRemaining -= 1
      throw InMemoryReceptionSinkError.injectedFailure
    }
    received.append(contentsOf: batch)
    batchSizes.append(batch.count)
  }
}

public enum InMemoryReceptionSinkError: Error {
  case injectedFailure
}
