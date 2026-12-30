import Foundation

/// One dispatched server-sent event frame.
public struct ServerSentEvent: Sendable, Equatable {
  public var event: String?
  public var data: String
  /// The last-event-id buffer after this frame (it persists across frames).
  public var id: String?
  /// Reconnection delay in milliseconds from a `retry:` field, if one has been seen.
  public var retryMilliseconds: Int?
}

/// Incremental parser for `text/event-stream` (WHATWG HTML, section 9.2).
/// Feed bytes in any split; it handles CR, LF and CRLF line ends, multi-line
/// `data`, comments, `retry` and `id` (an id containing NUL is ignored).
public struct ServerSentEventParser: Sendable {
  private var pending = [UInt8]()
  private var sawCR = false
  private var dataLines = [String]()
  private var eventType: String?
  private var lastEventID: String?
  private var retry: Int?
  private var atStart = true
  private var dataBytes = 0
  private var failure: ReaderAPIError?
  private let limits: ResponseLimits

  public init(limits: ResponseLimits = ResponseLimits()) {
    self.limits = limits
  }

  /// Set by the non-throwing `feed` when a size cap was exceeded; the parser then
  /// accepts no more input. `feedChecked` throws it instead.
  public var limitError: ReaderAPIError? {
    failure
  }

  /// The last event id seen so far (survives across frames, per the standard).
  public var currentLastEventID: String? {
    lastEventID
  }

  /// Parses a chunk. When a size cap is exceeded it stops, keeps the events completed
  /// so far and records `limitError`. Prefer `feedChecked`.
  public mutating func feed(_ chunk: Data) -> [ServerSentEvent] {
    var events = [ServerSentEvent]()
    do { try parse(chunk, into: &events) } catch let error as ReaderAPIError { failure = error } catch {}
    return events
  }

  /// Parses a chunk and throws `ReaderAPIError.limitExceeded` when a line or an event's
  /// data passes its cap.
  public mutating func feedChecked(_ chunk: Data) throws -> [ServerSentEvent] {
    var events = [ServerSentEvent]()
    try parse(chunk, into: &events)
    return events
  }

  private mutating func parse(_ chunk: Data, into events: inout [ServerSentEvent]) throws {
    if let failure { throw failure }
    do { try scan(chunk, into: &events) } catch let error as ReaderAPIError {
      failure = error
      throw error
    }
  }

  private mutating func scan(_ chunk: Data, into events: inout [ServerSentEvent]) throws {
    for byte in chunk {
      if sawCR {
        sawCR = false
        if byte == 0x0A { continue } // LF of a CRLF pair
      }
      switch byte {
      case 0x0D:
        sawCR = true
        try processLine(into: &events)
      case 0x0A:
        try processLine(into: &events)
      default:
        if pending.count >= limits.maxLineBytes { throw ReaderAPIError.limitExceeded(.line) }
        pending.append(byte)
      }
    }
  }

  private mutating func processLine(into events: inout [ServerSentEvent]) throws {
    var bytes = pending
    pending.removeAll(keepingCapacity: true)
    if atStart {
      atStart = false
      if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
    }
    if bytes.isEmpty {
      dispatch(into: &events)
      return
    }
    if bytes[0] == 0x3A { return } // comment, including heartbeats
    let name: String
    var value: String
    if let colon = bytes.firstIndex(of: 0x3A) {
      name = String(decoding: bytes[..<colon], as: UTF8.self)
      var rest = bytes[(colon + 1)...]
      if rest.first == 0x20 { rest = rest.dropFirst() }
      value = String(decoding: rest, as: UTF8.self)
    } else {
      name = String(decoding: bytes, as: UTF8.self)
      value = ""
    }
    switch name {
    case "data":
      dataBytes += value.utf8.count + (dataLines.isEmpty ? 0 : 1)
      if dataBytes > limits.maxEventDataBytes { throw ReaderAPIError.limitExceeded(.eventData) }
      dataLines.append(value)
    case "event": eventType = value
    case "id":
      if !value.contains("\0") { lastEventID = value }
    case "retry":
      if !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }), let ms = Int(value) {
        retry = ms
      }
    default: break
    }
  }

  private mutating func dispatch(into events: inout [ServerSentEvent]) {
    defer { dataLines = []; eventType = nil; dataBytes = 0 }
    guard !dataLines.isEmpty else { return } // no data: nothing to dispatch
    events.append(ServerSentEvent(
      event: eventType, data: dataLines.joined(separator: "\n"),
      id: lastEventID, retryMilliseconds: retry
    ))
  }
}

/// What `ReaderAPIClient.events` reports.
public enum StreamUpdate: Sendable, Equatable {
  /// A connection was established. `resumedFrom` is the id sent as `Last-Event-ID`.
  case connected(resumedFrom: String?)
  case envelope(EventEnvelope)
  /// The connection was lost; the next attempt follows after `delay`.
  case reconnecting(attempt: Int, delay: Duration, reason: ReaderAPIError)
}

public struct EventStreamConfiguration: Sendable {
  public var initialBackoff: Duration = .seconds(1)
  public var maxBackoff: Duration = .seconds(30)
  public var backoffMultiplier: Int = 2
  /// The shortest wait before a reconnect, whatever the server's `retry:` hint: a hint of zero
  /// would otherwise reopen the stream with no pause for as long as the Backend is down.
  public var minimumBackoff: Duration = .milliseconds(500)
  /// Consecutive failed connection attempts before the stream gives up with the last error.
  /// Only until the stream has delivered something: after that it keeps reconnecting at
  /// `maxBackoff`, because a session that worked waits out a Backend outage rather than ending.
  public var maxConsecutiveFailures: Int = 8
  /// Time without any bytes after which a stream counts as dead (two heartbeat intervals).
  public var idleTimeout: Duration = .seconds(50)
  /// Time an opened stream has to send its first byte before it counts as dropped. The
  /// Backend's facade sends a `: heartbeat` at once on open (after the backlog), then every
  /// 25 s. The contract promises only the 25 s beat, so the bound is that plus 5 s.
  public var firstByteTimeout: Duration = .seconds(30)
  /// Bound for receiving the response head.
  public var connectTimeout: Duration = .seconds(30)
  /// Size caps for the stream (line length and event data).
  public var limits = ResponseLimits()

  public init() {}
}
