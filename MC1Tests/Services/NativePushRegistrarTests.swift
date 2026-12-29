import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

private actor RecordingPushAPI: NativePushAPI {
  private(set) var calls: [String] = []
  private var failures: [ReaderAPIError]

  init(failures: [ReaderAPIError] = []) {
    self.failures = failures
  }

  func putPushToken(_ request: NativePushRequest) async throws {
    calls.append("put \(request.token)")
    if !failures.isEmpty { throw failures.removeFirst() }
  }

  func removePushToken(_ request: NativePushRequest) async throws {
    calls.append("delete \(request.token)")
    throw ReaderAPIError.transport("synthetic")
  }
}

@MainActor
private final class Platform {
  var token: Data?
  var tokenRequests = 0

  func registrar() -> NativePushRegistrar {
    NativePushRegistrar(appID: "com.example.reader", environment: .sandbox,
                        deviceToken: { self.token }, requestDeviceToken: { self.tokenRequests += 1 })
  }
}

@Suite("Native push registration")
@MainActor
struct NativePushRegistrarTests {
  private let session = NativePushSession(host: "reader.example.invalid", userID: "usr_1", csrfToken: "s1")
  private let other = NativePushSession(host: "reader.example.invalid", userID: "usr_1", csrfToken: "s2")

  private func decide(available: Bool = true, token: Data? = Data([0x0A]), session: NativePushSession,
                      settled: NativePushAttempt? = nil, pending: NativePushAttempt? = nil,
                      refused: NativePushAttempt? = nil) -> NativePushAttempt? {
    NativePushRegistrar.attempt(available: available, token: token, session: session, appID: "com.example.reader",
                                environment: .sandbox, settled: settled, pending: pending, refused: refused)
  }

  @Test
  func `registers only with the capability, a token, and a new pair`() throws {
    #expect(decide(available: false, session: session) == nil)
    #expect(decide(token: nil, session: session) == nil)
    #expect(decide(token: Data(), session: session) == nil)
    let done = try #require(decide(session: session))
    #expect(done.request.token == "0a")
    #expect(done.request.appID == "com.example.reader")
    #expect(decide(session: session, settled: done) == nil)
    #expect(decide(session: session, pending: done) == nil)
    #expect(decide(token: Data([0x0B]), session: session, settled: done)?.request.token == "0b")
    #expect(decide(session: other, settled: done)?.session == other)
  }

  @Test
  func `another account's registration is removed before the new one, a renewed session's is not`() async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let first = RecordingPushAPI()
    let second = RecordingPushAPI()
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: first)
    await registrar.settle()
    // The same account with a new CSRF token re-registers through the same client, removing nothing.
    registrar.sessionSynced(available: true, session: other, api: first)
    await registrar.settle()
    #expect(await first.calls == ["put 0a", "put 0a"])
    let moved = NativePushSession(host: "other.example.invalid", userID: "usr_2", csrfToken: "t1")
    registrar.sessionSynced(available: true, session: moved, api: second)
    await registrar.settle()
    #expect(await first.calls == ["put 0a", "put 0a", "delete 0a"])
    #expect(await second.calls == ["put 0a"])
  }

  @Test
  func `debug builds use the sandbox, others production`() {
    #expect(NativePushRegistrar.environment(isDebugBuild: true) == .sandbox)
    #expect(NativePushRegistrar.environment(isDebugBuild: false) == .production)
  }

  @Test
  func `without the capability nothing is asked or sent`() async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let api = RecordingPushAPI()
    let registrar = platform.registrar()
    registrar.sessionSynced(available: false, session: session, api: api)
    registrar.deviceTokenChanged()
    await registrar.deregister()
    #expect(platform.tokenRequests == 0)
    #expect(await api.calls.isEmpty)
  }

  @Test
  func `one request per pair, again for a new token and a new session`() async {
    let platform = Platform()
    let api = RecordingPushAPI()
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: api)
    #expect(platform.tokenRequests == 1)
    platform.token = Data([0x0A])
    registrar.deviceTokenChanged()
    registrar.deviceTokenChanged()
    await registrar.settle()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    #expect(await api.calls == ["put 0a"])
    #expect(platform.tokenRequests == 1)
    platform.token = Data([0x0B])
    registrar.deviceTokenChanged()
    await registrar.settle()
    registrar.sessionSynced(available: true, session: other, api: api)
    await registrar.settle()
    #expect(await api.calls == ["put 0a", "put 0b", "put 0b"])
    #expect(platform.tokenRequests == 2)
  }

  @Test(arguments: [ReaderAPIError.conflict(nil), ReaderAPIError.invalidRequest(nil)])
  func `a refusal is not retried`(refusal: ReaderAPIError) async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let api = RecordingPushAPI(failures: [refusal])
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    await registrar.deregister()
    #expect(await api.calls == ["put 0a"])
  }

  @Test
  func `a refusal holds for the account's renewed session, not for another account`() throws {
    let refused = try #require(decide(session: session))
    #expect(decide(session: other, settled: refused, refused: refused) == nil)
    let elsewhere = NativePushSession(host: "reader.example.invalid", userID: "usr_2", csrfToken: "s3")
    #expect(decide(session: elsewhere, settled: refused, refused: refused)?.session == elsewhere)
    #expect(decide(token: Data([0x0B]), session: other, settled: refused, refused: refused)?.request.token == "0b")
  }

  @Test(arguments: [ReaderAPIError.conflict(nil), ReaderAPIError.invalidRequest(nil)])
  func `a renewed session does not retry a refusal`(refusal: ReaderAPIError) async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let api = RecordingPushAPI(failures: [refusal])
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    registrar.sessionSynced(available: true, session: other, api: api)
    await registrar.settle()
    #expect(await api.calls == ["put 0a"])
  }

  @Test
  func `a registration that answers after its session ended is not recorded`() async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let api = RecordingPushAPI()
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: api)
    // The session ends before the queued request answers: the Backend dropped its tokens.
    registrar.sessionEnded()
    await registrar.settle()
    await registrar.deregister()
    #expect(await api.calls == ["put 0a"])
  }

  @Test
  func `a session that syncs again after an end registers and is recorded`() async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let api = RecordingPushAPI()
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    // A refused read ends the session locally; a later read of the same session succeeds.
    registrar.sessionEnded()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    #expect(await api.calls == ["put 0a", "put 0a"])
  }

  @Test
  func `a second end keeps the first end's guard`() async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let api = RecordingPushAPI()
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: api)
    registrar.sessionEnded()
    registrar.sessionEnded()
    await registrar.settle()
    await registrar.deregister()
    #expect(await api.calls == ["put 0a"])
  }

  @Test
  func `leaving an endpoint removes its token without retiring the session`() async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let api = RecordingPushAPI()
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.release()
    #expect(await api.calls == ["put 0a", "delete 0a"])
    // Coming back to the same, still live session registers again.
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    #expect(await api.calls == ["put 0a", "delete 0a", "put 0a"])
  }

  @Test
  func `saving another endpoint removes the token from the one left, with no logout`() async throws {
    let backend = FakeBackend(pushNative: true)
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { host in host == endpoint.host ? cookies : InMemorySessionCookieStore(initial: nil) },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    let platform = Platform()
    platform.token = Data([0x0A])
    let model = MeconBackendModel(account: account, nativePush: platform.registrar())
    await model.loadIfNeeded()
    await model.nativePush.settle()
    #expect(await model.useEndpoint("https://other.example.invalid/api/reader/v1"))
    await model.nativePush.settle()
    // Whatever the new endpoint does next, the one left got its removal and no logout.
    let calls = backend.pushAndLogoutCalls
    #expect(Array(calls.prefix(2)) == ["put native", "delete native"])
    #expect(!calls.contains("post logout"))
  }

  @Test
  func `a signed-out session is guarded only until another session syncs`() async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let api = RecordingPushAPI()
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    await registrar.deregister()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    #expect(await api.calls == ["put 0a", "delete 0a"])
    registrar.sessionSynced(available: true, session: other, api: api)
    await registrar.settle()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    #expect(await api.calls == ["put 0a", "delete 0a", "put 0a", "put 0a"])
  }

  @Test
  func `another failure is retried at the next sync`() async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let api = RecordingPushAPI(failures: [.transport("synthetic")])
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.settle()
    #expect(await api.calls == ["put 0a", "put 0a"])
  }

  @Test
  func `deregistering waits for the registration, ignores errors and does not register again`() async {
    let platform = Platform()
    platform.token = Data([0x0A])
    let api = RecordingPushAPI()
    let registrar = platform.registrar()
    registrar.sessionSynced(available: true, session: session, api: api)
    await registrar.deregister()
    registrar.sessionSynced(available: true, session: session, api: api)
    registrar.deviceTokenChanged()
    await registrar.settle()
    // The registration had not started when the sign-out began, so it is dropped.
    #expect(await api.calls.isEmpty)

    registrar.sessionSynced(available: true, session: other, api: api)
    await registrar.settle()
    await registrar.deregister()
    #expect(await api.calls == ["put 0a", "delete 0a"])
  }

  @Test
  func `sign-out removes the token before the logout`() async throws {
    let backend = FakeBackend(pushNative: true)
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    let platform = Platform()
    platform.token = Data([0x0A])
    let model = MeconBackendModel(account: account, nativePush: platform.registrar())
    await model.loadIfNeeded()
    await model.nativePush.settle()
    await model.signOut()
    #expect(backend.pushAndLogoutCalls == ["put native", "delete native", "post logout"])
  }

  @Test
  func `a push refresh answers within its limit`() async {
    let quick = await PushRefreshOutcome.bounded(.seconds(5)) { .refreshed }
    #expect(quick == .refreshed)
    let slow = await PushRefreshOutcome.bounded(.milliseconds(50)) {
      try? await Task.sleep(for: .seconds(30))
      return .refreshed
    }
    #expect(slow == .failed)
  }

  @Test
  func `a push refresh runs when signed in and does nothing when signed out`() async throws {
    for signedIn in [true, false] {
      let backend = FakeBackend(signedIn: signedIn)
      let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
      let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
      let account = ReaderAccount(
        endpointStore: InMemoryEndpointStore(initial: endpoint),
        cookieStores: { _ in cookies },
        makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
      )
      let model = MeconBackendModel(account: account)
      model.pushSettleDelay = .milliseconds(200)
      let outcome = await PushRefreshOutcome.bounded(.seconds(10)) {
        await model.refreshForPush(conversationID: "conv_1", inForeground: false)
      }
      #expect(outcome == (signedIn ? .refreshed : .nothing))
      await model.signOut()
    }
  }
}
