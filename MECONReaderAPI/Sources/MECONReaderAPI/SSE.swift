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

    public init() {}

    /// The last event id seen so far (survives across frames, per the standard).
    public var currentLastEventID: String? { lastEventID }

    public mutating func feed(_ chunk: Data) -> [ServerSentEvent] {
        var events = [ServerSentEvent]()
        for byte in chunk {
            if sawCR {
                sawCR = false
                if byte == 0x0A { continue }  // LF of a CRLF pair
            }
            switch byte {
            case 0x0D:
                sawCR = true
                processLine(into: &events)
            case 0x0A:
                processLine(into: &events)
            default:
                pending.append(byte)
            }
        }
        return events
    }

    private mutating func processLine(into events: inout [ServerSentEvent]) {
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
        if bytes[0] == 0x3A { return }  // comment, including heartbeats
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
        case "data": dataLines.append(value)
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
        defer { dataLines = []; eventType = nil }
        guard !dataLines.isEmpty else { return }  // no data: nothing to dispatch
        events.append(ServerSentEvent(
            event: eventType, data: dataLines.joined(separator: "\n"),
            id: lastEventID, retryMilliseconds: retry))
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
    /// Consecutive failed connection attempts before the stream gives up with the last error.
    public var maxConsecutiveFailures: Int = 8
    /// Time without any bytes after which a stream counts as dead (two heartbeat intervals).
    public var idleTimeout: Duration = .seconds(50)
    /// Bound for receiving the response head.
    public var connectTimeout: Duration = .seconds(30)

    public init() {}
}
