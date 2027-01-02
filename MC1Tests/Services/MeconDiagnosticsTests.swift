import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// Signs in, then fails every read with an error whose message, and the session's own fields,
/// hold what an export must never carry.
private struct FailingBackend: HTTPTransport, EventStreamTransport {
  /// A placeholder of the length the session decoder asks for.
  static let csrfPlaceholder = String(repeating: "z", count: 20)

  static let secrets = [
    "fake-token-5f2c9d", "synthetic message text", "alice@example.org", "Alice (synthetic)",
    "usr_synthetic_alice", csrfPlaceholder, "synthetic-cookie", "secret_capability",
  ]

  var code = "backend_unavailable"
  var requestID = "req_seeded_7"

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    if request.url.path.hasSuffix("/session") {
      return try json(200, [
        "user": ["id": "usr_synthetic_alice", "display_name": "Alice (synthetic)"],
        "capabilities": [
          "devices": "available", "messaging": "available", "send": "unavailable", "events": "available",
          "observations": "unavailable", "secret_capability": "available",
        ],
        "contract_version": "1.0", "csrf_token": Self.csrfPlaceholder, "expires_at": "2030-01-31T00:00:00Z",
      ])
    }
    return try json(500, [
      "code": code, "message": "fake-token-5f2c9d synthetic message text alice@example.org",
      "request_id": requestID, "retryable": false,
    ])
  }

  func openStream(_: HTTPRequest) async throws -> HTTPStreamResponse {
    HTTPStreamResponse(status: 500, headers: [:], bytes: AsyncThrowingStream { $0.finish() })
  }

  private func json(_ status: Int, _ object: [String: Any]) throws -> HTTPResponse {
    try HTTPResponse(status: status, headers: ["Content-Type": "application/json"],
                     body: JSONSerialization.data(withJSONObject: object))
  }
}

@Suite("MECON diagnostics export", .serialized)
@MainActor
struct MeconDiagnosticsTests {
  private static let deployment = "dep_00112233445566778899aabbccddeeff"

  /// An endpoint of `deployment`, each host an instance of its own.
  private func discovered(host: String) -> DiscoveredEndpoint {
    DiscoveredEndpoint(deploymentId: Self.deployment, endpointId: "ep-\(host)", instanceId: "i-\(host)",
                       origin: "https://\(host)", kind: .cloud, idScope: "deployment",
                       sessionId: "synthetic-session", sessionExpires: 2_000_000_000)
  }

  private func failedSection(_ backend: FailingBackend) async throws -> String {
    try await MeconDiagnostics.section(model: failedModel(backend), coverage: nil)
  }

  private func failedModel(_ backend: FailingBackend) async throws -> MeconBackendModel {
    let endpoint = try #require(URL(string: "https://mecon.cloud/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic-cookie"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    let model = MeconBackendModel(account: account)
    await model.loadIfNeeded()
    for _ in 0..<200 where model.lastSyncError == nil {
      try await Task.sleep(for: .milliseconds(25))
    }
    return model
  }

  @Test
  func `signing out leaves no error behind`() async throws {
    let model = try await failedModel(FailingBackend())
    #expect(model.lastSyncError != nil)
    await model.signOut()
    #expect(model.lastSyncError == nil)
    #expect(MeconDiagnostics.section(model: model, coverage: nil).contains("Last sync error: none"))
  }

  /// A switch within the Deployment keeps the error, so only its host hides it at the new endpoint.
  @Test
  func `in discovery mode an error at one endpoint is not shown at another`() async throws {
    let failingHost = "failing.example.invalid"
    let workingHost = "working.example.invalid"
    let failing = FailingBackend()
    let working = FakeBackend()
    let model = MeconBackendModel(account: ReaderAccount(
      endpointStore: InMemoryEndpointStore(), cookieStores: { _ in InMemorySessionCookieStore() }
    )) { endpoint, url in
      let cookies = InMemorySessionCookieStore(initial: endpoint.sessionId.map { SessionCookie(value: $0) })
      return ReaderAccount(
        endpointStore: InMemoryEndpointStore(initial: url), cookieStores: { _ in cookies },
        makeClient: { url, _ in
          url.host == failingHost
            ? ReaderAPIClient(baseURL: url, transport: failing, eventTransport: failing)
            : ReaderAPIClient(baseURL: url, transport: working, eventTransport: working)
        }
      )
    }

    await model.followDiscovery(deploymentID: Self.deployment, endpoint: discovered(host: failingHost))
    for _ in 0..<200 where model.lastSyncError == nil {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(model.lastSyncError?.requestID == "req_seeded_7")
    #expect(MeconDiagnostics.section(model: model, coverage: nil).contains("request id=req_seeded_7"))

    await model.followDiscovery(deploymentID: Self.deployment, endpoint: discovered(host: workingHost))
    for _ in 0..<200 where model.snapshot?.scope.host != workingHost {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(model.snapshot?.scope.host == workingHost)
    #expect(model.lastSyncError == nil)
    let section = MeconDiagnostics.section(model: model, coverage: nil)
    #expect(section.contains("Endpoint host: \(workingHost)"))
    #expect(section.contains("Last sync error: none"))
    await model.signOut()
  }

  @Test
  func `the section carries the seeded error's code and request id`() async throws {
    let section = try await failedSection(FailingBackend())

    #expect(section.hasPrefix("=== Backend ==="))
    #expect(section.contains("· contract \(ReaderContract.version) · mecon.cloud"))
    #expect(section.contains("Endpoint host: mecon.cloud"))
    #expect(section.contains("State: signed in"))
    #expect(section.contains("Last sync error: type=server_500, code=backend_unavailable, request id=req_seeded_7"))
    #expect(section.contains("devices=available"))
    #expect(section.contains("Sends: total=0, open=0"))
    #expect(section.contains("Writes: total=0, open=0"))
  }

  @Test
  func `nothing the Backend said in free text reaches the section`() async throws {
    let section = try await failedSection(FailingBackend())

    // The error did arrive, so its free text had the chance to leak.
    #expect(section.contains("code=backend_unavailable"))
    for secret in FailingBackend.secrets {
      #expect(!section.contains(secret), "\(secret)")
    }
  }

  @Test
  func `a code or request id that is not an identifier is dropped`() async throws {
    let section = try await failedSection(FailingBackend(
      code: "synthetic message text", requestID: "alice@example.org"
    ))

    #expect(section.contains("type=server_500, code=none, request id=none"))
    #expect(!section.contains("synthetic message text"))
    #expect(!section.contains("alice@example.org"))
  }
}
