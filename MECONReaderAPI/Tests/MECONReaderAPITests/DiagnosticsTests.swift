import Foundation
@testable import MECONReaderAPI
import Testing

private struct Unauthorized: HTTPTransport, EventStreamTransport {
  func send(_: HTTPRequest) async throws -> HTTPResponse {
    HTTPResponse(status: 401, body: Data(
      #"{"code":"session_expired","message":"secret words","request_id":"req_42","retryable":false}"#.utf8
    ))
  }

  func openStream(_: HTTPRequest) async throws -> HTTPStreamResponse {
    throw ReaderAPIError.transport("unused")
  }
}

private final class Exchanges: @unchecked Sendable {
  private let lock = NSLock()
  private var all: [ReaderAPIExchange] = []

  func add(_ exchange: ReaderAPIExchange) {
    lock.lock(); defer { lock.unlock() }
    all.append(exchange)
  }

  func matching(_ path: String) -> [ReaderAPIExchange] {
    lock.lock(); defer { lock.unlock() }
    return all.filter { $0.path == path }
  }
}

@Suite("Diagnostics", .serialized)
struct DiagnosticsTests {
  private let body = APIErrorBody(code: "session_expired", message: "secret words", requestID: "req_42", retryable: false)

  @Test
  func `the NSError form carries domain, status, code and request id`() {
    let error = ReaderAPIError.server(status: 503, body) as NSError
    #expect(error.domain == "MECONReaderAPI.ReaderAPIError")
    #expect(error.code == 503)
    #expect(error.userInfo["code"] as? String == "session_expired")
    #expect(error.userInfo["request_id"] as? String == "req_42")
    #expect(!error.localizedDescription.contains("request_id="))
  }

  @Test
  func `associated text and strings not shaped like identifiers are left out`() {
    let hostile = APIErrorBody(code: "alice@example.org", message: "m", requestID: "two words", retryable: false)
    #expect(ReaderAPIError.conflict(hostile).logDescription == "kind=conflict status=409 code=none request_id=none")
    #expect(!ReaderAPIError.decoding("secret words").logDescription.contains("secret"))
    #expect(ReaderAPIError.transport("-1009: secret words").logDescription.hasSuffix("urlerror=-1009"))
    #expect(!ReaderAPIError.transport("-1009: secret words").logDescription.contains("secret"))
  }

  @Test
  func `an exchange is observed with its status, and a sign-in request id is not in its path`() async throws {
    let seen = Exchanges()
    ReaderAPIExchangeLog.observer = { seen.add($0) }
    defer { ReaderAPIExchangeLog.observer = nil }
    let base = try #require(URL(string: "https://diagnostics.example.invalid/api/reader/v1"))
    let client = ReaderAPIClient(baseURL: base, transport: Unauthorized(), eventTransport: Unauthorized())
    _ = try? await client.pollLogin(requestID: "login_capability_0123456789")

    // Other suites run beside this one and their exchanges are observed too: pick this test's by its request id.
    let exchange = try #require(seen.matching("login/:id").first { $0.error?.safeRequestID == "req_42" })
    #expect(exchange.method == .get)
    #expect(exchange.status == 401)
  }

  @Test(arguments: [
    // 30 bytes in base64url: exactly 40 characters.
    "Zm9vYmFy-c2Vzc2lvbl92YWx1ZQ_Q1NSRnRva2Vu", "zm9vymfy-c2vzc2lvbl92ywx1zq_q1nsrnrva2vu",
    // 24 bytes in base64url and 16 in hex: 32 characters.
    "Zm9vYmFy-c2Vzc2lvbl92YWx1ZQ_Q1NS", "0a1b2c3d0a1b2c3d0a1b2c3d0a1b2c3d", "0A1B2C3D0A1B2C3D0A1B2C3D0A1B2C3D",
  ])
  func `a random-looking value is redacted from 32 characters, any mixed one from 40`(value: String) {
    #expect(LogIdentifier.filter(value) == "redacted")
  }

  @Test(arguments: [
    // The Backend's ids: 16 bytes in hex after a prefix.
    "dep_0a1b2c3d0a1b2c3d0a1b2c3d0a1b2c3d", "att_0f8fad5b-d9cb-469f-a165-70867728950e",
    "0F8FAD5B-D9CB-469F-A165-70867728950E", "att_0F8FAD5B-D9CB-469F-A165-70867728950E",
    "device_write_not_available_for_this_identity", "backend-2.region-1.example.invalid", "0a1b2c3d0a1b2c3d",
  ])
  func `an id or a code that is no secret is kept`(value: String) {
    #expect(LogIdentifier.filter(value) == value)
  }

  @Test
  func `only a known path template is kept, and a secret-shaped code is redacted`() throws {
    let base = try #require(URL(string: "https://diagnostics.example.invalid/api/reader/v1"))
    let token = String(repeating: "0a1b2c3d", count: 8)
    func path(_ tail: String) throws -> String {
      try ReaderAPIExchangeLog.path(of: #require(URL(string: "\(base.absoluteString)/\(tail)")), under: base)
    }
    #expect(try path("conversations/conv_1/messages?cursor=x") == "conversations/:id/messages")
    #expect(try path("leases/keys") == "leases/keys")
    #expect(try path("login/\(token)") == "login/:id")
    #expect(try path("capability/\(token)") == "unmatched")
    #expect(try path("devices/\(token)") == "unmatched")
    let hostile = APIErrorBody(code: token, message: "m", requestID: token, retryable: false)
    #expect(ReaderAPIError.conflict(hostile).logDescription == "kind=conflict status=409 code=redacted request_id=redacted")
  }
}
