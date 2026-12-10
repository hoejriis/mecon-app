import Foundation
@testable import MECONReaderAPI
import Testing

// Fakes for the coverage upload tests: a clock, a random source, a sealer, storage, consent, credentials and a
// scripted transport. Nothing here touches the network or the keychain.

final class FakeClock: CoverageClock {
  private let value: Lock<Int>
  init(_ start: Int = 1_768_770_000) {
    value = Lock(start)
  }

  func now() -> Int {
    value.with { $0 }
  }

  func advance(_ seconds: Int) {
    value.with { $0 += seconds }
  }

  func set(_ t: Int) {
    value.with { $0 = t }
  }
}

/// A counter, so identifiers and jitter are reproducible.
final class FakeRandom: CoverageRandom {
  private let state: Lock<UInt64>
  private let fixed: UInt64?
  init(seed: UInt64 = 1, fixed: UInt64? = nil) {
    state = Lock(seed)
    self.fixed = fixed
  }

  func nextUInt64() -> UInt64 {
    if let fixed { return fixed }
    return state.with { $0 &+= 1; return $0 }
  }
}

/// Not secret: XOR with a repeating pattern behind a magic header, so a sealed file shows no plaintext and a wrong
/// key (or a damaged file) fails to open.
struct TestSealer: CoverageSealer {
  var key: UInt8 = 0x5A
  static let magic = Data("SEAL1".utf8)

  func seal(_ plaintext: Data) throws -> Data {
    Self.magic + Data(plaintext.enumerated().map { $0.element ^ (key &+ UInt8(truncatingIfNeeded: $0.offset)) })
  }

  func open(_ sealed: Data) throws -> Data {
    guard sealed.starts(with: Self.magic) else { throw CoverageOutboxError.sealFailed }
    let body = sealed.dropFirst(Self.magic.count)
    let plain = Data(body.enumerated().map { $0.element ^ (key &+ UInt8(truncatingIfNeeded: $0.offset)) })
    guard (try? JSONSerialization.jsonObject(with: plain)) != nil else { throw CoverageOutboxError.sealFailed }
    return plain
  }
}

final class MemoryStorage: CoverageOutboxStorage {
  let blob = Lock<Data?>(nil)
  let saves = Lock(0)
  func load() throws -> Data? {
    blob.with { $0 }
  }

  func save(_ data: Data) throws {
    blob.with { $0 = data }; saves.with { $0 += 1 }
  }

  func delete() throws {
    blob.with { $0 = nil }
  }
}

final class FakeConsent: CoverageConsentProvider {
  private let granted: Lock<Bool>
  init(_ granted: Bool = true) {
    self.granted = Lock(granted)
  }

  func isGranted() async -> Bool {
    granted.with { $0 }
  }

  func set(_ v: Bool) {
    granted.with { $0 = v }
  }
}

final class FakeCredentials: CoverageCredentialProvider {
  private let values: Lock<[String: String]>
  private let asked = Lock([String]())
  init(_ values: [String: String]) {
    self.values = Lock(values)
  }

  func credential(for endpoint: URL) async -> String? {
    asked.with { $0.append(endpoint.absoluteString) }
    return values.with { $0[endpoint.absoluteString] }
  }

  func set(_ endpoint: URL, _ value: String?) {
    values.with { $0[endpoint.absoluteString] = value }
  }

  var askedCount: Int {
    asked.with { $0.count }
  }
}

struct Lost: Error {}

/// Records every request and answers from a handler (which may throw `Lost` for a lost answer).
final class ScriptedTransport: CoverageTransport {
  typealias Handler = @Sendable (CoverageHTTPRequest, Int) throws -> CoverageHTTPResponse
  let requests = Lock([CoverageHTTPRequest]())
  private let handler: Handler
  init(_ handler: @escaping Handler) {
    self.handler = handler
  }

  /// Answers each call from a list, the last repeating.
  convenience init(script: [CoverageHTTPResponse]) {
    self.init { _, n in script[min(n, script.count - 1)] }
  }

  func send(_ request: CoverageHTTPRequest) async throws -> CoverageHTTPResponse {
    let n = requests.with { $0.append(request); return $0.count - 1 }
    return try handler(request, n)
  }

  var count: Int {
    requests.with { $0.count }
  }

  var all: [CoverageHTTPRequest] {
    requests.with { $0 }
  }

  func bodies() -> [Data] {
    all.map(\.body)
  }
}

func fixtureResponse(_ name: String, status: Int = 200, retryAfter: Int? = nil) throws -> CoverageHTTPResponse {
  try CoverageHTTPResponse(status: status, retryAfterSeconds: retryAfter, body: CoverageContract.fixture(name))
}

func errorResponse(_ status: Int, _ code: String, retryAfter: Int? = nil) -> CoverageHTTPResponse {
  CoverageHTTPResponse(status: status, retryAfterSeconds: retryAfter, body: jsonData(["code": code, "message": "m", "request_id": "req_1", "retryable": false]))
}

let endpointA = URL(string: "https://a.example.invalid")!
let endpointB = URL(string: "https://b.example.invalid")!

func obsID(_ n: Int) -> String {
  "n_" + String(repeating: "0", count: 32 - String(n, radix: 16).count) + String(n, radix: 16)
}

func rx(_ n: Int, at: Int = 1_768_762_900) -> CoverageObservation {
  CoverageObservation(
    observationID: obsID(n), kind: .rx, capturedAt: at + n, position: CoveragePosition(lat: 10.3, lon: 20.3),
    heard: [CoverageHeard(repeaterID: "4E", idBytes: 1, snrDb: 5)]
  )
}

struct Rig {
  let clock: FakeClock
  let random: FakeRandom
  let storage: MemoryStorage
  let consent: FakeConsent
  let credentials: FakeCredentials
  let outbox: CoverageOutbox
  let transport: ScriptedTransport
  let uploader: CoverageUploader

  init(
    endpoints: [URL] = [endpointA], credentials values: [String: String]? = nil, consent granted: Bool = true,
    limits: CoverageOutboxLimits = CoverageOutboxLimits(), contactOptIn: Bool = false, retry: CoverageRetryPolicy = CoverageRetryPolicy(),
    storage: MemoryStorage = MemoryStorage(), randomFixed: UInt64 = 0, handler: @escaping ScriptedTransport.Handler
  ) async throws {
    clock = FakeClock()
    random = FakeRandom(fixed: randomFixed)
    self.storage = storage
    consent = FakeConsent(granted)
    credentials = FakeCredentials(values ?? Dictionary(uniqueKeysWithValues: endpoints.map { ($0.absoluteString, "tok-\($0.host ?? "")") }))
    outbox = try await CoverageOutbox(storage: storage, sealer: TestSealer(), limits: limits)
    transport = ScriptedTransport(handler)
    uploader = CoverageUploader(
      outbox: outbox, transport: transport, credentials: credentials, consent: consent, clock: clock, random: random,
      configuration: CoverageUploaderConfiguration(endpoints: endpoints, retry: retry, contactOptIn: contactOptIn)
    )
  }

  /// Every accepted item answers `accepted`.
  static func accepting(endpoints: [URL] = [endpointA], consent: Bool = true, limits: CoverageOutboxLimits = CoverageOutboxLimits()) async throws -> Rig {
    try await Rig(endpoints: endpoints, consent: consent, limits: limits) { req, _ in okAnswer(for: req) }
  }
}

/// A well formed durable answer to a request, every item accepted.
func okAnswer(for request: CoverageHTTPRequest, status: (Int, String) -> CoverageItemResult.Status = { _, _ in .accepted }) -> CoverageHTTPResponse {
  let sent = (try? JSONDecoder().decode(CoverageUploadRequest.self, from: request.body))?.observations ?? []
  let results = sent.enumerated().map {
    CoverageItemResult(index: $0.offset, status: status($0.offset, $0.element.observationID), observationID: $0.element.observationID, reason: nil, retryable: nil)
  }
  let r = CoverageUploadResult(
    durable: true, accepted: results.filter { $0.status == .accepted }.count, duplicate: results.filter { $0.status == .duplicate }.count,
    rejected: 0, ignored: 0, results: results
  )
  return CoverageHTTPResponse(status: 200, body: (try? JSONEncoder().encode(r)) ?? Data())
}

/// `expectEqual` for values already awaited (the autoclosure helpers cannot contain `await`).
func check<T: Equatable>(_ a: T, _ b: T, _ message: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
  expectEqual(a, b, message, sourceLocation: sourceLocation)
}
