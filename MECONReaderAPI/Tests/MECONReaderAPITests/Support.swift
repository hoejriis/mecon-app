import Foundation
@testable import MECONReaderAPI
import Testing

// MARK: Contract files

enum Contract {
  /// The package root (`MECONReaderAPI/`), found from this file's path.
  static let packageRoot: URL = .init(fileURLWithPath: #filePath)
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
  init(_ value: Value) {
    self.value = value
  }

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

  var requests: [HTTPRequest] {
    state.with { $0.requests }
  }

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
      for chunk in script2.chunks {
        continuation.yield(Data(chunk.utf8))
      }
      if let failure = script2.failure { continuation.finish(throwing: failure) } else if script2.endsCleanly { continuation.finish() }
    }
    return HTTPStreamResponse(status: script2.status, headers: script2.headers, bytes: stream)
  }
}

/// Returns at once and records the durations asked for.
final class RecordingSleeper: Sleeper, Sendable {
  private let log = Lock<[Duration]>([])
  var durations: [Duration] {
    log.with { $0 }
  }

  func sleep(for duration: Duration) async throws {
    try Task.checkCancellation()
    log.with { $0.append(duration) }
  }
}

/// Returns at once for the first call with `instantFor`; every other sleep waits to be cancelled.
final class SelectiveSleeper: Sleeper, Sendable {
  let instantFor: Duration
  private let used = Lock<Bool>(false)
  init(instantFor: Duration) {
    self.instantFor = instantFor
  }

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
  for (k, v) in extra {
    caps[k] = v
  }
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
  updates.compactMap { if case let .envelope(e) = $0 { e.eventID } else { nil } }
}

// MARK: SHA-256 (Foundation only, so the pin test also runs on Linux)

enum SHA256 {
  private static let k: [UInt32] = [
    0x428A_2F98, 0x7137_4491, 0xB5C0_FBCF, 0xE9B5_DBA5, 0x3956_C25B, 0x59F1_11F1, 0x923F_82A4, 0xAB1C_5ED5,
    0xD807_AA98, 0x1283_5B01, 0x2431_85BE, 0x550C_7DC3, 0x72BE_5D74, 0x80DE_B1FE, 0x9BDC_06A7, 0xC19B_F174,
    0xE49B_69C1, 0xEFBE_4786, 0x0FC1_9DC6, 0x240C_A1CC, 0x2DE9_2C6F, 0x4A74_84AA, 0x5CB0_A9DC, 0x76F9_88DA,
    0x983E_5152, 0xA831_C66D, 0xB003_27C8, 0xBF59_7FC7, 0xC6E0_0BF3, 0xD5A7_9147, 0x06CA_6351, 0x1429_2967,
    0x27B7_0A85, 0x2E1B_2138, 0x4D2C_6DFC, 0x5338_0D13, 0x650A_7354, 0x766A_0ABB, 0x81C2_C92E, 0x9272_2C85,
    0xA2BF_E8A1, 0xA81A_664B, 0xC24B_8B70, 0xC76C_51A3, 0xD192_E819, 0xD699_0624, 0xF40E_3585, 0x106A_A070,
    0x19A4_C116, 0x1E37_6C08, 0x2748_774C, 0x34B0_BCB5, 0x391C_0CB3, 0x4ED8_AA4A, 0x5B9C_CA4F, 0x682E_6FF3,
    0x748F_82EE, 0x78A5_636F, 0x84C8_7814, 0x8CC7_0208, 0x90BE_FFFA, 0xA450_6CEB, 0xBEF9_A3F7, 0xC671_78F2,
  ]

  static func hex(_ data: Data) -> String {
    var h: [UInt32] = [0x6A09_E667, 0xBB67_AE85, 0x3C6E_F372, 0xA54F_F53A, 0x510E_527F, 0x9B05_688C, 0x1F83_D9AB, 0x5BE0_CD19]
    var message = [UInt8](data)
    let bitLength = UInt64(message.count) * 8
    message.append(0x80)
    while message.count % 64 != 56 {
      message.append(0)
    }
    for shift in stride(from: 56, through: 0, by: -8) {
      message.append(UInt8((bitLength >> UInt64(shift)) & 0xFF))
    }
    func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
      (x >> n) | (x << (32 - n))
    }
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

/// How long a test waits for something that should happen at once, on the wall clock. A loaded CI
/// host can hold every test of a parallel run for tens of seconds; a real hang still ends within the
/// suites' one-minute time limit.
let testWaitLimit: Duration = .seconds(40)

/// Polls (with real sleeps, never a busy loop) until `condition` holds, or fails after `testWaitLimit`.
func waitUntil(_ condition: @Sendable () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
  let clock = ContinuousClock()
  let start = clock.now
  // Once cancelled no sleep waits any more: the checks go on, as many as before the wall clock, not
  // spinning to the limit. A handler cancelled mid-test can still see its condition come true.
  var unslept = 0
  while start.duration(to: clock.now) < testWaitLimit, unslept < 10000 {
    if condition() { return }
    if await (try? Task.sleep(for: .milliseconds(1))) == nil { unslept += 1 }
  }
  failTest("condition not reached within \(start.duration(to: clock.now))", sourceLocation: sourceLocation)
}
