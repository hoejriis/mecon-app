import Foundation

/// One packet heard by the connected Companion, recorded locally for later observation.
///
/// Holds the raw RF bytes exactly as pushed by the device plus the radio metadata.
/// It carries no decrypted content and no location.
public struct CapturedReception: Codable, Sendable, Equatable, Identifiable {
  /// Stable id of this reception.
  public let id: UUID
  /// Sequence number within the capture session, starting at 1 and rising by 1 per captured frame.
  public let sequence: UInt64
  /// Identifies one enabled-to-disabled capture session; `sequence` restarts with each epoch.
  public let sessionEpoch: UUID
  /// Hex of the public key the device reports for itself. Claimed by the device, not authenticated.
  public let deviceKeyHex: String?
  /// Always false in this slice: the key is only what the device reports about itself.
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
  public let routeType: UInt8?

  public init(
    id: UUID = UUID(),
    sequence: UInt64,
    sessionEpoch: UUID,
    deviceKeyHex: String?,
    deviceKeyAuthenticated: Bool = false,
    receivedAtMs: Int64,
    rawBytes: Data,
    snrDb: Double?,
    rssiDbm: Int?,
    parsed: Bool,
    payloadType: UInt8?,
    routeType: UInt8?
  ) {
    self.id = id
    self.sequence = sequence
    self.sessionEpoch = sessionEpoch
    self.deviceKeyHex = deviceKeyHex
    self.deviceKeyAuthenticated = deviceKeyAuthenticated
    self.receivedAtMs = receivedAtMs
    self.rawBytes = rawBytes
    self.snrDb = snrDb
    self.rssiDbm = rssiDbm
    self.parsed = parsed
    self.payloadType = payloadType
    self.routeType = routeType
  }

  enum CodingKeys: String, CodingKey {
    case id
    case sequence
    case sessionEpoch = "session_epoch"
    case deviceKeyHex = "device_key_hex"
    case deviceKeyAuthenticated = "device_key_authenticated"
    case receivedAtMs = "received_at_ms"
    case rawBytes = "raw_bytes"
    case snrDb = "snr_db"
    case rssiDbm = "rssi_dbm"
    case parsed
    case payloadType = "payload_type"
    case routeType = "route_type"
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
  /// Public key the device claims; not authenticated.
  public var deviceKeyHex: String?

  public init(
    enabled: Bool = false,
    capturedCount: Int = 0,
    deliveredCount: Int = 0,
    droppedCount: Int = 0,
    sinkFailureCount: Int = 0,
    lastReceivedAtMs: Int64? = nil,
    deviceKeyHex: String? = nil
  ) {
    self.enabled = enabled
    self.capturedCount = capturedCount
    self.deliveredCount = deliveredCount
    self.droppedCount = droppedCount
    self.sinkFailureCount = sinkFailureCount
    self.lastReceivedAtMs = lastReceivedAtMs
    self.deviceKeyHex = deviceKeyHex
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
