import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// The synthetic Backend with the `coverage_sources` capability and the revoke route, and an ordered log of every path.
final class CoverageCapableBackend: HTTPTransport, EventStreamTransport, @unchecked Sendable {
  private let inner: FakeBackend
  private let lock = NSLock()
  private var paths: [String] = []
  /// Whether the session offers `coverage_sources`.
  let offers: Bool
  /// Whether the revoke route answers 503.
  var failRevoke = false
  /// Whether `GET /session` cannot be reached at all.
  var unreachable = false

  init(inner: FakeBackend, offers: Bool = true) {
    self.inner = inner
    self.offers = offers
  }

  var log: [String] {
    lock.withLock { paths }
  }

  var revokes: [String] {
    log.filter { $0.hasSuffix("/revoke") }
  }

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    lock.withLock { paths.append(request.url.path) }
    if unreachable, request.url.path.hasSuffix("/session") { throw URLError(.notConnectedToInternet) }
    if request.url.path.contains("/coverage-sources/"), request.url.path.hasSuffix("/revoke") {
      if failRevoke { return HTTPResponse(status: 503) }
      let id = request.url.path.split(separator: "/").dropLast().last.map(String.init) ?? ""
      let body = #"{"id":"\#(id)","kind":"native","created_at":"2030-01-01T00:00:00Z","expires_at":null,"state":"revoked","revoked_at":"2030-01-02T00:00:00Z"}"#
      return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
    }
    let response = try await inner.send(request)
    guard offers, request.url.path.hasSuffix("/session"),
          var object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
          var capabilities = object["capabilities"] as? [String: Any]
    else { return response }
    capabilities["coverage_sources"] = "available"
    object["capabilities"] = capabilities
    return HTTPResponse(
      status: response.status, headers: response.headers, body: (try? JSONSerialization.data(withJSONObject: object)) ?? response.body
    )
  }

  func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    try await inner.openStream(request)
  }
}

@Suite("MECON Backend coverage credential wiring", .serialized)
@MainActor
struct MeconBackendCoverageCredentialTests {
  private static let host = "reader.example.invalid"
  private static let alice = OfflineCacheScope.host(host, userID: "usr_synthetic_alice")
  private static let value = "wiring-" + String(repeating: "c", count: 40)

  @MainActor private struct Rig {
    let model: MeconBackendModel
    let coordinator: CoverageCredentialCoordinator
    let backend: CoverageCapableBackend
    let shelf: InMemoryCoverageCredentialShelf
    let defaults: UserDefaults

    var slot: InMemoryCoverageCredentialStore {
      InMemoryCoverageCredentialStore(scope: MeconBackendCoverageCredentialTests.alice, shelf: shelf)
    }

    var pending: [PendingCoverageRevoke] {
      PendingCoverageRevokeStore(defaults: defaults).all()
    }
  }

  private func makeRig(
    offers: Bool = true, revokeAfterStream: Bool = false, unreachable: Bool = false,
    defaults shared: UserDefaults? = nil, shelf sharedShelf: InMemoryCoverageCredentialShelf? = nil
  ) throws -> Rig {
    let revoked = #"{"event_id":"e1","kind":"session_revoked","occurred_at":"2030-01-15T10:00:00Z","resource_id":null,"version":1}"#
    let frames = revokeAfterStream ? ["id: e1\ndata: \(revoked)\n\n"] : []
    let backend = CoverageCapableBackend(
      inner: FakeBackend(streamFrames: frames, revokeAfterStream: revokeAfterStream), offers: offers
    )
    backend.unreachable = unreachable
    let url = try #require(URL(string: "https://\(Self.host)/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: url),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    let name = "coverage-wiring-tests-\(UUID().uuidString)"
    let defaults = shared ?? UserDefaults(suiteName: name)!
    let shelf = sharedShelf ?? InMemoryCoverageCredentialShelf()
    let coordinator = CoverageCredentialCoordinator(defaults: defaults) { InMemoryCoverageCredentialStore(scope: $0, shelf: shelf) }
    let model = MeconBackendModel(account: account)
    model.coverageCredentials = coordinator
    // A credential issued earlier, as held on this device.
    try InMemoryCoverageCredentialStore(scope: Self.alice, shelf: shelf)
      .save(StoredCoverageCredential(sourceID: "src_0000000000000001", credentialID: "cred-1", value: Self.value))
    return Rig(model: model, coordinator: coordinator, backend: backend, shelf: shelf, defaults: defaults)
  }

  private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<800 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  @Test
  func `sign-out revokes the credential before the session is ended`() async throws {
    let rig = try makeRig()
    await rig.model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { rig.model.snapshot != nil }
    #expect(rig.coordinator.status == .held)
    await rig.model.signOut()
    let log = rig.backend.log
    let revoke = try #require(log.firstIndex { $0.hasSuffix("/coverage-sources/src_0000000000000001/credentials/cred-1/revoke") })
    let logout = try #require(log.firstIndex { $0.hasSuffix("/logout") })
    #expect(revoke < logout)
    #expect(try rig.slot.load() == nil)
    #expect(rig.pending.isEmpty)
  }

  @Test
  func `sign-out with the revoke refused still signs out, deletes the value and keeps a pending revoke`() async throws {
    let rig = try makeRig()
    rig.backend.failRevoke = true
    await rig.model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { rig.model.snapshot != nil }
    await rig.model.signOut()
    #expect(rig.backend.log.contains { $0.hasSuffix("/logout") })
    #expect(try rig.slot.load() == nil)
    #expect(rig.pending.map(\.credentialID) == ["cred-1"])
    #expect(rig.coordinator.status == .pendingRevoke)
  }

  @Test
  func `a revoked session deletes the value and keeps a pending revoke`() async throws {
    let rig = try makeRig(revokeAfterStream: true)
    await rig.model.loadIfNeeded()
    try await waitUntil("pending revoke kept") { rig.coordinator.status == .pendingRevoke }
    #expect(try rig.slot.load() == nil)
    // The session was revoked by the Backend: no request could revoke it, so the ids are kept.
    #expect(rig.backend.revokes.isEmpty)
    #expect(rig.pending.map(\.credentialID) == ["cred-1"])
    #expect(rig.coordinator.status == .pendingRevoke)
  }

  @Test
  func `without the capability no coverage request is made at sign-out`() async throws {
    let rig = try makeRig(offers: false)
    await rig.model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { rig.model.snapshot != nil }
    // Turning coverage on asks nothing of a Backend that does not offer it.
    #expect(await rig.coordinator.enable() == .notApplicable)
    #expect(rig.coordinator.failure == .unavailable)
    await rig.model.signOut()
    #expect(!rig.backend.log.contains { $0.contains("/coverage-sources") })
    #expect(try rig.slot.load() == nil)
    #expect(rig.pending.count == 1)
  }

  @Test
  func `a launch that cannot reach the Backend keeps the credential`() async throws {
    // The account was signed in on an earlier launch, so the app remembers it.
    let first = try makeRig()
    await first.model.loadIfNeeded()
    try await waitUntil("snapshot loaded") { first.model.snapshot != nil }
    let rig = try makeRig(unreachable: true, defaults: first.defaults, shelf: first.shelf)
    await rig.model.loadIfNeeded()
    #expect(try rig.slot.load() != nil)
    #expect(rig.pending.isEmpty)
    #expect(rig.backend.revokes.isEmpty)
  }
}
