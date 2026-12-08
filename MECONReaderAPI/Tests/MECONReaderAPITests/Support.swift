import Foundation
import Testing
@testable import MECONReaderAPI

// MARK: Contract files

enum Contract {
    /// The package root (`MECONReaderAPI/`), found from this file's path.
    static let packageRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let directory = packageRoot.appendingPathComponent("Contract")
    static let v1 = directory.appendingPathComponent("reader-api-v1")
    static let fixtures = v1.appendingPathComponent("fixtures")

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent("\(name).json"))
    }

    static func fixtureObject(_ name: String) throws -> [String: Any] {
        try unwrap(JSONSerialization.jsonObject(with: fixture(name)) as? [String: Any])
    }
}

func jsonData(_ object: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
}

let baseURL = URL(string: "https://reader.example.invalid/api/reader/v1")!

// MARK: Mock transport

final class Lock<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func with<R>(_ body: (inout Value) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}

/// One scripted event-stream connection.
struct StreamScript: Sendable {
    var status: Int = 200
    var headers: [String: String] = [:]
    var chunks: [String] = []
    /// After the chunks: finish cleanly (true), or stay open until cancelled (false).
    var endsCleanly = true
    var failure: ReaderAPIError?
    var openError: (any Error)?

    static func frames(_ events: [String], ends: Bool = true) -> StreamScript {
        StreamScript(chunks: events, endsCleanly: ends)
    }
    static func status(_ code: Int, body: Data = Data(), headers: [String: String] = [:]) -> StreamScript {
        StreamScript(status: code, headers: headers, chunks: [String(decoding: body, as: UTF8.self)])
    }
}

final class MockTransport: HTTPTransport, EventStreamTransport, Sendable {
    typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse
    private let handler: Handler
    private let state = Lock<(requests: [HTTPRequest], scripts: [StreamScript])>(([], []))

    init(scripts: [StreamScript] = [], handler: @escaping Handler = { _ in HTTPResponse(status: 500) }) {
        self.handler = handler
        state.with { $0.scripts = scripts }
    }

    var requests: [HTTPRequest] { state.with { $0.requests } }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        state.with { $0.requests.append(request) }
        return try await handler(request)
    }

    func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        let script: StreamScript? = state.with {
            $0.requests.append(request)
            return $0.scripts.isEmpty ? nil : $0.scripts.removeFirst()
        }
        // Past the script the connection stays open and silent until cancelled.
        let script2 = script ?? StreamScript(endsCleanly: false)
        if let error = script2.openError { throw error }
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            for chunk in script2.chunks { continuation.yield(Data(chunk.utf8)) }
            if let failure = script2.failure { continuation.finish(throwing: failure) }
            else if script2.endsCleanly { continuation.finish() }
        }
        return HTTPStreamResponse(status: script2.status, headers: script2.headers, bytes: stream)
    }
}

/// Returns at once and records the durations asked for.
final class RecordingSleeper: Sleeper, Sendable {
    private let log = Lock<[Duration]>([])
    var durations: [Duration] { log.with { $0 } }
    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        log.with { $0.append(duration) }
    }
}

/// Returns at once for the first call with `instantFor`; every other sleep waits to be cancelled.
final class SelectiveSleeper: Sleeper, Sendable {
    let instantFor: Duration
    private let used = Lock<Bool>(false)
    init(instantFor: Duration) { self.instantFor = instantFor }
    func sleep(for duration: Duration) async throws {
        if duration == instantFor, used.with({ let was = $0; $0 = true; return !was }) { return }
        try await Task.sleep(for: .seconds(3600))
    }
}

/// Every sleep returns immediately (so every timeout fires at once).
struct InstantSleeper: Sleeper {
    func sleep(for duration: Duration) async throws {}
}

// MARK: Helpers

func jsonResponse(_ status: Int, _ data: Data, headers: [String: String] = [:]) -> HTTPResponse {
    HTTPResponse(status: status, headers: headers, body: data)
}

func jsonResponse(_ data: Data, headers: [String: String] = [:]) -> HTTPResponse {
    HTTPResponse(status: 200, headers: headers, body: data)
}

func errorBody(_ code: String, retryable: Bool = false) -> Data {
    jsonData(["code": code, "message": "synthetic", "request_id": "req_synthetic_1", "retryable": retryable])
}

func sessionData(
    messaging: String = "available", devices: String = "available", events: String = "available",
    extra: [String: String] = [:], csrf: String = "csrf_synthetic_0123456789abcdef"
) -> Data {
    var caps: [String: String] = [
        "devices": devices, "messaging": messaging, "send": "unavailable",
        "events": events, "observations": "unavailable",
    ]
    for (k, v) in extra { caps[k] = v }
    return jsonData([
        "user": ["id": "usr_synthetic_alice", "display_name": "Alice (synthetic)"],
        "capabilities": caps, "contract_version": "1.0", "csrf_token": csrf,
        "expires_at": "2030-01-31T00:00:00Z",
    ] as [String: Any])
}

func makeClient(
    _ transport: MockTransport, timeout: Duration = .seconds(30),
    sleeper: any Sleeper = SystemSleeper(), backoff: any Sleeper = RecordingSleeper()
) -> ReaderAPIClient {
    ReaderAPIClient(baseURL: baseURL, transport: transport, eventTransport: transport,
                    requestTimeout: timeout, sleeper: sleeper, backoffSleeper: backoff)
}

func envelopeJSON(_ id: String, kind: String = "message", resource: String? = "conv_synthetic_1") -> String {
    let data = jsonData([
        "event_id": id, "kind": kind, "occurred_at": "2030-01-15T10:00:00Z",
        "resource_id": resource as Any? ?? NSNull(), "version": 1,
    ] as [String: Any])
    return String(decoding: data, as: UTF8.self)
}

func frame(_ id: String?, _ json: String) -> String {
    (id.map { "id: \($0)\n" } ?? "") + "data: \(json)\n\n"
}

/// Reads updates until `stop` returns true, the stream ends, or it throws.
func collect(
    _ stream: AsyncThrowingStream<StreamUpdate, Error>, until stop: (StreamUpdate) -> Bool = { _ in false }
) async -> (updates: [StreamUpdate], error: Error?) {
    var updates = [StreamUpdate]()
    do {
        for try await update in stream {
            updates.append(update)
            if stop(update) { break }
        }
    } catch {
        return (updates, error)
    }
    return (updates, nil)
}

func envelopeIDs(_ updates: [StreamUpdate]) -> [String] {
    updates.compactMap { if case .envelope(let e) = $0 { e.eventID } else { nil } }
}

// MARK: SHA-256 (Foundation only, so the pin test also runs on Linux)

enum SHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func hex(_ data: Data) -> String {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var message = [UInt8](data)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { message.append(UInt8((bitLength >> UInt64(shift)) & 0xff)) }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for chunk in stride(from: 0, to: message.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let j = chunk + i * 4
                w[i] = UInt32(message[j]) << 24 | UInt32(message[j + 1]) << 16 | UInt32(message[j + 2]) << 8 | UInt32(message[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        return h.map { String(format: "%08x", $0) }.joined()
    }
}

/// Polls (with real sleeps, never a busy loop) until `condition` holds, or fails after 10 s.
func waitUntil(_ condition: @Sendable () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    for _ in 0..<10_000 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
    failTest("condition not reached within 10 s", sourceLocation: sourceLocation)
}
