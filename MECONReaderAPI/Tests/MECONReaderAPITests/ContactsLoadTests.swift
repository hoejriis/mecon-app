import Foundation
@testable import MECONReaderAPI
import Testing

/// The contacts can be many pages. A first load shows the lists with their first page, and
/// the rest follows. Until then the snapshot says that contacts are missing.
@Suite(.timeLimit(.minutes(1))) struct ContactsLoadTests {
  typealias Sync = AccountSyncTests

  /// `pages` contact pages of one contact each, `contact_1` on. Page n+1 is asked for with
  /// the cursor `p<n>` that only page n carries.
  final class Contacts: @unchecked Sendable {
    struct State {
      var pages = 3
      var name = "First"
      var holding = false
      /// Answers for the pages after the first, before the normal one.
      var failures: [HTTPResponse] = []
      /// The answer for every page after the first while it is set. A load that fails before the stream
      /// has connected is made once more at the connect, so a failure that is to last cannot be a single answer.
      var failing: HTTPResponse?
      var asked: [String] = []
    }

    let state = Lock(State())

    func set(_ change: (inout State) -> Void) {
      state.with { change(&$0) }
    }

    /// The cursors asked for, "-" for the first page.
    var asked: [String] {
      state.with { $0.asked }
    }

    func handler(_ server: Sync.Server, first: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse? = { _ in nil }) -> MockTransport.Handler {
      let base = server.handler
      return { [state] request in
        if let answer = try await first(request) { return answer }
        guard request.url.path.hasSuffix("/contacts") else { return try await base(request) }
        let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems
        let cursor = query?.first { $0.name == "cursor" }?.value
        state.with { $0.asked.append(cursor ?? "-") }
        if cursor != nil {
          while state.with({ $0.holding }) {
            try await Task.sleep(for: .milliseconds(2))
          }
          if let failure = state.with({ $0.failures.isEmpty ? nil : $0.failures.removeFirst() }) { return failure }
          if let failing = state.with({ $0.failing }) { return failing }
        }
        let n = Int(cursor?.dropFirst() ?? "0") ?? 0
        let s = state.with { $0 }
        return jsonResponse(Sync.Server.list([[
          "id": "contact_\(n + 1)", "display_name": s.name, "public_key_prefix": "cd34", "last_heard_at": NSNull(),
        ]], next: n + 1 < s.pages ? "p\(n + 1)" : nil))
      }
    }
  }

  static func ids(_ snapshot: ReadSnapshot?) -> [String] {
    snapshot?.contacts.map(\.id) ?? []
  }

  /// Runs `body` with a live sync and what it has published, then stops it.
  static func running(_ sync: AccountSync, _ body: (@escaping @Sendable () -> [SyncUpdate]) async throws -> Void) async rethrows {
    let updates = Lock([SyncUpdate]())
    let run = Task { await sync.run() }
    let read = Task { for await update in sync.updates {
      updates.with { $0.append(update) }
    } }
    await waitUntil { Self.isLive(updates.with { $0 }) }
    try await body { updates.with { $0 } }
    run.cancel()
    await run.value
    await read.value
  }

  static func isLive(_ updates: [SyncUpdate]) -> Bool {
    if case .live = Sync.statuses(updates).last { true } else { false }
  }

  static func states(_ updates: [SyncUpdate]) -> [ListReadState] {
    Sync.snapshots(updates).map(\.contactsState)
  }

  @Test func `the lists and the stream wait for the first page of contacts only`() async {
    let contacts = Contacts()
    contacts.set { $0.holding = true }
    let (sync, transport) = Sync.make(Sync.Server(), scripts: [], handler: contacts.handler(Sync.Server()))
    await Self.running(sync) { updates in
      // Live, with every other list, while the second page has not been answered.
      let first = Sync.snapshots(updates()).first
      expectEqual(first?.conversations.count, 1)
      expectEqual(first?.devices.count, 1)
      expectEqual(Self.ids(first), ["contact_1"])
      expectEqual(first?.contactsState, .loading)
      expectEqual(Sync.count(transport, "/events"), 1)

      contacts.set { $0.holding = false }
      await waitUntil { Self.states(updates()).last == .loaded }
      expectEqual(Self.ids(Sync.snapshots(updates()).last), ["contact_1", "contact_2", "contact_3"])
    }
    // No page is read twice.
    expectEqual(contacts.asked, ["-", "p1", "p2"])
  }

  @Test func `contacts of one page are loaded at once and read once`() async {
    let contacts = Contacts()
    contacts.set { $0.pages = 1 }
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], handler: contacts.handler(Sync.Server()))
    await Self.running(sync) { updates in
      try? await Task.sleep(for: .milliseconds(50))
      expectEqual(Self.states(updates()), [.loaded])
    }
    expectEqual(contacts.asked, ["-"])
  }

  @Test func `a failure while reading the rest is said, keeps what was read and can be tried again`() async {
    let contacts = Contacts()
    contacts.set { $0.failing = jsonResponse(403, errorBody("synthetic")) }
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], handler: contacts.handler(Sync.Server()))
    await Self.running(sync) { updates in
      await waitUntil { Self.states(updates()).last == .failed }
      expectEqual(Self.ids(Sync.snapshots(updates()).last), ["contact_1"])
      expectTrue(Self.isLive(updates()))

      contacts.set { $0.failing = nil }
      // The first call may join the load made at the connect, and that one may still fail.
      var loaded = await sync.loadContacts()
      if !loaded { loaded = await sync.loadContacts() }
      expectTrue(loaded)
      await waitUntil { Self.states(updates()).last == .loaded }
      // It is said to be loading again before it is loaded.
      expectEqual(Self.states(updates()).prefix(2), [.loading, .failed])
      expectEqual(Self.states(updates()).suffix(3), [.failed, .loading, .loaded])
      expectEqual(Self.ids(Sync.snapshots(updates()).last), ["contact_1", "contact_2", "contact_3"])
    }
    // The first cursor may be old by then: read from the start.
    expectEqual(contacts.asked.prefix(2), ["-", "p1"])
    expectEqual(contacts.asked.suffix(4), ["p1", "-", "p1", "p2"])
  }

  @Test func `a sync that resumes reads the contacts the one before it did not finish`() async {
    let contacts = Contacts()
    contacts.set { $0.holding = true }
    let cache = ReadModelCache()
    let (first, _) = Sync.make(Sync.Server(), scripts: [], cache: cache, handler: contacts.handler(Sync.Server()))
    await Self.running(first) { _ in await waitUntil { contacts.asked == ["-", "p1"] } }
    let held = await cache.snapshot(for: Sync.alice)
    // Stopped is not failed, and never loaded.
    expectEqual(held?.contactsState, .loading)

    contacts.set { $0.holding = false }
    let (second, transport) = Sync.make(Sync.Server(), scripts: [], cache: cache, resumeFrom: "c0",
                                        handler: contacts.handler(Sync.Server()))
    await Self.running(second) { updates in
      await waitUntil { Self.states(updates()).last == .loaded }
      expectEqual(Self.ids(Sync.snapshots(updates()).last), ["contact_1", "contact_2", "contact_3"])
    }
    expectEqual(Sync.count(transport, "/devices"), 0)
  }

  @Test func `lists read again while the rest is read discard the older contacts`() async throws {
    let contacts = Contacts()
    contacts.set { $0.holding = true }
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], handler: contacts.handler(Sync.Server()))
    try await Self.running(sync) { updates in
      await waitUntil { contacts.asked.count == 2 }
      contacts.set { $0.name = "Second" }
      let envelope = try JSONDecoder().decode(EventEnvelope.self, from: Data(envelopeJSON("e1", kind: "resync_required", resource: nil).utf8))
      let carriedOn = await sync.apply(envelope)
      expectTrue(carriedOn)
      // Still waiting for no more than the first page.
      await waitUntil { Sync.snapshots(updates()).count == 2 }
      expectEqual(Self.states(updates()), [.loading, .loading])
      contacts.set { $0.holding = false }
      await waitUntil { Self.states(updates()).last == .loaded }
      let last = Sync.snapshots(updates()).last
      expectEqual(Self.ids(last), ["contact_1", "contact_2", "contact_3"])
      expectEqual(last?.contacts.map(\.displayName), ["Second", "Second", "Second"])
    }
    expectEqual(contacts.asked, ["-", "p1", "-", "p2", "p1", "p2"])
  }

  @Test(arguments: [401, 403, 503]) func `a page that fails after the lists were read again does not fail the new ones`(status: Int) async throws {
    let contacts = Contacts()
    contacts.set {
      $0.holding = true
      $0.failures = [jsonResponse(status, errorBody("synthetic"))]
    }
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], handler: contacts.handler(Sync.Server()))
    try await Self.running(sync) { updates in
      await waitUntil { contacts.asked.count == 2 }
      contacts.set { $0.name = "Second" }
      let envelope = try JSONDecoder().decode(EventEnvelope.self, from: Data(envelopeJSON("e1", kind: "authorization_changed", resource: nil).utf8))
      let carriedOn = await sync.apply(envelope)
      expectTrue(carriedOn)
      await waitUntil { Sync.snapshots(updates()).count == 2 }
      contacts.set { $0.holding = false }
      await waitUntil { [.loaded, .failed].contains(Self.states(updates()).last) }
      expectEqual(Self.states(updates()), [.loading, .loading, .loaded])
      let last = Sync.snapshots(updates()).last
      expectEqual(Self.ids(last), ["contact_1", "contact_2", "contact_3"])
      expectEqual(last?.contacts.map(\.displayName), ["Second", "Second", "Second"])
    }
    // On from the first page of the new lists.
    expectEqual(contacts.asked, ["-", "p1", "-", "p1", "p2"])
  }

  @Test func `once the contacts are held, a reload replaces them at once`() async throws {
    let contacts = Contacts()
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], handler: contacts.handler(Sync.Server()))
    try await Self.running(sync) { updates in
      await waitUntil { Self.states(updates()).last == .loaded }
      let before = Sync.snapshots(updates()).count
      let envelope = try JSONDecoder().decode(EventEnvelope.self, from: Data(envelopeJSON("e1", kind: "resync_required", resource: nil).utf8))
      let carriedOn = await sync.apply(envelope)
      expectTrue(carriedOn)
      await waitUntil { Sync.snapshots(updates()).count == before + 1 }
      let last = Sync.snapshots(updates()).last
      expectEqual(last?.contactsState, .loaded)
      expectEqual(Self.ids(last), ["contact_1", "contact_2", "contact_3"])
    }
  }

  @Test func `contacts read meanwhile after a write are not overwritten by the older read`() async {
    let contacts = Contacts()
    contacts.set { $0.holding = true }
    let cache = ReadModelCache()
    let (sync, transport) = Sync.make(Sync.Server(), scripts: [], cache: cache, handler: contacts.handler(Sync.Server()))
    await Self.running(sync) { _ in
      await waitUntil { contacts.asked.count == 2 }
      await cache.update(for: Sync.alice) {
        $0.contacts = []
        $0.contactsState = .loaded
      }
      let reads = Sync.count(transport, "/session")
      contacts.set { $0.holding = false }
      await waitUntil { Sync.count(transport, "/session") == reads + 1 }
      try? await Task.sleep(for: .milliseconds(50))
      let held = await sync.snapshot
      expectEqual(Self.ids(held), [])
    }
  }

  @Test func `a user change while the rest is read discards the account`() async {
    let server = Sync.Server()
    let contacts = Contacts()
    let cache = ReadModelCache()
    // The lists' two session reads are Alice; the one after the contacts is Bob.
    server.set { $0.bobAfterSessionReads = 2 }
    let (sync, _) = Sync.make(server, scripts: [], cache: cache, handler: contacts.handler(server))
    let updates = await Sync.run(sync) { _ in false }
    expectEqual(Sync.statuses(updates).last, .ended(.accountChanged))
    expectTrue(Sync.snapshots(updates).allSatisfy { Self.ids($0) == ["contact_1"] })
    let scopes = await cache.scopes
    expectTrue(scopes.isEmpty)
  }

  @Test func `a revoked session while the rest is read discards the account, an unclear 401 does not`() async {
    let contacts = Contacts()
    contacts.set { $0.failures = [jsonResponse(401, errorBody("session_revoked"))] }
    let cache = ReadModelCache()
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], cache: cache, handler: contacts.handler(Sync.Server()))
    let updates = await Sync.run(sync) { _ in false }
    expectEqual(Sync.statuses(updates).last, .ended(.revoked))
    let scopes = await cache.scopes
    expectTrue(scopes.isEmpty)

    let other = Contacts()
    other.set { $0.failing = HTTPResponse(status: 401) }
    let (kept, _) = Sync.make(Sync.Server(), scripts: [], handler: other.handler(Sync.Server()))
    await Self.running(kept) { updates in
      await waitUntil { Self.states(updates()).last == .failed }
      expectTrue(Self.isLive(updates()))
    }
  }

  // MARK: Mapping and keeping

  static func snapshot(_ contacts: [Contact], _ state: ListReadState) throws -> ReadSnapshot {
    var snapshot = try CacheWorld.snapshot([])
    snapshot.contacts = contacts
    snapshot.contactsState = state
    return snapshot
  }

  @Test(arguments: [ListReadState.loading, .failed])
  func `a contact not among those read so far is not called unknown`(state: ListReadState) throws {
    let held = try LocalDestinationTests.contact("contact_1", prefix: "abcdef01")
    let key = LocalDestinationTests.key([0xAB, 0xCD, 0xEF, 0x01])
    let missing = Target(kind: .contact, id: "contact_9")
    func map(_ target: Target, _ state: ListReadState) throws -> LocalMapping? {
      try LocalMapping.map(target, in: Self.snapshot([held], state), deviceContactKeys: [key], deviceChannels: [])
    }
    try expectNil(map(missing, state))
    try expectEqual(map(missing, .loaded), .refused(.targetUnknown))
    // One that was read maps already, and channels do not depend on the contacts.
    try expectEqual(map(Target(kind: .contact, id: "contact_1"), state), .mapped(.contact(publicKey: key)))
    try expectEqual(map(Target(kind: .channel, id: "chan_9"), state), .refused(.targetUnknown))
  }

  @Test(arguments: [ListReadState.loading, .failed])
  func `a part of the contacts does not replace those kept for offline use`(state: ListReadState) async throws {
    let world = CacheWorld()
    let kept = try ["contact_1", "contact_2"].map { try LocalDestinationTests.contact($0, prefix: "abcdef01") }
    try await world.cache.recordSnapshot(Self.snapshot(kept, .loaded), as: CacheWorld.alice)
    try await world.cache.recordSnapshot(Self.snapshot([kept[0]], state), as: CacheWorld.alice)
    let part = try await world.cache.load(CacheWorld.alice)
    expectEqual(part?.contacts?.map(\.id), ["contact_1", "contact_2"])
    try await world.cache.recordSnapshot(Self.snapshot([kept[1]], .loaded), as: CacheWorld.alice)
    let whole = try await world.cache.load(CacheWorld.alice)
    expectEqual(whole?.contacts?.map(\.id), ["contact_2"])
  }
}
