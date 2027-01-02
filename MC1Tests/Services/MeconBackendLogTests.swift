import Foundation
@testable import MC1
import MC1Services
@testable import MECONReaderAPI
import SwiftUI
import Testing

private final class Lines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []

  func add(_ line: String) {
    lock.withLock { lines.append(line) }
  }

  var all: [String] {
    lock.withLock { lines }
  }

  /// Whether one line holds every part.
  func has(_ parts: String...) -> Bool {
    all.contains { line in parts.allSatisfy(line.contains) }
  }
}

/// A `FakeBackend` reached by magic link: there is no session until the link's first poll.
private final class LinkBackend: HTTPTransport, EventStreamTransport, @unchecked Sendable {
  let backend = FakeBackend(sendCapability: "available", pushNative: true)
  private let lock = NSLock()
  private var approved = false

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    let path = request.url.path
    if path.hasSuffix("/login") {
      return HTTPResponse(status: 202, body: Data(
        #"{"request_id":"login_capability_0123456789","poll_after_ms":500,"expires_at":"2030-01-31T00:00:00Z"}"#.utf8
      ))
    }
    if path.contains("/login/") {
      lock.withLock { approved = true }
      return HTTPResponse(status: 200, body: Data(#"{"state":"approved"}"#.utf8))
    }
    if path.hasSuffix("/session"), !lock.withLock({ approved }) {
      return HTTPResponse(status: 401, body: Data(
        #"{"code":"session_expired","message":"private words","request_id":"req_forced_401","retryable":false}"#.utf8
      ))
    }
    return try await backend.send(request)
  }

  func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    try await backend.openStream(request)
  }
}

/// A `FakeBackend` whose lease keys fail with a server message.
private final class FailingLeaseBackend: HTTPTransport, EventStreamTransport, @unchecked Sendable {
  let backend = FakeBackend()

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    if request.url.path.hasSuffix("/leases/keys") {
      return HTTPResponse(status: 500, body: Data(
        #"{"code":"private words","message":"private words","request_id":"req_lease","retryable":false}"#.utf8
      ))
    }
    return try await backend.send(request)
  }

  func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    try await backend.openStream(request)
  }
}

private struct AnsweringCoverage: CoverageTransport {
  var status: Int
  var body: String

  func send(_: CoverageHTTPRequest) async throws -> CoverageHTTPResponse {
    CoverageHTTPResponse(status: status, body: Data(body.utf8))
  }
}

@Suite("MECON Backend persistent log", .serialized)
@MainActor
struct MeconBackendLogTests {
  private static let email = "sentinel.person@example.org"
  private static let text = "sentinel body 7f3a91"
  private static let token = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x23, 0x45, 0x67])

  /// Everything the flows below hold that no line may carry.
  private static let secrets = [
    email, "sentinel.person", text, "sentinel body", "private words", "Synthetic hello", "Synthetic chat",
    "Alice (synthetic)", "synthetic-csrf-not-a-secret", "synthetic-cookie", "login_capability_0123456789",
    "deadbeef0",
  ]

  private func makeModel(_ backend: LinkBackend) throws -> MeconBackendModel {
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic-cookie"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    let registrar = NativePushRegistrar(appID: "com.example.reader", environment: .sandbox,
                                        deviceToken: { Self.token })
    return MeconBackendModel(account: account, nativePush: registrar)
  }

  private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<400 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  /// A forced 401 at launch, a sign-in by link, a send and a push refresh.
  private func signInSendAndRefresh(_ model: MeconBackendModel) async throws {
    await model.loadIfNeeded()
    model.signIn(email: Self.email)
    try await waitUntil("history read") { model.snapshot?.isHistoryLoaded("conv_1") == true }
    try await waitUntil("live") { if case .live = model.syncStatus { true } else { false } }
    await model.nativePush.settle()
    let id = try #require(model.send(text: Self.text, conversationID: "conv_1", scopeID: nil))
    try await waitUntil("sent") {
      model.outgoing.first { $0.id == id }.map { $0.attemptID != nil && !$0.isOpen } == true
    }
    PushAppDelegate.logTokenReceived(Self.token)
    _ = await PushAppDelegate.refresh(conversationID: "conv_1", inForeground: true, model: model)
    await model.signOut()
  }

  private func record(_ work: () async throws -> Void) async throws -> Lines {
    let lines = Lines()
    try await MeconLog.$tap.withValue({ lines.add($0) }, operation: work)
    return lines
  }

  private func flowLines() async throws -> Lines {
    try await record {
      try await signInSendAndRefresh(makeModel(LinkBackend()))
    }
  }

  @Test
  func `a forced 401 logs its code and request id`() async throws {
    let lines = try await flowLines()
    #expect(lines.has("MeconBackend: request GET session status=401 duration_ms=",
                      "kind=unauthenticated status=401 code=session_expired request_id=req_forced_401"))
  }

  @Test
  func `a sign-in writes its requests and transitions`() async throws {
    let lines = try await flowLines()
    #expect(lines.has("MeconBackend: sign-in requested"))
    #expect(lines.has("MeconBackend: request POST login status=202 duration_ms="))
    #expect(lines.has("MeconBackend: sign-in step ended state=signed in duration_ms="))
    #expect(lines.has("MeconBackend: state no endpoint -> ended: session expired"))
    #expect(lines.has("MeconBackend: state ", "-> signed in"))
    #expect(lines.has("MeconBackend: sync status connecting -> loading"))
    #expect(lines.has("MeconBackend: sync status connecting -> live"))
    #expect(lines.has("MeconBackend: sync step sync started"))
    #expect(lines.has("MeconBackend: sync step sync ended duration_ms="))
    #expect(!lines.has("MeconBackend: request GET conversations/:id/messages status=200"))
    #expect(!lines.has("MeconBackend: request GET conversations status=200"))
    #expect(lines.has("MeconBackend: sign-out requested"))
  }

  @Test
  func `a send writes its ids, status and phases`() async throws {
    let lines = try await flowLines()
    #expect(lines.has("MeconBackend: send requested path=backend conversation=conv_1 attempt=att_"))
    #expect(lines.has("MeconBackend: request POST send-attempts status=200 duration_ms="))
    #expect(lines.has("MeconBackend: send accepted send_id=att_server_1 status=queued attempt=att_", "conversation=conv_1"))
    #expect(lines.has("MeconBackend: send accepted send_id=att_server_1 status=transmitted"))
  }

  @Test
  func `a push registration and refresh write their outcomes, the token as a prefix`() async throws {
    let lines = try await flowLines()
    #expect(lines.has("NativePush: push token requested from the system"))
    #expect(lines.has("NativePush: push registered with the Backend environment=sandbox duration_ms="))
    #expect(lines.has("NativePush: push token removed from the Backend"))
    #expect(lines.has("PushAppDelegate: push token received prefix=deadbeef"))
    #expect(lines.has("MeconBackend: push refresh started conversation=conv_1 foreground=true"))
    #expect(lines.has("MeconBackend: push refresh outcome=nothing conversation=conv_1 duration_ms="))
    #expect(lines.has("PushAppDelegate: push fetch result=nothing conversation=conv_1"))
  }

  @Test
  func `no line holds the email, the message, a cookie or a token`() async throws {
    let lines = try await flowLines()
    #expect(lines.all.count > 20)
    for secret in Self.secrets {
      #expect(!lines.all.contains { $0.contains(secret) }, "a line holds \(secret)")
    }
  }

  @Test
  func `a coverage upload writes its start, batch size and result`() async throws {
    let endpoint = try #require(URL(string: "https://mecon.cloud"))
    let request = CoverageHTTPRequest(endpoint: endpoint, bearer: "secret-bearer", idempotencyKey: "n_1.0",
                                      body: Data(#"{"observations":[]}"#.utf8))
    let lines = try await record {
      let refusing = LoggingCoverageTransport(inner: AnsweringCoverage(
        status: 403, body: #"{"code":"consent_required","message":"private words","request_id":"req_cov"}"#
      ))
      _ = try await refusing.send(request)
    }
    #expect(lines.has("MeconCoverage: coverage upload started host=mecon.cloud batch=0 bytes=19"))
    #expect(lines.has("MeconCoverage: coverage upload answered status=403 batch=0", "code=consent_required request_id=req_cov"))
    #expect(!lines.all.contains { $0.contains("secret-bearer") || $0.contains("private words") })
  }

  /// The real path, with collection off: the lines go into the store and out in the export.
  @Test
  func `the diagnostics export contains the lines`() async throws {
    let collection = CollectionSwitch()
    defer { collection.restore() }
    let store = try makeStore()
    let defaults = try #require(UserDefaults(suiteName: "test.backend-log.\(UUID().uuidString)"))
    let appState = try AppState(modelContainer: PersistenceStore.createContainer(inMemory: true),
                                isPlaceholder: true, defaults: defaults)
    defer { appState.shutdown() }
    collection.set(false)
    let export = try await MeconLog.$sink.withValue(MeconLogSink(store: store)) {
      try await signInSendAndRefresh(makeModel(LinkBackend()))
      return await LogExportService.generateExport(appState: appState, persistenceStore: store)
    }
    #expect(export.contains("=== Backend ==="))
    for line in [
      "MeconBackend: sign-in requested", "kind=unauthenticated status=401 code=session_expired request_id=req_forced_401",
      "MeconBackend: send requested path=backend conversation=conv_1", "NativePush: push registered with the Backend",
      "PushAppDelegate: push fetch result=nothing",
    ] {
      #expect(export.contains(line), "the export lacks \(line)")
    }
    for secret in Self.secrets {
      #expect(!export.contains(secret), "the export holds \(secret)")
    }
  }

  private func makeStore() throws -> PersistenceStore {
    try PersistenceStore(modelContainer: PersistenceStore.createContainer(inMemory: true))
  }

  private func stored(_ store: PersistenceStore) async throws -> [String] {
    try await store.fetchDebugLogEntries(since: .distantPast, limit: 1000).map { "\($0.category): \($0.message)" }
  }

  @Test
  func `with collection off a MECON line is stored and an upstream line is not`() async throws {
    let collection = CollectionSwitch()
    let previousBuffer = DebugLogBuffer.shared
    defer {
      DebugLogBuffer.shared = previousBuffer
      collection.restore()
    }
    let store = try makeStore()
    let buffer = DebugLogBuffer(dataStore: store)
    let sink = MeconLogSink(store: store)
    let upstream = PersistentLogger(subsystem: "com.mc1", category: "UpstreamProbe")

    // The control: with the switch on, an upstream line does arrive in this store.
    for _ in 0..<40 {
      collection.set(true)
      DebugLogBuffer.shared = buffer
      upstream.info("upstream on")
      try await Task.sleep(for: .milliseconds(25))
      await buffer.flush()
      if try await stored(store).contains("UpstreamProbe: upstream on") { break }
    }
    #expect(try await stored(store).contains("UpstreamProbe: upstream on"))

    collection.set(false)
    DebugLogBuffer.shared = buffer
    upstream.info("upstream off")
    MeconLog.$sink.withValue(sink) {
      for log in [MeconLog.backend, .push, .appDelegate, .coverage] {
        log.info("mecon off")
      }
    }
    await sink.flush()
    try await Task.sleep(for: .milliseconds(100))
    await buffer.flush()

    let lines = try await stored(store)
    for category in ["MeconBackend", "NativePush", "PushAppDelegate", "MeconCoverage"] {
      #expect(lines.contains("\(category): mecon off"))
    }
    #expect(!lines.contains("UpstreamProbe: upstream off"))
  }

  /// Upstream deletes every stored line when collection is turned off, as its alert says.
  @Test
  func `turning collection off deletes stored lines and later MECON lines are stored again`() async throws {
    let collection = CollectionSwitch()
    defer { collection.restore() }
    let store = try makeStore()
    let sink = MeconLogSink(store: store)
    MeconLog.$sink.withValue(sink) { MeconLog.backend.info("before") }
    await sink.flush()
    #expect(try await stored(store) == ["MeconBackend: before"])

    try await DebugLogBuffer.disableCollection(persistenceStore: store)
    #expect(try await stored(store).isEmpty)

    MeconLog.$sink.withValue(sink) { MeconLog.backend.info("after") }
    await sink.flush()
    #expect(try await stored(store) == ["MeconBackend: after"])
  }

  @Test
  func `clearing with collection off deletes MECON lines and leaves the switch off`() async throws {
    let collection = CollectionSwitch()
    defer { collection.restore() }
    collection.set(false)
    let store = try makeStore()
    let sink = MeconLogSink(store: SlowSaveStore(store: store, delay: .seconds(1)))
    let section = DiagnosticsSection(exportedFile: .constant(nil), isSidebar: false)

    try await MeconLog.$sink.withValue(sink) {
      MeconLog.backend.info("saved")
      await sink.flush()
      let saved = try await stored(store)
      #expect(saved == ["MeconBackend: saved"])
      // Still on its way when Clear is confirmed: it goes too.
      MeconLog.backend.info("on its way")
      await section.clearDebugLogs(using: store)
    }
    await sink.flush()

    #expect(try await stored(store).isEmpty)
    #expect(!UserDefaults.standard.bool(forKey: AppStorageKey.collectDebugLogs.rawValue))
  }

  /// The save is held back, so that the export is read while the line is still on its way.
  @Test
  func `an export right after a line waits for it to be saved`() async throws {
    let store = try makeStore()
    let defaults = try #require(UserDefaults(suiteName: "test.backend-log.\(UUID().uuidString)"))
    let appState = try AppState(modelContainer: PersistenceStore.createContainer(inMemory: true),
                                isPlaceholder: true, defaults: defaults)
    defer { appState.shutdown() }
    // Restored beforehand, so that the export has nothing else to wait for.
    await MeconBackendModel.shared.loadIfNeeded()
    let slow = MeconLogSink(store: SlowSaveStore(store: store, delay: .seconds(3)))

    let export = await MeconLog.$sink.withValue(slow) {
      MeconLog.backend.info("line just before the export")
      return await LogExportService.generateExport(appState: appState, persistenceStore: store)
    }

    #expect(export.contains("MeconBackend: line just before the export"))
  }

  private func makeModel(_ transport: any HTTPTransport & EventStreamTransport,
                         offlineCache: OfflineCache? = nil) throws -> MeconBackendModel {
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic-cookie"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: transport, eventTransport: transport) }
    )
    return MeconBackendModel(account: account, offlineCache: offlineCache)
  }

  @Test
  func `a failed lease refresh logs no server message`() async throws {
    let store = try makeStore()
    let sink = MeconLogSink(store: store)
    try await MeconLog.$sink.withValue(sink) {
      let model = try makeModel(FailingLeaseBackend(), offlineCache: OfflineCacheTestWorld().cache)
      await model.loadIfNeeded()
      try await waitUntil("lease refresh recorded") { model.leaseRefresh != nil }
      await model.signOut()
    }
    await sink.flush()

    let lines = try await stored(store)
    #expect(lines.contains { $0.hasPrefix("MeconBackend: offline lease failed kind=server status=500") })
    #expect(!lines.contains { $0.contains("private words") })
  }

  @Test
  func `a refused write logs no code that is not an identifier`() async throws {
    let store = try makeStore()
    let sink = MeconLogSink(store: store)
    try await MeconLog.$sink.withValue(sink) {
      let model = try makeModel(WriteBackend(answers: [.refuse(400, "private words")]))
      await model.loadIfNeeded()
      try await waitUntil("snapshot loaded") { model.snapshot != nil }
      let id = try #require(model.joinChannel(.catalogue(channelID: "chan_social"), title: "Social", as: "ident_1"))
      try await waitUntil("refused") {
        model.writes.first { $0.id == id }?.outcome == .refused(.other("private words"))
      }
      await model.signOut()
    }
    await sink.flush()

    let lines = try await stored(store)
    #expect(lines.contains { $0.hasPrefix("MeconBackend: write BackendWrite(") && $0.contains("refused other code=unreadable") })
    #expect(!lines.contains { $0.contains("private words") })
  }

  @Test
  func `storing MECON lines prunes what is past the retention window`() async throws {
    let store = try makeStore()
    let old = Date().addingTimeInterval(-DebugLogRetention.window - 60)
    try await store.saveDebugLogEntries([
      DebugLogEntryDTO(timestamp: old, level: .info, subsystem: "com.mc1", category: "MeconBackend", message: "expired"),
    ])
    let sink = MeconLogSink(store: store)
    MeconLog.$sink.withValue(sink) { MeconLog.backend.info("fresh") }
    await sink.flush()
    #expect(try await stored(store) == ["MeconBackend: fresh"])
  }

  @Test
  func `the live app state gives the sink its store`() throws {
    let previousBuffer = DebugLogBuffer.shared
    defer { DebugLogBuffer.shared = previousBuffer }
    let defaults = try #require(UserDefaults(suiteName: "test.backend-log.\(UUID().uuidString)"))
    let appState = try AppState(modelContainer: PersistenceStore.createContainer(inMemory: true), defaults: defaults)
    defer { appState.shutdown() }
    #expect(MeconLogSink.shared.isAttached(to: appState.connectionManager.persistenceStore))
  }

  @Test
  func `a request line is written for a failure, a slow read and a change of state only`() async throws {
    func exchange(_ method: HTTPMethod, _ path: String, status: Int? = 200, seconds: Int = 0,
                  error: ReaderAPIError? = nil, cancelled: Bool = false) -> ReaderAPIExchange {
      ReaderAPIExchange(method: method, path: path, status: status, duration: .seconds(seconds),
                        error: error, cancelled: cancelled)
    }
    let lines = try await record {
      for one in [
        exchange(.get, "devices"), exchange(.get, "identities", seconds: 2),
        exchange(.get, "contacts", status: nil, cancelled: true), exchange(.get, "channels", seconds: 3),
        exchange(.get, "conversations", status: 503, error: .server(status: 503, nil)),
        exchange(.get, "events", status: nil, error: .timeout),
        exchange(.post, "send-attempts"), exchange(.put, "push/native"), exchange(.patch, "contacts/:id"),
        exchange(.delete, "channels/:id"),
      ] {
        MeconLog.record(one)
      }
    }
    let paths = lines.all.compactMap { $0.split(separator: " ").dropFirst(3).first.map(String.init) }
    #expect(paths == ["channels", "conversations", "events", "send-attempts", "push/native", "contacts/:id",
                      "channels/:id"])
  }

  @Test
  func `a path that is no known template is not written`() async throws {
    let token = String(repeating: "0a1b2c3d", count: 8)
    let lines = try await record {
      MeconLog.record(ReaderAPIExchange(method: .post, path: "capability/\(token)", status: 200,
                                        duration: .zero, error: nil, cancelled: false))
    }
    #expect(lines.has("MeconBackend: request POST unmatched status=200"))
    #expect(!lines.all.contains { $0.contains(token) || $0.contains("capability") })
  }

  @Test
  func `a request the discovery transport refused gets a line without its query or a secret`() async throws {
    let token = String(repeating: "0a1b2c3d", count: 8)
    let lines = try await record {
      MeconLog.record(ReaderAPIRouteRefusal(reason: .routeNotAllowed, target: "/internal/\(token)?nonce=n1"))
    }
    #expect(lines.has("MeconBackend: request not sent: reason=route_not_allowed path=/internal/redacted"))
    #expect(!lines.all.contains { $0.contains(token) || $0.contains("nonce") })
  }

  @Test
  func `an id that looks like a secret is redacted`() {
    let hex = String(repeating: "0a1b2c3d", count: 8)
    let session = "Zm9vYmFy-c2Vzc2lvbl92YWx1ZQ_Q1NSRnRva2VuMTIz"
    #expect(MeconLog.id(hex) == "redacted")
    #expect(MeconLog.id(hex.uppercased()) == "redacted")
    #expect(MeconLog.id(session) == "redacted")
    #expect(MeconDiagnostics.identifier(hex) == "redacted")
    for id in [
      "conv_1", "att_0f8fad5b-d9cb-469f-a165-70867728950e", "idem_0f8fad5b-d9cb-469f-a165-70867728950e",
      "device_write_not_available_for_this_identity", "req_4242abcdef", "reader.example.invalid",
    ] {
      #expect(MeconLog.id(id) == id)
    }
  }

  @Test
  func `lines lost by a failed save are counted on the next one`() async throws {
    let store = try makeStore()
    // Attached after both lines, so that they go in one save.
    let sink = MeconLogSink()
    MeconLog.$sink.withValue(sink) {
      MeconLog.backend.info("lost one")
      MeconLog.backend.info("lost two")
    }
    sink.attach(FailingOnceStore(store: store))
    await sink.flush()
    #expect(try await stored(store).isEmpty)

    MeconLog.$sink.withValue(sink) { MeconLog.backend.info("kept") }
    await sink.flush()
    MeconLog.$sink.withValue(sink) { MeconLog.backend.info("later") }
    await sink.flush()

    let lines = try await stored(store)
    #expect(lines.sorted() == ["MeconBackend: kept", "MeconBackend: later", "MeconLogSink: 2 lines dropped"])
  }

  @Test
  func `turning collection off also deletes a MECON line still on its way`() async throws {
    let collection = CollectionSwitch()
    defer { collection.restore() }
    collection.set(true)
    let store = try makeStore()
    let sink = MeconLogSink(store: SlowSaveStore(store: store, delay: .seconds(1)))
    let section = DiagnosticsSection(exportedFile: .constant(nil), isSidebar: false)

    await MeconLog.$sink.withValue(sink) {
      MeconLog.backend.info("on its way")
      await section.disableCollection(using: store)
    }
    await sink.flush()

    #expect(try await stored(store).isEmpty)
  }

  @Test
  func `what the user reads is a sentence, with a short reference at most`() {
    let body = APIErrorBody(code: "session_expired", message: "private words", requestID: "req_4242abcdef", retryable: false)
    let refused: any Error = ReaderAPIError.unauthenticated(body)
    #expect(refused.localizedDescription == "\(L10n.Settings.MeconBackend.Failure.request) (ref req_4242)")
    #expect((ReaderAPIError.timeout as any Error).localizedDescription == L10n.Settings.MeconBackend.Failure.connection)
    let all: [ReaderAPIError] = [
      .unauthenticated(body), .forbidden(body), .conflict(body), .server(status: 500, body), .rateLimited(retryAfter: 3, body),
      .decoding("private words"), .transport("-1009: private words"), .invalidArgument("private words"), .timeout,
    ]
    for error in all {
      let text = (error as any Error).localizedDescription
      for unwanted in ["kind=", "request_id=", "code=", "status=", "private words", "ReaderAPIError"] {
        #expect(!text.contains(unwanted), "\(text)")
      }
    }
    #expect((refused as NSError).userInfo["request_id"] as? String == "req_4242abcdef")
  }
}

/// A debug log store whose saves take a while.
private actor SlowSaveStore: DebugLogPersisting {
  let store: PersistenceStore
  let delay: Duration

  init(store: PersistenceStore, delay: Duration) {
    self.store = store
    self.delay = delay
  }

  func saveDebugLogEntries(_ dtos: [DebugLogEntryDTO]) async throws {
    try await Task.sleep(for: delay)
    try await store.saveDebugLogEntries(dtos)
  }

  func fetchDebugLogEntries(since date: Date, limit: Int) async throws -> [DebugLogEntryDTO] {
    try await store.fetchDebugLogEntries(since: date, limit: limit)
  }

  func countDebugLogEntries() async throws -> Int {
    try await store.countDebugLogEntries()
  }

  func pruneDebugLogEntries(olderThan cutoff: Date, keepCount: Int) async throws {
    try await store.pruneDebugLogEntries(olderThan: cutoff, keepCount: keepCount)
  }

  func clearDebugLogEntries() async throws {
    try await store.clearDebugLogEntries()
  }
}

/// A debug log store whose first save fails.
private actor FailingOnceStore: DebugLogPersisting {
  struct Failure: Error {}

  let store: PersistenceStore
  private var failed = false

  init(store: PersistenceStore) {
    self.store = store
  }

  func saveDebugLogEntries(_ dtos: [DebugLogEntryDTO]) async throws {
    if !failed {
      failed = true
      throw Failure()
    }
    try await store.saveDebugLogEntries(dtos)
  }

  func fetchDebugLogEntries(since date: Date, limit: Int) async throws -> [DebugLogEntryDTO] {
    try await store.fetchDebugLogEntries(since: date, limit: limit)
  }

  func countDebugLogEntries() async throws -> Int {
    try await store.countDebugLogEntries()
  }

  func pruneDebugLogEntries(olderThan cutoff: Date, keepCount: Int) async throws {
    try await store.pruneDebugLogEntries(olderThan: cutoff, keepCount: keepCount)
  }

  func clearDebugLogEntries() async throws {
    try await store.clearDebugLogEntries()
  }
}

/// The "Collect Debug Logs" switch, put back as it was.
private struct CollectionSwitch {
  private let key = AppStorageKey.collectDebugLogs.rawValue
  private let previous = UserDefaults.standard.object(forKey: AppStorageKey.collectDebugLogs.rawValue)

  func set(_ on: Bool) {
    UserDefaults.standard.set(on, forKey: key)
  }

  func restore() {
    UserDefaults.standard.set(previous, forKey: key)
  }
}
