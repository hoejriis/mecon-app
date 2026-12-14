import Foundation
@testable import MECONReaderAPI
import Testing

/// A secret item whose read can be made to fail, as a locked Keychain does.
final class FailingDiscoverySecretItem: DiscoverySecretItem, @unchecked Sendable {
  let inner = InMemoryDiscoverySecretItem()
  let failRead = Lock(false)

  func read() throws -> Data? {
    if failRead.with({ $0 }) { throw DiscoverySecretItemError.storeFailed(operation: "read", status: -25308) }
    return try inner.read()
  }

  func write(_ data: Data) throws {
    try inner.write(data)
  }

  func remove() throws {
    try inner.remove()
  }
}

@Suite(.timeLimit(.minutes(1))) struct DiscoveryPersistenceTests {
  /// An enrolled client with sessions, a cursor, a draft, an ambiguous attempt and the pinned root, from the fake world.
  private func enrolledStore() async throws -> (DiscoveryCaseRunner.Harness, DiscoveryStore) {
    let world = try FakeDiscoveryWorld(spec: DiscoveryFixtures.world())
    let client = EndpointDiscoveryClient(kind: .native, user: "u1", transport: world, verifier: FakeCrypto(), now: 0)
    let h = DiscoveryCaseRunner.Harness(world: world, client: client, user: "u1")
    _ = await h.enrol(via: "ep-local", deployment: "D1")
    for ep in ["ep-local", "ep-cloud"] {
      _ = h.signIn(ep)
    }
    await h.advance(2)
    world.instances["L1"]?.events = ["e1", "e2"]
    await h.advance(2)
    client.saveDraft(id: "d1", text: "hello")
    world.outcomes["a1"] = ["lost_response"]
    _ = await client.send(attempt: "a1", draft: "d1")
    return (h, client.store)
  }

  private func temporaryURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("discovery-\(UUID().uuidString)", isDirectory: true).appendingPathComponent("store.json")
  }

  @Test func `a saved store loads back whole through a real file, and a client built from it resumes`() async throws {
    let (h, store) = try await enrolledStore()
    expectFalse(store.sessions.isEmpty)
    expectNotNil(store.catalogue)
    expectNotNil(store.pinned)
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let archive = DiscoveryStoreArchive(file: FileDiscoveryBlobStorage(url: url), secrets: InMemoryDiscoverySecretItem())
    try archive.save(store)
    let loaded = try archive.load()
    expectEqual(loaded.status, .restored)
    expectEqual(loaded.store, store)
    let again = EndpointDiscoveryClient(kind: .native, user: "u1", transport: h.world, verifier: FakeCrypto(), store: loaded.store, now: h.world.now)
    let after = again.snapshot()
    expectEqual(after.state, .probing)
    expectEqual(after.catalogue.version, 1)
    expectEqual(after.catalogue.root, store.pinned?.rootKey)
    expectEqual(after.sessions["ep-local"] ?? nil, .login)
    expectEqual(after.drafts, ["d1"])
    expectEqual(after.attempts["a1"]?.state, .ambiguous)
    h.world.tick()
    await again.tick(now: h.world.now)
    expectEqual(again.snapshot().active, "ep-local")
  }

  @Test func `session ids go to the secret item only, never to the file`() async throws {
    let (_, store) = try await enrolledStore()
    let file = InMemoryDiscoveryBlobStorage()
    let secrets = InMemoryDiscoverySecretItem()
    try DiscoveryStoreArchive(file: file, secrets: secrets).save(store)
    let text = try String(decoding: unwrap(file.contents), as: UTF8.self)
    let held = try String(decoding: unwrap(secrets.read()), as: UTF8.self)
    for session in store.sessions.values {
      expectFalse(text.contains(session.sid), "the file names a session id")
      expectTrue(held.contains(session.sid))
    }
    let form = try JSONDecoder().decode(DiscoveryStoreArchive.FileForm.self, from: unwrap(file.contents))
    expectEqual(form.format, DiscoveryStoreArchive.format)
    expectTrue(form.store.sessions.values.allSatisfy(\.sid.isEmpty))
  }

  @Test func `a pending sign-out keeps its session id across a save`() throws {
    var store = DiscoveryStore()
    store.pendingRevocations = [PendingRevocation(endpoint: "ep-cloud", sid: "revoke-me-1")]
    let file = InMemoryDiscoveryBlobStorage()
    let archive = DiscoveryStoreArchive(file: file, secrets: InMemoryDiscoverySecretItem())
    try archive.save(store)
    try expectFalse(String(decoding: unwrap(file.contents), as: UTF8.self).contains("revoke-me-1"))
    let loaded = try archive.load()
    expectEqual(loaded.status, .restored)
    expectEqual(loaded.store.pendingRevocations, [PendingRevocation(endpoint: "ep-cloud", sid: "revoke-me-1")])
  }

  @Test func `saving a store with no session removes the secret item`() async throws {
    let (_, store) = try await enrolledStore()
    let secrets = InMemoryDiscoverySecretItem()
    let archive = DiscoveryStoreArchive(file: InMemoryDiscoveryBlobStorage(), secrets: secrets)
    try archive.save(store)
    try expectNotNil(secrets.read())
    var signedOut = store
    signedOut.sessions = [:]
    signedOut.pendingRevocations = []
    try archive.save(signedOut)
    try expectNil(secrets.read())
    try expectEqual(archive.load().store, signedOut)
  }

  @Test func `nothing stored loads as empty and drops stray session ids`() throws {
    let secrets = InMemoryDiscoverySecretItem(data: Data(#"{"sessions":{"ep-local":"orphan"},"revocations":{}}"#.utf8))
    let loaded = try DiscoveryStoreArchive(file: InMemoryDiscoveryBlobStorage(), secrets: secrets).load()
    expectEqual(loaded.status, .empty)
    expectEqual(loaded.store, DiscoveryStore())
    try expectNil(secrets.read())
  }

  @Test(arguments: [
    ("not json", "unreadable"),
    (#"{"format":1,"store":{"sessions":{"#, "unreadable"),
    (#"{"format":1}"#, "unreadable"),
    (#"{"format":1,"store":{"catalogue":{"nonsense":true}}}"#, "unreadable"),
    (#"{"format":2,"store":{}}"#, "unknown_format"),
    ("", "unreadable")
  ])
  func `a damaged file does not crash, recovers to not enrolled and says so`(bytes: String, reason: String) throws {
    let file = InMemoryDiscoveryBlobStorage(data: Data(bytes.utf8))
    let secrets = InMemoryDiscoverySecretItem(data: Data(#"{"sessions":{"ep-local":"stale"},"revocations":{}}"#.utf8))
    let loaded = try DiscoveryStoreArchive(file: file, secrets: secrets).load()
    expectEqual(loaded.status, .recovered(reason: reason))
    expectEqual(loaded.store, DiscoveryStore())
    expectNil(file.contents, "the damaged file is discarded")
    try expectNil(secrets.read(), "and so are the session ids it named")
    let client = EndpointDiscoveryClient(kind: .native, user: "u1", transport: NeverCalledTransport(), verifier: FakeCrypto(), store: loaded.store, now: 0)
    expectEqual(client.snapshot().state, .notEnrolled)
  }

  @Test func `the enrolment file and its directory are excluded from backups after every save`() throws {
    let url = temporaryURL()
    let directory = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = FileDiscoveryBlobStorage(url: url)
    try file.save(Data("one".utf8))
    // A second atomic save replaces the file; the flag must be set again.
    try file.save(Data("two".utf8))
    try expectEqual(file.load(), Data("two".utf8))
    #if canImport(Darwin)
      expectTrue(file.isExcludedFromBackup)
      expectTrue(BackupExclusion.isExcluded(directory))
      // The file carries its own flag, not only the directory's.
      var values = URLResourceValues()
      values.isExcludedFromBackup = false
      var unflagged = directory
      try unflagged.setResourceValues(values)
      expectTrue(file.isExcludedFromBackup)
    #else
      expectFalse(file.isExcludedFromBackup)
    #endif
  }

  @Test func `a damaged real file recovers the same way`() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let file = FileDiscoveryBlobStorage(url: url)
    try file.save(Data([0xFF, 0x00, 0x7B]))
    let loaded = try DiscoveryStoreArchive(file: file, secrets: InMemoryDiscoverySecretItem()).load()
    expectEqual(loaded.status, .recovered(reason: "unreadable"))
    expectFalse(FileManager.default.fileExists(atPath: url.path))
  }

  @Test func `missing or unreadable session ids drop those sessions and keep the enrolment`() async throws {
    let (_, store) = try await enrolledStore()
    for damaged in [nil, Data("garbage".utf8), Data(#"{"sessions":{"ep-local":""},"revocations":{}}"#.utf8)] {
      let file = InMemoryDiscoveryBlobStorage()
      let secrets = InMemoryDiscoverySecretItem()
      let archive = DiscoveryStoreArchive(file: file, secrets: secrets)
      try archive.save(store)
      if let damaged { try secrets.write(damaged) } else { try secrets.remove() }
      let loaded = try archive.load()
      expectEqual(loaded.status, .restoredWithoutSessions(endpoints: store.sessions.keys.sorted()))
      expectTrue(loaded.store.sessions.isEmpty)
      expectEqual(loaded.store.catalogue, store.catalogue)
      expectEqual(loaded.store.pinned, store.pinned)
      expectEqual(loaded.store.drafts, store.drafts)
      expectEqual(loaded.store.attempts, store.attempts)
      expectEqual(loaded.store.cursors, store.cursors)
    }
  }

  @Test func `only the session whose id is missing is dropped`() async throws {
    let (_, store) = try await enrolledStore()
    let secrets = InMemoryDiscoverySecretItem()
    let archive = DiscoveryStoreArchive(file: InMemoryDiscoveryBlobStorage(), secrets: secrets)
    try archive.save(store)
    let localSid = try unwrap(store.sessions["ep-local"]?.sid)
    try secrets.write(Data(#"{"sessions":{"ep-local":"\#(localSid)"},"revocations":{}}"#.utf8))
    let loaded = try archive.load()
    expectTrue(store.sessions.count > 1)
    expectEqual(loaded.status, .restoredWithoutSessions(endpoints: store.sessions.keys.filter { $0 != "ep-local" }.sorted()))
    try expectEqual(loaded.store.sessions, ["ep-local": unwrap(store.sessions["ep-local"])])
  }

  @Test func `a secure store that refuses to read is reported, and nothing is discarded`() async throws {
    let (_, store) = try await enrolledStore()
    let file = InMemoryDiscoveryBlobStorage()
    let secrets = FailingDiscoverySecretItem()
    let archive = DiscoveryStoreArchive(file: file, secrets: secrets)
    try archive.save(store)
    let before = file.contents
    secrets.failRead.with { $0 = true }
    try expectThrows(archive.load())
    expectEqual(file.contents, before)
    try expectNotNil(secrets.inner.read())
    secrets.failRead.with { $0 = false }
    try expectEqual(archive.load().store, store)
  }

  @Test func `erase forgets the file and the session ids`() async throws {
    let (_, store) = try await enrolledStore()
    let file = InMemoryDiscoveryBlobStorage()
    let secrets = InMemoryDiscoverySecretItem()
    let archive = DiscoveryStoreArchive(file: file, secrets: secrets)
    try archive.save(store)
    try archive.erase()
    expectNil(file.contents)
    try expectNil(secrets.read())
    try expectEqual(archive.load().status, .empty)
  }

  @Test func `the default file is under Application Support`() throws {
    let url = try FileDiscoveryBlobStorage.defaultURL(name: "dep-test")
    expectEqual(url.lastPathComponent, "dep-test.json")
    expectEqual(url.deletingLastPathComponent().lastPathComponent, "EndpointDiscovery")
    expectTrue(url.path.contains("Application Support") || url.path.contains(".local/share") || url.path.contains("/share/"))
  }
}

struct NeverCalledTransport: EndpointTransport {
  func catalogue(from endpoint: EndpointRef, entitlement: CatalogueEntitlement) async -> EndpointReply<EndpointCatalogue> {
    .failed(.refused)
  }

  func identity(from endpoint: EndpointRef, nonce: String) async -> EndpointReply<IdentityResponse> {
    .failed(.refused)
  }

  func checkSession(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
    .failed(.refused)
  }

  func requestGrant(at endpoint: EndpointRef, sessionId: String, audienceInstance: String) async -> EndpointReply<GrantDocument> {
    .failed(.refused)
  }

  func exchange(at endpoint: EndpointRef, grant: GrantDocument) async -> EndpointReply<ExchangedSession> {
    .failed(.refused)
  }

  func signOut(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
    .failed(.refused)
  }

  func send(to endpoint: EndpointRef, request: DiscoverySendRequest) async -> DiscoverySendReply {
    .noAnswer
  }

  func events(at endpoint: EndpointRef, sessionId: String, cursor: String?) async -> EndpointReply<EventPage> {
    .failed(.refused)
  }

  func connectionRefused(at endpoint: EndpointRef) async -> Bool {
    true
  }
}

#if canImport(Security)
  /// Real Keychain. Off by default: an unsigned test host or simulator can fail or hang on it. Run with MECON_KEYCHAIN_TESTS=1.
  @Suite(.serialized, .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["MECON_KEYCHAIN_TESTS"] == "1"))
  struct KeychainDiscoverySecretItemTests {
    @Test func `the Keychain item writes, replaces, reads and removes`() throws {
      let item = KeychainDiscoverySecretItem(service: "mecon.endpoint-discovery.test-\(UUID().uuidString)", account: "sessions-test")
      defer { try? item.remove() }
      try expectNil(item.read())
      try item.write(Data("one".utf8))
      try expectEqual(item.read(), Data("one".utf8))
      try item.write(Data("two".utf8))
      try expectEqual(item.read(), Data("two".utf8))
      try item.remove()
      try expectNil(item.read())
      try item.remove()
    }

    @Test func `a store round-trips with its session ids in the Keychain`() throws {
      var store = DiscoveryStore()
      store.sessions["ep-local"] = EndpointSession(sid: "kc-sid-1", expires: 100, via: .login)
      let item = KeychainDiscoverySecretItem(service: "mecon.endpoint-discovery.test-\(UUID().uuidString)", account: "sessions-test")
      defer { try? item.remove() }
      let archive = DiscoveryStoreArchive(file: InMemoryDiscoveryBlobStorage(), secrets: item)
      try archive.save(store)
      let loaded = try archive.load()
      expectEqual(loaded.status, .restored)
      expectEqual(loaded.store, store)
      try archive.erase()
      try expectNil(item.read())
    }
  }
#endif
