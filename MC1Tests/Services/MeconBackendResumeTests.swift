import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// Returning to the foreground: a sync that was cut off starts again, a live one does not.
@Suite("MECON Backend resume", .serialized)
@MainActor
struct MeconBackendResumeTests {
  /// Holds a reconnect in its backoff, so only a restart opens the stream again.
  private struct NeverSleeper: Sleeper {
    func sleep(for _: Duration) async throws {
      try await Task.sleep(for: .seconds(3600))
    }
  }

  /// A `FakeBackend` behind a gate. The first session read can fail, as at a launch that cannot
  /// reach the Backend; later ones, and every read of the lists, wait while their gate is shut.
  private final class GatedBackend: HTTPTransport, EventStreamTransport, @unchecked Sendable {
    let backend = FakeBackend()
    private let failsFirstSessionRead: Bool
    private let lock = NSLock()
    private var shut = (session: true, lists: true)
    private var counts = (sessions: 0, listsWaiting: 0)

    init(failsFirstSessionRead: Bool = true) {
      self.failsFirstSessionRead = failsFirstSessionRead
    }

    var sessionReads: Int {
      lock.withLock { counts.sessions }
    }

    /// The reads of the lists still waiting: a cancelled sync's read has left.
    var listsWaiting: Int {
      lock.withLock { counts.listsWaiting }
    }

    func openSession() {
      lock.withLock { shut.session = false }
    }

    func shutLists(_ isShut: Bool) {
      lock.withLock { shut.lists = isShut }
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
      if request.url.path.hasSuffix("/session") {
        let read = lock.withLock {
          counts.sessions += 1
          return counts.sessions
        }
        if read == 1, failsFirstSessionRead { return HTTPResponse(status: 503) }
        while lock.withLock({ shut.session }) {
          try await Task.sleep(for: .milliseconds(5))
        }
      }
      if request.url.path.hasSuffix("/conversations") {
        lock.withLock { counts.listsWaiting += 1 }
        defer { lock.withLock { counts.listsWaiting -= 1 } }
        while lock.withLock({ shut.lists }) {
          try await Task.sleep(for: .milliseconds(5))
        }
      }
      return try await backend.send(request)
    }

    func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
      try await backend.openStream(request)
    }
  }

  private struct InstantBackoff: Sleeper {
    func sleep(for _: Duration) async throws {
      try Task.checkCancellation()
    }
  }

  private func makeModel(_ backend: some HTTPTransport & EventStreamTransport,
                         backoff: some Sleeper = NeverSleeper()) throws -> MeconBackendModel {
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in
        ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend, backoffSleeper: backoff)
      }
    )
    return MeconBackendModel(account: account)
  }

  private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  private func isLive(_ model: MeconBackendModel) -> Bool {
    if case .live = model.syncStatus { true } else { false }
  }

  private func returnFromBackground(_ model: MeconBackendModel) async {
    model.enteredBackground()
    await model.returnedToForeground()
  }

  @Test
  func `a first load cut off mid-flight starts again on return`() async throws {
    let backend = FakeBackend()
    backend.stage { $0.holdingLists = true }
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("lists asked") { backend.listReads == 1 }

    await returnFromBackground(model)
    try await waitUntil("lists asked again") { backend.listReads == 2 }
    backend.stage { $0.holdingLists = false }
    try await waitUntil("live") { isLive(model) }
    #expect(model.snapshot?.conversations.map(\.id) == ["conv_1"])
    #expect(backend.eventOpens.count == 1)
    await model.signOut()
  }

  @Test
  func `a load that failed starts again on return`() async throws {
    let backend = FakeBackend()
    backend.stage { $0.failingLists = true }
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("failed") { if case .ended(.failed) = model.syncStatus { true } else { false } }

    backend.stage { $0.failingLists = false }
    await returnFromBackground(model)
    try await waitUntil("live") { isLive(model) }
    #expect(model.snapshot != nil)
    await model.signOut()
  }

  @Test
  func `a dropped stream is opened again from its cursor on return`() async throws {
    let event = #"{"event_id":"e1","kind":"attempt_status","occurred_at":"2030-01-15T10:00:00Z","resource_id":"att_1","version":1}"#
    let backend = FakeBackend(streamFrames: ["id: e1\ndata: \(event)\n\n"])
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("live") { isLive(model) }
    // The event is read before the stream drops.
    try await Task.sleep(for: .milliseconds(200))
    backend.dropStream()
    try await waitUntil("reconnecting") { if case .reconnecting = model.syncStatus { true } else { false } }

    await returnFromBackground(model)
    try await waitUntil("live again") { isLive(model) }
    #expect(backend.eventOpens.map { $0.header("Last-Event-ID") } == [nil, "e1"])
    #expect(backend.listReads == 1)
    await model.signOut()
  }

  @Test
  func `a live stream is left alone on return`() async throws {
    let backend = FakeBackend()
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("live") { isLive(model) }

    await returnFromBackground(model)
    try await Task.sleep(for: .milliseconds(300))
    #expect(backend.eventOpens.count == 1)
    #expect(backend.listReads == 1)
    await model.signOut()
  }

  @Test
  func `only a return from the background restarts, and two returns start one sync`() async throws {
    let backend = FakeBackend()
    backend.stage { $0.holdingLists = true }
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("lists asked") { backend.listReads == 1 }

    // Active again after only being inactive (a system prompt): the load goes on.
    await model.returnedToForeground()
    try await Task.sleep(for: .milliseconds(300))
    #expect(backend.listReads == 1)

    // The second return arrives while the first is still restarting.
    let first = Task { await returnFromBackground(model) }
    let second = Task { await returnFromBackground(model) }
    await first.value
    await second.value
    try await Task.sleep(for: .milliseconds(300))
    #expect(backend.listReads == 2)
    await model.signOut()
  }

  @Test
  func `a second return while the first is still reading the session reads nothing`() async throws {
    let gated = GatedBackend()
    let model = try makeModel(gated)
    await model.loadIfNeeded()
    #expect(gated.sessionReads == 1)

    let first = Task { await returnFromBackground(model) }
    try await waitUntil("session asked again") { gated.sessionReads == 2 }
    let second = Task { await returnFromBackground(model) }
    try await Task.sleep(for: .milliseconds(300))
    #expect(gated.sessionReads == 2)

    gated.openSession()
    gated.shutLists(false)
    await first.value
    await second.value
    try await waitUntil("live") { isLive(model) }
    #expect(gated.backend.eventOpens.count == 1)
    await model.signOut()
  }

  /// Two Retries, because no network answer separates them, so they would overlap every time.
  /// Holds the first caller until `release`.
  @MainActor private final class Hold {
    private(set) var held = false
    private var released = false

    func wait() async {
      guard !held else { return }
      held = true
      while !released {
        try? await Task.sleep(for: .milliseconds(5))
      }
    }

    func release() {
      released = true
    }
  }

  /// A push tap reads the session while the return restarts the sync, in either order.
  @Test(arguments: [true, false])
  func `a sync beside a restart keeps drafts and sends`(restartFirst: Bool) async throws {
    let backend = FakeBackend(sendCapability: "available")
    backend.holdSends(true)
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("live") { isLive(model) }
    model.setDraft("unsent", for: "conv_1")
    let send = try #require(model.send(text: "on its way", conversationID: "conv_1", scopeID: nil))
    try await waitUntil("posted") { backend.sendRequests.count == 1 }
    backend.dropStream()
    try await waitUntil("reconnecting") { if case .reconnecting = model.syncStatus { true } else { false } }

    let hold = Hold()
    model.syncWillStart = { await hold.wait() }
    let restart: () async -> Void = { await returnFromBackground(model) }
    let page: () async -> Void = { await model.refresh() }
    let first = Task { await (restartFirst ? restart : page)() }
    try await waitUntil("first held") { hold.held }
    let second = Task { await (restartFirst ? page : restart)() }
    try await Task.sleep(for: .milliseconds(300))
    #expect(model.outgoing.map(\.id) == [send])
    #expect(model.draft(for: "conv_1") == "unsent")

    hold.release()
    await first.value
    await second.value
    try await waitUntil("live again") { isLive(model) }
    #expect(model.outgoing.map(\.id) == [send])
    #expect(model.draft(for: "conv_1") == "unsent")
    backend.holdSends(false)
    await model.signOut()
  }

  @Test
  func `a pause overtaken by a new sync leaves that one running`() async throws {
    let backend = FakeBackend()
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("live") { isLive(model) }

    let hold = Hold()
    model.readResumeCursor = { sync in
      await hold.wait()
      return await sync.resumeCursor
    }
    let pause = Task { await model.pauseSync() }
    try await waitUntil("pause held") { hold.held }
    await model.retrySync()
    try await waitUntil("new sync live") { isLive(model) }
    hold.release()
    await pause.value

    #expect(isLive(model))
    // The new sync is still the model's: a history asked of it is read.
    #expect(await model.loadHistory(conversationID: "conv_1"))
    await model.signOut()
  }

  @Test
  func `a sign-out during a live stream does not reconnect`() async throws {
    let backend = FakeBackend()
    let model = try makeModel(backend, backoff: InstantBackoff())
    await model.loadIfNeeded()
    try await waitUntil("live") { isLive(model) }

    await model.signOut()
    backend.dropStream()
    await returnFromBackground(model)
    try await Task.sleep(for: .milliseconds(500))
    #expect(backend.eventOpens.count == 1)
    #expect(model.syncStatus == nil)
  }

  @Test
  func `two starts at once leave one sync running`() async throws {
    let gated = GatedBackend(failsFirstSessionRead: false)
    gated.openSession()
    gated.shutLists(false)
    gated.backend.stage { $0.failingLists = true }
    let model = try makeModel(gated)
    await model.loadIfNeeded()
    try await waitUntil("failed") { if case .ended(.failed) = model.syncStatus { true } else { false } }
    gated.backend.stage { $0.failingLists = false }
    gated.shutLists(true)

    let first = Task { await model.retrySync() }
    let second = Task { await model.retrySync() }
    await first.value
    await second.value
    try await Task.sleep(for: .milliseconds(300))
    #expect(gated.listsWaiting == 1)

    gated.shutLists(false)
    try await waitUntil("live") { isLive(model) }
    #expect(gated.backend.eventOpens.count == 1)
    await model.signOut()
  }
}
