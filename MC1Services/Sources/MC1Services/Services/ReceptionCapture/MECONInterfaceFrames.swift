import Foundation

/// The MECON device interface's Companion framing: one command code, `0x7F`, carries JSON envelopes in both
/// directions as `0x7F | xid | index | count | up to 168 bytes of the message`.
///
/// A stock MeshCore Companion never sends this code unless the app sends it first, and answers it with a
/// native error frame.
enum MECONInterfaceFrames {
  static let commandCode: UInt8 = 0x7F
  static let headerSize = 4
  static let maxChunk = 168
  static let maxFrames = 25

  /// Splits one message into frames. Returns nil for an empty message or one over 25 frames.
  static func frames(for message: Data, xid: UInt8) -> [Data]? {
    guard !message.isEmpty else { return nil }
    let count = (message.count + maxChunk - 1) / maxChunk
    guard count <= maxFrames else { return nil }
    return (0..<count).map { index in
      let start = message.startIndex + index * maxChunk
      let end = min(start + maxChunk, message.endIndex)
      var frame = Data([commandCode, xid, UInt8(index), UInt8(count)])
      frame.append(message[start..<end])
      return frame
    }
  }

  /// Whether `frame` carries the interface's command code.
  static func isInterfaceFrame(_ frame: Data) -> Bool {
    frame.first == commandCode
  }
}

/// Reassembles device-to-app interface messages from their frames.
///
/// One message at a time: a frame for a new `xid` discards an incomplete one. Frames may arrive in any order,
/// a repeated frame is ignored, and every frame but the last must carry exactly 168 bytes.
struct MECONFrameReassembler: Sendable {
  private var xid: UInt8?
  private var count = 0
  private var parts: [Int: Data] = [:]

  /// Takes one frame; returns the whole message once its last missing frame arrives.
  mutating func accept(_ frame: Data) -> Data? {
    guard frame.count > MECONInterfaceFrames.headerSize, MECONInterfaceFrames.isInterfaceFrame(frame) else { return nil }
    let bytes = [UInt8](frame.prefix(MECONInterfaceFrames.headerSize))
    let frameXid = bytes[1]
    let index = Int(bytes[2])
    let frameCount = Int(bytes[3])
    let chunk = Data(frame.dropFirst(MECONInterfaceFrames.headerSize))
    guard frameCount >= 1, frameCount <= MECONInterfaceFrames.maxFrames, index < frameCount else { return nil }
    guard chunk.count <= MECONInterfaceFrames.maxChunk else { return nil }
    if index < frameCount - 1, chunk.count != MECONInterfaceFrames.maxChunk { return nil }

    if xid != frameXid || count != frameCount {
      xid = frameXid
      count = frameCount
      parts = [:]
    }
    if parts[index] == nil {
      parts[index] = chunk
    }
    guard parts.count == count else { return nil }
    var message = Data()
    for part in 0..<count {
      guard let data = parts[part] else { return nil }
      message.append(data)
    }
    xid = nil
    count = 0
    parts = [:]
    return message
  }
}

/// One decoded interface envelope: the result of a request, or an event of a stream.
enum MECONEnvelope: Equatable, Sendable {
  case result(MECONResult)
  case event(MECONEvent)

  /// Decodes one reassembled message. Nil for anything that is not a version-1 result or event.
  static func decode(_ message: Data) -> MECONEnvelope? {
    guard let raw = try? JSONDecoder().decode(RawEnvelope.self, from: message), raw.v == 1 else { return nil }
    if let stream = raw.ev {
      guard let seq = raw.seq, let epoch = raw.epoch else { return nil }
      let signature = MECONEventSignature(claimed: raw.usig != nil, boot: raw.usigBoot, seq: raw.usigSeq)
      return .event(MECONEvent(stream: stream, seq: seq, epoch: epoch, ts: raw.ts, data: raw.data, signature: signature))
    }
    if let id = raw.id, let status = raw.status {
      return .result(MECONResult(id: id, status: status, error: raw.error, body: raw.result))
    }
    return nil
  }

  private struct RawEnvelope: Decodable {
    let v: Int?
    let id: String?
    let status: String?
    let error: String?
    let ev: String?
    let seq: Int64?
    let epoch: Int64?
    let ts: Int64?
    let data: ObservationData?
    let result: ResultBody?
    let usig: String?
    let usigBoot: Int64?
    let usigSeq: Int64?

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      v = try? container.decodeIfPresent(Int.self, forKey: .v)
      id = try? container.decodeIfPresent(String.self, forKey: .id)
      status = try? container.decodeIfPresent(String.self, forKey: .status)
      error = try? container.decodeIfPresent(String.self, forKey: .error)
      ev = try? container.decodeIfPresent(String.self, forKey: .ev)
      seq = try? container.decodeIfPresent(Int64.self, forKey: .seq)
      epoch = try? container.decodeIfPresent(Int64.self, forKey: .epoch)
      ts = try? container.decodeIfPresent(Int64.self, forKey: .ts)
      // Only an observations event's data is read; any other stream's data may not decode, which is fine.
      data = try? container.decodeIfPresent(ObservationData.self, forKey: .data)
      result = try? container.decodeIfPresent(ResultBody.self, forKey: .result)
      // Present in any form means the message claims a signature; its checker reads the bytes, not this value.
      usig = container.contains(.usig) ? (try? container.decodeIfPresent(String.self, forKey: .usig)) ?? "" : nil
      usigBoot = try? container.decodeIfPresent(Int64.self, forKey: .usigBoot)
      usigSeq = try? container.decodeIfPresent(Int64.self, forKey: .usigSeq)
    }

    enum CodingKeys: String, CodingKey {
      case v, id, status, error, ev, seq, epoch, ts, data, result, usig
      case usigBoot = "usig_boot"
      case usigSeq = "usig_seq"
    }
  }
}

/// The parts of a result the observations source reads.
struct ResultBody: Decodable, Equatable, Sendable {
  let capabilities: [String]?
  let next: Int?
  let stream: String?
  let lifetimeS: Int?
  /// `hello`: the device id, 32 hex digits, as the device reports it.
  let deviceId: String?
  /// `hello`: the node key, 64 hex digits: the Companion's native public key.
  let nodeKey: String?
  /// `hello`: base64 signature binding `deviceId` to `nodeKey`, with no nonce.
  let deviceIdSig: String?
  /// `hello`: the nonce the request carried, echoed.
  let nonce: String?
  /// `hello`: base64 signature binding `deviceId` to `nodeKey` over `nonce`.
  let deviceIdSigNonce: String?

  init(
    capabilities: [String]? = nil, next: Int? = nil, stream: String? = nil, lifetimeS: Int? = nil,
    deviceId: String? = nil, nodeKey: String? = nil, deviceIdSig: String? = nil, nonce: String? = nil,
    deviceIdSigNonce: String? = nil
  ) {
    self.capabilities = capabilities
    self.next = next
    self.stream = stream
    self.lifetimeS = lifetimeS
    self.deviceId = deviceId
    self.nodeKey = nodeKey
    self.deviceIdSig = deviceIdSig
    self.nonce = nonce
    self.deviceIdSigNonce = deviceIdSigNonce
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    capabilities = try? container.decodeIfPresent([String].self, forKey: .capabilities)
    next = try? container.decodeIfPresent(Int.self, forKey: .next)
    stream = try? container.decodeIfPresent(String.self, forKey: .stream)
    lifetimeS = try? container.decodeIfPresent(Int.self, forKey: .lifetimeS)
    deviceId = try? container.decodeIfPresent(String.self, forKey: .deviceId)
    nodeKey = try? container.decodeIfPresent(String.self, forKey: .nodeKey)
    deviceIdSig = try? container.decodeIfPresent(String.self, forKey: .deviceIdSig)
    nonce = try? container.decodeIfPresent(String.self, forKey: .nonce)
    deviceIdSigNonce = try? container.decodeIfPresent(String.self, forKey: .deviceIdSigNonce)
  }

  enum CodingKeys: String, CodingKey {
    case capabilities, next, stream, nonce
    case lifetimeS = "lifetime_s"
    case deviceId = "device_id"
    case nodeKey = "node_key"
    case deviceIdSig = "device_id_sig"
    case deviceIdSigNonce = "device_id_sig_nonce"
  }
}

struct MECONResult: Equatable, Sendable {
  let id: String
  let status: String
  let error: String?
  let body: ResultBody?
}

struct MECONEvent: Equatable, Sendable {
  let stream: String
  let seq: Int64
  let epoch: Int64
  let ts: Int64?
  let data: ObservationData?
  var signature = MECONEventSignature()
}

/// What an event says about its signature; the signature itself is checked against the message bytes.
struct MECONEventSignature: Equatable, Sendable {
  /// The event has a top-level `usig` member.
  var claimed = false
  /// The boot epoch the signature counts in.
  var boot: Int64?
  /// The device's counter of signed messages within `boot`.
  var seq: Int64?
}

/// The data of one `observations` event (the firmware's `event.observations.json`).
struct ObservationData: Decodable, Equatable, Sendable {
  let raw: Data
  let len: Int?
  let type: UInt8?
  let route: String?
  let pathLen: Int?
  let fp: String?
  let freqMHz: Double?
  let bwKHz: Double?
  let sf: Int?
  let cr: Int?
  let outcome: String?
  let rssiDbm: Int?
  let snrDb: Double?
  let dropped: Int?

  enum CodingKeys: String, CodingKey {
    case raw, len, type, route, fp, sf, cr, outcome, dropped
    case pathLen = "path_len"
    case freqMHz = "freq_mhz"
    case bwKHz = "bw_khz"
    case rssiDbm = "rssi_dbm"
    case snrDb = "snr_db"
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let hex = try container.decode(String.self, forKey: .raw)
    guard let bytes = Data(meconHex: hex) else {
      throw DecodingError.dataCorruptedError(forKey: .raw, in: container, debugDescription: "raw is not hex")
    }
    raw = bytes
    len = try? container.decodeIfPresent(Int.self, forKey: .len)
    type = try? container.decodeIfPresent(UInt8.self, forKey: .type)
    route = try? container.decodeIfPresent(String.self, forKey: .route)
    pathLen = try? container.decodeIfPresent(Int.self, forKey: .pathLen)
    fp = try? container.decodeIfPresent(String.self, forKey: .fp)
    freqMHz = try? container.decodeIfPresent(Double.self, forKey: .freqMHz)
    bwKHz = try? container.decodeIfPresent(Double.self, forKey: .bwKHz)
    sf = try? container.decodeIfPresent(Int.self, forKey: .sf)
    cr = try? container.decodeIfPresent(Int.self, forKey: .cr)
    outcome = try? container.decodeIfPresent(String.self, forKey: .outcome)
    rssiDbm = try? container.decodeIfPresent(Int.self, forKey: .rssiDbm)
    snrDb = try? container.decodeIfPresent(Double.self, forKey: .snrDb)
    dropped = try? container.decodeIfPresent(Int.self, forKey: .dropped)
  }

  /// The route type's raw value as `CapturedReception.routeType` stores it.
  var routeTypeRawValue: UInt8? {
    switch route {
    case "tflood": 0
    case "flood": 1
    case "direct": 2
    case "tdirect": 3
    default: nil
    }
  }
}

extension Data {
  /// Lowercase or uppercase hex, two digits per byte; nil for anything else.
  init?(meconHex hex: String) {
    let utf8 = Array(hex.utf8)
    guard utf8.count.isMultiple(of: 2) else { return nil }
    var bytes = [UInt8]()
    bytes.reserveCapacity(utf8.count / 2)
    var index = 0
    while index < utf8.count {
      guard let high = Self.nibble(utf8[index]), let low = Self.nibble(utf8[index + 1]) else { return nil }
      bytes.append(high << 4 | low)
      index += 2
    }
    self.init(bytes)
  }

  private static func nibble(_ char: UInt8) -> UInt8? {
    switch char {
    case 0x30...0x39: char - 0x30
    case 0x61...0x66: char - 0x61 + 10
    case 0x41...0x46: char - 0x41 + 10
    default: nil
    }
  }
}
