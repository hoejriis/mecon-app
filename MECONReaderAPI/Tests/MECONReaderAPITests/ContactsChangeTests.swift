import Foundation
@testable import MECONReaderAPI
import Testing

/// What happens to the contacts when something changes while their pages are read (Issue #253).
@Suite(.timeLimit(.minutes(1))) struct ContactsChangeTests {
  typealias Sync = AccountSyncTests
  typealias Load = ContactsLoadTests

  /// Contacts that change between reads, one to a page. An answer is made when it is asked for,
  /// so one that is held back is older than what changed meanwhile.
  final class Book: @unchecked Sendable {
    struct Entry {
      var id: String
      var label = "Old"
      var revision = 1
    }

    struct State {
      var entries = (1...3).map { Entry(id: "contact_\($0)") }
      /// Paths, and cursors of contact pages ("-" for the first), whose answers wait.
      var held: Set<String> = []
      var failures: [String: HTTPResponse] = [:]
      var asked: [String] = []

      /// Fails the next read of this page, held until the test lets it go: a failure before the
      /// stream is live is read again at once when it connects.
      mutating func failLater(_ cursor: String) {
        failures[cursor] = jsonResponse(403, errorBody("synthetic"))
        held = [cursor]
      }
    }

    let state = Lock(State())

    func set(_ change: (inout State) -> Void) {
      state.with { change(&$0) }
    }

    var asked: [String] {
      state.with { $0.asked }
    }

    static func object(_ entry: Entry) -> [String: Any] {
      [
        "id": entry.id, "display_name": entry.id, "public_key_prefix": "cd34", "last_heard_at": NSNull(),
        "label": entry.label, "revision": entry.revision,
      ]
    }

    static func contact(_ entry: Entry) throws -> Contact {
      try JSONDecoder().decode(Contact.self, from: jsonData(object(entry)))
    }

    var handler: MockTransport.Handler {
      let base = Sync.Server().handler
      return { [state] request in
        let name = request.url.lastPathComponent
        guard name == "contacts" else {
          let answer = try await base(request)
          try await Self.wait(state, name)
          return answer
        }
        let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems
        let cursor = query?.first { $0.name == "cursor" }?.value ?? "-"
        let (entries, failure) = state.with { s in
          s.asked.append(cursor)
          return (s.entries, s.failures.removeValue(forKey: cursor))
        }
        try await Self.wait(state, cursor)
        if let failure { return failure }
        let n = Int(cursor.dropFirst()) ?? 0
        return jsonResponse(Sync.Server.list(entries.dropFirst(n).prefix(1).map(Self.object),
                                             next: n + 1 < entries.count ? "p\(n + 1)" : nil))
      }
    }

    private static func wait(_ state: Lock<State>, _ name: String) async throws {
      while state.with({ $0.held.contains(name) }) {
        try await Task.sleep(for: .milliseconds(2))
      }
    }
  }

  static func labels(_ snapshot: ReadSnapshot?) -> [String?] {
    snapshot?.contacts.map(\.label) ?? []
  }

  /// What the app does once the Backend has answered an edit.
  static func save(_ entry: Book.Entry, in cache: ReadModelCache) async throws {
    let saved = try Book.contact(entry)
    await cache.contactsChanged(for: Sync.alice) { snapshot in
      guard let index = snapshot.contacts.firstIndex(where: { $0.id == saved.id }) else { return }
      snapshot.contacts[index] = saved
    }
  }

  /// Has all lists read again. `carriesOn` is false when that is to stop synchronization.
  static func reload(_ sync: AccountSync, _ id: String = "e1", carriesOn: Bool = true) async throws {
    let envelope = try JSONDecoder().decode(EventEnvelope.self, from: Data(envelopeJSON(id, kind: "resync_required", resource: nil).utf8))
    let carriedOn = await sync.apply(envelope)
    expectEqual(carriedOn, carriesOn)
  }

  // MARK: 1. An edit

  @Test func `an edit saved while all contacts are read again after a failure stays`() async throws {
    let book = Book()
    book.set { $0.failLater("p1") }
    let cache = ReadModelCache()
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], cache: cache, handler: book.handler)
    try await Load.running(sync) { updates in
      book.set { $0.held = ["p2"] }
      await waitUntil { Load.states(updates()).last == .failed }
      let load = Task { await sync.loadContacts() }
      await waitUntil { book.asked.last == "p2" }
      // The first page was read before this.
      let edited = Book.Entry(id: "contact_1", label: "New", revision: 2)
      book.set { $0.entries[0] = edited }
      try await Self.save(edited, in: cache)
      book.set { $0.held = [] }
      let read = await load.value
      expectTrue(read)
      let held = await sync.snapshot
      expectEqual(held?.contactsState, .loaded)
      expectEqual(Self.labels(held), ["New", "Old", "Old"])
      // The next edit is sent with the revision the Backend holds.
      expectEqual(held?.contacts.first?.revision, 2)
    }
  }

  @Test func `an edit saved during a reload stays, and a later reload shows what the Backend holds`() async throws {
    let book = Book()
    let cache = ReadModelCache()
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], cache: cache, handler: book.handler)
    try await Load.running(sync) { updates in
      await waitUntil { Load.states(updates()).last == .loaded }
      book.set { $0.held = ["channels"] }
      let asked = book.asked.count
      let reload = Task { try await Self.reload(sync) }
      await waitUntil { book.asked.count == asked + 3 }
      let edited = Book.Entry(id: "contact_2", label: "New", revision: 2)
      book.set { $0.entries[1] = edited }
      try await Self.save(edited, in: cache)
      book.set { $0.held = [] }
      try await reload.value
      let held = await sync.snapshot
      expectEqual(Self.labels(held), ["Old", "New", "Old"])

      // Changed since by someone else. Read once: the edit is not in the way of a later read.
      book.set { $0.entries[1] = Book.Entry(id: "contact_2", label: "Later", revision: 3) }
      let before = book.asked.count
      try await Self.reload(sync, "e2")
      let later = await sync.snapshot
      expectEqual(Self.labels(later), ["Old", "Later", "Old"])
      expectEqual(book.asked.count, before + 3)
    }
  }

  // MARK: 2. A missing contact

  @Test func `only a contact missing after a failed read may be read again`() throws {
    let held = try [Book.contact(.init(id: "contact_1"))]
    let missing = Target(kind: .contact, id: "contact_9")
    try expectTrue(Load.snapshot(held, .failed).couldNotRead(missing))
    try expectFalse(Load.snapshot(held, .loading).couldNotRead(missing))
    try expectFalse(Load.snapshot(held, .loaded).couldNotRead(missing))
    try expectFalse(Load.snapshot(held, .failed).couldNotRead(Target(kind: .contact, id: "contact_1")))
    try expectFalse(Load.snapshot(held, .failed).couldNotRead(Target(kind: .channel, id: "contact_9")))
  }

  // MARK: 3. The sync stops

  @Test func `contacts being read when the sync stops on an error are not said to be loading`() async throws {
    let book = Book()
    book.set { $0.held = ["p1"] }
    let cache = ReadModelCache()
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], cache: cache, handler: book.handler)
    let updates = Lock([SyncUpdate]())
    let run = Task { await sync.run() }
    let read = Task { for await update in sync.updates {
      updates.with { $0.append(update) }
    } }
    await waitUntil { Load.isLive(updates.with { $0 }) && book.asked == ["-", "p1"] }
    // The lists cannot be read again: synchronization stops and the kept ones stay on screen.
    book.set { $0.failures["-"] = jsonResponse(403, errorBody("synthetic")) }
    let envelope = try JSONDecoder().decode(EventEnvelope.self, from: Data(envelopeJSON("e1", kind: "resync_required", resource: nil).utf8))
    let carriedOn = await sync.apply(envelope)
    expectFalse(carriedOn)
    await run.value
    await read.value
    let all = updates.with { $0 }
    if case .ended(.failed) = Sync.statuses(all).last {} else { failTest() }
    expectEqual(Load.ids(Sync.snapshots(all).last), ["contact_1"])
    expectEqual(Load.states(all).last, .failed)

    // The next sync of the account reads them.
    book.set { $0.held = [] }
    let (next, _) = Sync.make(Sync.Server(), scripts: [], cache: cache, resumeFrom: "c0", handler: book.handler)
    await Load.running(next) { updates in
      await waitUntil { Load.states(updates()).last == .loaded }
      expectEqual(Load.ids(Sync.snapshots(updates()).last), ["contact_1", "contact_2", "contact_3"])
    }
  }

  @Test func `a reload the app stops leaves the contacts to the next sync, not failed`() async {
    let book = Book()
    book.set { $0.held = ["p1"] }
    let cache = ReadModelCache()
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], cache: cache, handler: book.handler)
    await Load.running(sync) { _ in
      await waitUntil { book.asked == ["-", "p1"] }
      book.set { $0.held = ["p1", "identities"] }
      let reload = Task { try await Self.reload(sync, carriesOn: false) }
      try? await Task.sleep(for: .milliseconds(30))
      reload.cancel()
      _ = await reload.result
      let held = await cache.snapshot(for: Sync.alice)
      expectEqual(held?.contactsState, .loading)
    }
  }

  // MARK: 4. The list shrinks

  @Test func `a reload that began before the contacts were all read does not put the first page over them`() async throws {
    let book = Book()
    book.set { $0.held = ["p1"] }
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], handler: book.handler)
    try await Load.running(sync) { updates in
      await waitUntil { book.asked == ["-", "p1"] }
      // The reload has read its first page, then the background read ends.
      book.set { $0.held = ["p1", "channels"] }
      let reload = Task { try await Self.reload(sync) }
      await waitUntil { book.asked == ["-", "p1", "-"] }
      book.set {
        $0.entries[2].label = "New"
        $0.held = ["channels"]
      }
      await waitUntil { Load.states(updates()).last == .loaded }
      let whole = Sync.snapshots(updates()).count
      book.set { $0.held = [] }
      try await reload.value
      await waitUntil { Sync.snapshots(updates()).count > whole }
      let after = Sync.snapshots(updates()).dropFirst(whole - 1)
      expectTrue(after.allSatisfy { Load.ids($0) == ["contact_1", "contact_2", "contact_3"] && $0.contactsState == .loaded })
      // What the reload read is what is shown.
      expectEqual(Self.labels(after.last), ["Old", "Old", "New"])
    }
  }

  // MARK: 5. A removal

  @Test(arguments: [false, true])
  func `a contact removed while the rest is read does not come back`(afterFailure: Bool) async {
    let book = Book()
    book.set {
      if afterFailure { $0.failLater("p1") } else { $0.held = ["p2"] }
    }
    let cache = ReadModelCache()
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], cache: cache, handler: book.handler)
    await Load.running(sync) { updates in
      if afterFailure {
        book.set { $0.held = ["p2"] }
        await waitUntil { Load.states(updates()).last == .failed }
        Task { await sync.loadContacts() }
      }
      await waitUntil { book.asked.last == "p2" }
      // Its page was answered already, and no list shows it yet.
      book.set { $0.entries.remove(at: 1) }
      await cache.contactsChanged(for: Sync.alice)
      book.set { $0.held = [] }
      await waitUntil { Load.states(updates()).last == .loaded }
      expectEqual(Load.ids(Sync.snapshots(updates()).last), ["contact_1", "contact_3"])
    }
  }

  @Test func `a contact removed during a reload does not come back`() async throws {
    let book = Book()
    let cache = ReadModelCache()
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], cache: cache, handler: book.handler)
    try await Load.running(sync) { updates in
      await waitUntil { Load.states(updates()).last == .loaded }
      let whole = Sync.snapshots(updates()).count
      book.set { $0.held = ["channels"] }
      let asked = book.asked.count
      let reload = Task { try await Self.reload(sync) }
      await waitUntil { book.asked.count == asked + 3 }
      book.set { $0.entries.remove(at: 1) }
      await cache.contactsChanged(for: Sync.alice)
      book.set { $0.held = [] }
      try await reload.value
      await waitUntil { Sync.snapshots(updates()).count > whole }
      // Not even for a moment.
      expectTrue(Sync.snapshots(updates()).dropFirst(whole).allSatisfy { Load.ids($0) == ["contact_1", "contact_3"] })
    }
  }

  @Test func `a page dropped for a change leaves no cursor to read on from`() async throws {
    let book = Book()
    book.set { $0.failLater("p1") }
    let cache = ReadModelCache()
    let (sync, _) = Sync.make(Sync.Server(), scripts: [], cache: cache, handler: book.handler)
    try await Load.running(sync) { updates in
      book.set { $0.held = ["channels"] }
      await waitUntil { Load.states(updates()).last == .failed }
      let asked = book.asked.count
      let reload = Task { try await Self.reload(sync, carriesOn: false) }
      await waitUntil { book.asked.count == asked + 1 }
      // Removed while the lists are read, so their first page is dropped; the read that replaces it fails.
      book.set {
        $0.entries.removeFirst()
        $0.failures["-"] = jsonResponse(503, errorBody("synthetic"))
      }
      await cache.contactsChanged(for: Sync.alice) { $0.contacts.removeAll { $0.id == "contact_1" } }
      book.set { $0.held = ["-"] }
      await waitUntil { book.asked.count == asked + 2 }
      let load = Task { await sync.loadContacts() }
      await waitUntil { book.asked.count > asked + 2 }
      expectEqual(book.asked.last, "-", "from the first page, not on from the one dropped")
      book.set { $0.held = [] }
      _ = await load.value
      try await reload.value
      let held = await sync.snapshot
      expectTrue(held?.contactsState != .loaded || Load.ids(held) == ["contact_2", "contact_3"], "a part is not said to be all")
    }
  }

  @Test func `of two reads after writes, the one that began before the last write is not stored`() async throws {
    let cache = ReadModelCache()
    var snapshot = try CacheWorld.snapshot([])
    snapshot.scope = Sync.alice
    try await cache.store(snapshot, for: Sync.alice)
    let old = try [Book.contact(.init(id: "contact_1"))]
    let older = await cache.revision
    await cache.contactsChanged(for: Sync.alice)
    let newer = await cache.revision
    await cache.update(for: Sync.alice, contactsReadSince: newer) { $0.contacts = [] }
    let late = await cache.update(for: Sync.alice, contactsReadSince: older) { $0.contacts = old }
    expectTrue(late == nil)
    let held = await cache.snapshot(for: Sync.alice)
    expectEqual(held?.contacts.count, 0)
    // Another account's contacts did not change.
    let other = AccountScope(host: Sync.host, userID: "usr_synthetic_bob")
    snapshot.scope = other
    try await cache.store(snapshot, for: other)
    let theirs = await cache.update(for: other, contactsReadSince: older) { $0.contacts = old }
    expectEqual(theirs?.snapshot.contacts.count, 1)
  }
}
