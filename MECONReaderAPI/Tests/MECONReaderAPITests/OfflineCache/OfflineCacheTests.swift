import Foundation
@testable import MECONReaderAPI
import Testing
#if canImport(Security)
  import Security
#endif

// The encrypted offline cache: scope isolation, the clock high-water mark, retention and
// bounds, purge, renewal and trusted unlock. Synthetic data only; no Keychain item is written.

private typealias W = LeaseWorld
private typealias C = CacheWorld

@Suite(.timeLimit(.minutes(1))) struct OfflineCacheIsolationTests {
  @Test func `each user and namespace has its own storage name, sharing the namespace prefix`() {
    let world = C()
    let alice = world.cache.storageName(for: C.alice)
    let bob = world.cache.storageName(for: C.bob)
    let elsewhere = world.cache.storageName(for: C.aliceElsewhere)
    expectTrue(OfflineCacheNaming.isValid(alice))
    expectTrue(alice != bob && alice != elsewhere && bob != elsewhere)
    expectEqual(alice.prefix(16), bob.prefix(16))
    expectFalse(alice.prefix(16) == elsewhere.prefix(16))
    // No id appears in a name.
    expectFalse(alice.contains("alice") || alice.contains("dep_"))
    // A Deployment and a host of the same text are different namespaces.
    expectFalse(OfflineCacheScope.deployment("x", userID: "u") == OfflineCacheScope.host("x", userID: "u"))
  }

  @Test func `one scope's file never opens as another's`() async throws {
    let world = C()
    try await world.cache.setDraft("Alice draft", conversationID: "conv_a", for: C.alice)
    try await world.cache.setDraft("Bob draft", conversationID: "conv_b", for: C.bob)
    let a = world.cache.storageName(for: C.alice)
    let b = world.cache.storageName(for: C.bob)
    let fileA = try unwrap(world.files.read(name: a))
    let keyA = try unwrap(world.keys.read(name: a))
    let keyB = try unwrap(world.keys.read(name: b))
    expectFalse(keyA == keyB)

    // Alice's file opens under her own key and scope only.
    let cipher = testCipher()
    try expectNoThrow(cipher.open(fileA, key: keyA, associatedData: C.alice.associatedData))
    try expectThrows(cipher.open(fileA, key: keyB, associatedData: C.bob.associatedData))
    try expectThrows(cipher.open(fileA, key: keyB, associatedData: C.alice.associatedData))
    // Even under the right key, the scope it was sealed for is part of what is checked.
    try expectThrows(cipher.open(fileA, key: keyA, associatedData: C.bob.associatedData))

    // Alice's file put in Bob's place does not open as Bob's.
    try world.files.write(fileA, name: b)
    await #expect(throws: OfflineCacheError.unreadable) { try await world.cache.load(C.bob) }
  }

  @Test func `contents naming another scope are refused even when they open`() async throws {
    let world = C()
    try await world.cache.setDraft("Alice draft", conversationID: "conv_a", for: C.alice)
    try await world.cache.setDraft("Bob draft", conversationID: "conv_b", for: C.bob)
    // Alice's contents sealed under Bob's key and scope: they open, but name Alice.
    let awaited1 = try await world.cache.load(C.alice)
    let aliceContents = try unwrap(awaited1)
    let b = world.cache.storageName(for: C.bob)
    let keyB = try unwrap(world.keys.read(name: b))
    let resealed = try testCipher().seal(JSONEncoder().encode(aliceContents), key: keyB, associatedData: C.bob.associatedData)
    try world.files.write(resealed, name: b)
    await #expect(throws: OfflineCacheError.scopeMismatch) { try await world.cache.load(C.bob) }
  }

  @Test func `an unreadable store is discarded and started again on the next write`() async throws {
    let world = C()
    try await world.cache.setDraft("First", conversationID: "conv_a", for: C.alice)
    let name = world.cache.storageName(for: C.alice)
    let oldKey = try unwrap(world.keys.read(name: name))
    try world.files.write(Data("damaged".utf8), name: name)
    try await world.cache.setDraft("Second", conversationID: "conv_b", for: C.alice)
    let awaited2 = try await world.cache.load(C.alice)
    let contents = try unwrap(awaited2)
    expectEqual(contents.drafts.map(\.text), ["Second"])
    try expectFalse(world.keys.read(name: name) == oldKey)
  }

  @Test func `a file left without its key is never opened and is replaced`() async throws {
    let world = C()
    try await world.cache.setDraft("First", conversationID: "conv_a", for: C.alice)
    let name = world.cache.storageName(for: C.alice)
    try world.keys.remove(name: name)
    let none = try await world.cache.load(C.alice)
    expectNil(none)
    try await world.cache.setDraft("Second", conversationID: "conv_b", for: C.alice)
    let awaited3 = try await world.cache.load(C.alice)
    expectEqual(awaited3?.drafts.map(\.text), ["Second"])
  }

  #if canImport(CryptoKit)
    @Test func `AES-GCM: the sealed file does not contain the plaintext`() async throws {
      let world = C()
      try await world.cache.setDraft("PLAINTEXT-MARKER-7c1d", conversationID: "conv_a", for: C.alice)
      let sealed = try unwrap(world.files.read(name: world.cache.storageName(for: C.alice)))
      expectNil(sealed.range(of: Data("PLAINTEXT-MARKER-7c1d".utf8)))
      expectNil(sealed.range(of: Data(W.alice.utf8)))
      // A wrong-length key is refused rather than used.
      try expectThrows(AESGCMOfflineCacheCipher().seal(Data(), key: Data(count: 16), associatedData: Data()))
    }
  #endif
}

struct OfflineCachePlatformProtectionTests {
  #if canImport(Security)
    @Test func `keys are written this-device-only, while unlocked, never synchronised`() throws {
      let store = KeychainOfflineCacheKeyStore(service: "mecon.offline-cache.test")
      let query = store.addQuery(Data(count: 32), name: "0123456789abcdef-0123456789abcdef0123456789abcdef")
      let accessible = try unwrap(query[kSecAttrAccessible as String])
      expectTrue(CFEqual(accessible as CFTypeRef, kSecAttrAccessibleWhenUnlockedThisDeviceOnly))
      expectEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
      expectEqual(query[kSecAttrService as String] as? String, "mecon.offline-cache.test")
    }
  #endif

  @Test func `the cache directory and every file are excluded from backup and fully protected`() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offline-cache-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = DirectoryOfflineCacheStorage(directory: directory)
    let name = "0123456789abcdef-0123456789abcdef0123456789abcdef"
    try storage.write(Data("one".utf8), name: name)
    // A second atomic write replaces the file; the flag must be set again.
    try storage.write(Data("two".utf8), name: name)
    try expectEqual(storage.read(name: name), Data("two".utf8))
    try expectEqual(storage.names(), [name])
    #if canImport(Darwin)
      expectTrue(DirectoryOfflineCacheStorage.isExcludedFromBackup(storage.url(for: name)))
      expectTrue(DirectoryOfflineCacheStorage.isExcludedFromBackup(directory))
      // A file reads as excluded while its directory is; the file carries its own flag too,
      // set again after the atomic rewrite replaced it.
      var values = URLResourceValues()
      values.isExcludedFromBackup = false
      var unflagged = directory
      try unflagged.setResourceValues(values)
      expectTrue(DirectoryOfflineCacheStorage.isExcludedFromBackup(storage.url(for: name)))
      expectTrue(DirectoryOfflineCacheStorage.protectedWritingOptions.contains(.completeFileProtection))
      expectTrue(DirectoryOfflineCacheStorage.protectedWritingOptions.contains(.atomic))
    #endif
    #if os(iOS)
      expectEqual(DirectoryOfflineCacheStorage.writingOptions, DirectoryOfflineCacheStorage.protectedWritingOptions)
    #endif
    try storage.remove(name: name)
    try expectNil(storage.read(name: name))
  }

  @Test func `names that are not the cache's own are never read, written or listed`() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offline-cache-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = DirectoryOfflineCacheStorage(directory: directory)
    try expectThrows(storage.write(Data(), name: "../escape"))
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data().write(to: directory.appendingPathComponent("other.sealed"))
    try expectEqual(storage.names(), [])
    try expectNil(storage.read(name: "other"))
  }
}

@Suite(.timeLimit(.minutes(1))) struct OfflineCacheClockTests {
  @Test func `the high-water mark moves forward and never back`() async throws {
    let world = C(now: W.midway)
    let first = try await world.cache.trustedClock(for: C.alice)
    expectFalse(first.isRolledBack)
    let later = W.midway.addingTimeInterval(3600)
    world.clock.now = later
    _ = try await world.cache.trustedClock(for: C.alice)
    let awaited4 = try await world.cache.load(C.alice)
    expectEqual(awaited4?.highWaterMark, later)

    // The clock set back: refused, and the mark stays where it was.
    world.clock.now = W.midway
    let rolled = try await world.cache.trustedClock(for: C.alice)
    expectTrue(rolled.isRolledBack)
    let awaited5 = try await world.cache.load(C.alice)
    expectEqual(awaited5?.highWaterMark, later)
  }

  @Test func `verifying the held lease stores the mark and fails closed on rollback`() async throws {
    let world = C(now: W.midway)
    let transport = leaseBackend(lease: { _ in issuedResponse(W.token(W.payload())) }, keys: { _ in keysResponse([W.key()]) })
    // Due for renewal at once: no lease held.
    let awaited6 = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(awaited6, .renewed(expiresAt: W.expires))

    let later = W.midway.addingTimeInterval(7200)
    world.clock.now = later
    let awaited7 = try await world.cache.verifyHeldLease(for: C.alice)
    let verified = try unwrap(awaited7)
    expectTrue((try? verified.get()) != nil)
    let awaited8 = try await world.cache.load(C.alice)
    expectEqual(awaited8?.highWaterMark, later)

    world.clock.now = W.midway
    let awaited9 = try await world.cache.verifyHeldLease(for: C.alice)
    let rolled = try unwrap(awaited9)
    expectEqual(rolled.failure, .clockRolledBack)
    let awaited10 = try await world.cache.load(C.alice)
    expectEqual(awaited10?.highWaterMark, later)
  }

  @Test func `a lease refresh with the clock set back keeps the mark and stores no lease`() async throws {
    let world = C(now: W.midway)
    let transport = leaseBackend(lease: { _ in issuedResponse(W.token(W.payload())) }, keys: { _ in keysResponse([W.key()]) })
    _ = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    let later = W.midway.addingTimeInterval(3600)
    world.clock.now = later
    let current = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(current, .current(expiresAt: W.expires))

    world.clock.now = W.midway
    let rolled = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(rolled, .rejected(.clockRolledBack))
    let stored = try await world.cache.load(C.alice)
    expectEqual(stored?.highWaterMark, later)
    expectNil(stored?.lease)
  }

  @Test func `no lease held verifies as nothing`() async throws {
    let world = C()
    let result = try await world.cache.verifyHeldLease(for: C.alice)
    expectNil(result)
  }
}

@Suite(.timeLimit(.minutes(1))) struct OfflineCacheRetentionTests {
  private static let day: TimeInterval = 86400

  @Test func `history exactly 30 days old is kept, a second older is not`() async throws {
    let now = W.midway
    let world = C(now: now)
    let edge = now.addingTimeInterval(-30 * Self.day)
    let messages = [C.message("m_old", at: edge.addingTimeInterval(-1)), C.message("m_edge", at: edge), C.message("m_new", at: now)]
    try await world.cache.recordSnapshot(C.snapshot(messages), as: C.alice)
    let awaited11 = try await world.cache.load(C.alice)
    expectEqual(awaited11?.history.map(\.messageID), ["m_edge", "m_new"])

    // A second later the edge message is past 30 days too.
    world.clock.now = now.addingTimeInterval(1)
    try await world.cache.setDraft("", conversationID: "conv_x", for: C.alice)
    let awaited12 = try await world.cache.load(C.alice)
    expectEqual(awaited12?.history.map(\.messageID), ["m_new"])
  }

  @Test func `retention runs at trusted time: setting the clock back keeps nothing older`() async throws {
    let now = W.midway
    let world = C(now: now)
    _ = try await world.cache.trustedClock(for: C.alice)
    // Thirty-one days later the mark moves on; then the clock is set back to the start.
    world.clock.now = now.addingTimeInterval(31 * Self.day)
    _ = try await world.cache.trustedClock(for: C.alice)
    world.clock.now = now
    try await world.cache.recordSnapshot(C.snapshot([C.message("m_start", at: now)]), as: C.alice)
    let awaited13 = try await world.cache.load(C.alice)
    expectEqual(awaited13?.history.count, 0)
  }

  @Test func `over the storage limit, the oldest history goes first`() async throws {
    let now = W.midway
    let one = C.message("m1", at: now.addingTimeInterval(-300), text: String(repeating: "a", count: 100))
    let limit = one.storageBytes * 2
    let world = C(now: now, limits: OfflineCacheLimits(historyBytes: limit))
    let messages = (1...3).map { n in
      C.message("m\(n)", at: now.addingTimeInterval(TimeInterval(-400 + n * 100)), text: String(repeating: "a", count: 100))
    }
    try await world.cache.setDraft("Kept draft", conversationID: "conv_d", for: C.alice)
    try await world.cache.recordSnapshot(C.snapshot(Array(messages.reversed())), as: C.alice)
    let awaited14 = try await world.cache.load(C.alice)
    let contents = try unwrap(awaited14)
    expectEqual(contents.history.map(\.messageID), ["m2", "m3"])
    // Drafts are not history: the size bound never evicts them.
    expectEqual(contents.drafts.map(\.text), ["Kept draft"])
  }

  @Test func `the size bound is inclusive and evicts by time, not by id`() {
    let now = W.midway
    let older = C.message("z_older", at: now.addingTimeInterval(-60))
    let newer = C.message("a_newer", at: now)
    let exact = OfflineCacheLimits(historyBytes: older.storageBytes + newer.storageBytes)
    expectEqual(OfflineCacheRetention.prune([newer, older], now: now, limits: exact).map(\.messageID), ["z_older", "a_newer"])
    let tight = OfflineCacheLimits(historyBytes: older.storageBytes + newer.storageBytes - 1)
    expectEqual(OfflineCacheRetention.prune([newer, older], now: now, limits: tight).map(\.messageID), ["a_newer"])
  }

  @Test func `retention can be shortened but never set past 30 days`() {
    expectEqual(OfflineCacheLimits(retention: 90 * Self.day).retention, OfflineCacheLimits.maximumRetention)
    expectEqual(OfflineCacheLimits(retention: Self.day).retention, Self.day)
    expectEqual(OfflineCacheLimits.standard.historyBytes, 50 * 1024 * 1024)
  }

  @Test func `drafts and attempts are bounded separately, newest kept`() async throws {
    let world = C(limits: OfflineCacheLimits(drafts: 2, draftBytes: 8, attempts: 2))
    for n in 1...3 {
      world.clock.now = W.midway.addingTimeInterval(TimeInterval(n))
      try await world.cache.setDraft("Draft \(n) with more text", conversationID: "conv_\(n)", for: C.alice)
      try await world.cache.recordAttempt(CachedAttempt(clientAttemptID: "att_\(n)", conversationID: "conv_\(n)",
                                                        createdAt: W.midway.addingTimeInterval(TimeInterval(n)), state: "not_confirmed"),
                                          for: C.alice)
    }
    let awaited15 = try await world.cache.load(C.alice)
    let contents = try unwrap(awaited15)
    expectEqual(contents.drafts.map(\.conversationID), ["conv_3", "conv_2"])
    expectEqual(contents.drafts.map(\.text), ["Draft 3 ", "Draft 2 "])
    expectEqual(contents.attempts.map(\.clientAttemptID), ["att_3", "att_2"])
    // An empty draft is dropped.
    try await world.cache.setDraft("", conversationID: "conv_3", for: C.alice)
    let awaited16 = try await world.cache.load(C.alice)
    expectEqual(awaited16?.drafts.map(\.conversationID), ["conv_2"])
  }

  @Test func `a draft is cut at a character boundary`() {
    expectEqual(OfflineCacheRetention.truncate("aé", toBytes: 2), "a")
    expectEqual(OfflineCacheRetention.truncate("abc", toBytes: 3), "abc")
  }

  @Test func `a snapshot of another user is refused`() async throws {
    let world = C()
    await #expect(throws: OfflineCacheError.scopeMismatch) {
      try await world.cache.recordSnapshot(C.snapshot([], user: "usr_synthetic_bob"), as: C.alice)
    }
  }
}

@Suite(.timeLimit(.minutes(1))) struct OfflineCachePurgeTests {
  private func seeded() async throws -> C {
    let world = C()
    for scope in [C.alice, C.bob, C.aliceElsewhere] {
      try await world.cache.setDraft("Draft of \(scope.userID)", conversationID: "conv_1", for: scope)
    }
    return world
  }

  @Test func `sign-out: purge deletes the scope's file and its key`() async throws {
    let world = try await seeded()
    try await world.cache.purge(C.alice)
    try expectTrue(world.holds(C.alice) == (false, false))
    try expectTrue(world.holds(C.bob) == (true, true))
    try expectTrue(world.holds(C.aliceElsewhere) == (true, true))
  }

  @Test func `leaving a Deployment purges every store of it and nothing else`() async throws {
    let world = try await seeded()
    try await world.cache.purgeNamespace(C.alice.namespace)
    try expectTrue(world.holds(C.alice) == (false, false))
    try expectTrue(world.holds(C.bob) == (false, false))
    try expectTrue(world.holds(C.aliceElsewhere) == (true, true))
  }

  @Test func `account change: another user on the Deployment purges the previous one`() async throws {
    let world = try await seeded()
    let purged = try await world.cache.activate(C.alice)
    expectEqual(purged, [world.cache.storageName(for: C.bob)])
    try expectTrue(world.holds(C.alice) == (true, true))
    try expectTrue(world.holds(C.bob) == (false, false))
    // Another namespace is another Deployment or host, not an account change.
    try expectTrue(world.holds(C.aliceElsewhere) == (true, true))
  }

  @Test func `account change also removes a key left without its file`() async throws {
    let world = try await seeded()
    try world.files.remove(name: world.cache.storageName(for: C.bob))
    try await world.cache.activate(C.alice)
    try expectTrue(world.holds(C.bob) == (false, false))
  }

  @Test(arguments: ["session_revoked", "credential_revoked"])
  func `a 401 confirming revocation purges`(code: String) async throws {
    let world = try await seeded()
    let error = ReaderAPIError.unauthenticated(APIErrorBody(code: code, message: "synthetic", requestID: "req_1", retryable: false))
    let awaited17 = await world.cache.handle(error, for: C.alice)
    expectTrue(awaited17)
    try expectTrue(world.holds(C.alice) == (false, false))
  }

  @Test func `a plain 401 or another error is not a revocation`() async throws {
    let world = try await seeded()
    let plain = ReaderAPIError.unauthenticated(APIErrorBody(code: "unauthenticated", message: "synthetic", requestID: "req_1", retryable: false))
    let awaited18 = await world.cache.handle(plain, for: C.alice)
    expectFalse(awaited18)
    let awaited19 = await world.cache.handle(ReaderAPIError.unauthenticated(nil), for: C.alice)
    expectFalse(awaited19)
    let forbidden = ReaderAPIError.forbidden(APIErrorBody(code: "session_revoked", message: "s", requestID: "r", retryable: false))
    let awaitedForbidden = await world.cache.handle(forbidden, for: C.alice)
    expectFalse(awaitedForbidden)
    let awaited20 = await world.cache.handle(ReaderAPIError.timeout, for: C.alice)
    expectFalse(awaited20)
    try expectTrue(world.holds(C.alice) == (true, true))
  }

  @Test func `a held lease no fresh key verifies was revoked: the scope is purged`() async throws {
    let world = C()
    let issuing = leaseBackend(lease: { _ in issuedResponse(W.token(W.payload())) }, keys: { _ in keysResponse([W.key()]) })
    let awaited21 = await world.cache.refreshLease(for: C.alice, client: makeClient(issuing))
    expectEqual(awaited21, .renewed(expiresAt: W.expires))
    try await world.cache.recordSnapshot(C.snapshot([C.message("m1", at: W.midway)]), as: C.alice)

    // Key A was revoked: the fresh set serves only key B.
    let rotated = leaseBackend(keys: { _ in keysResponse([W.key(W.keyB, pub: W.pubB)]) })
    let awaited22 = await world.cache.refreshLease(for: C.alice, client: makeClient(rotated))
    expectEqual(awaited22, .purged(.leaseKeyRevoked))
    try expectTrue(world.holds(C.alice) == (false, false))
    expectEqual(rotated.requests.filter { $0.url.path.hasSuffix("/leases") }.count, 0)
  }

  @Test func `a 401 confirming revocation on the lease calls purges`() async throws {
    let world = try await seeded()
    let revoked = leaseBackend(keys: { _ in jsonResponse(401, errorBody("session_revoked")) })
    let awaited23 = await world.cache.refreshLease(for: C.alice, client: makeClient(revoked))
    expectEqual(awaited23, .purged(.sessionRevoked))
    try expectTrue(world.holds(C.alice) == (false, false))

    let expired = leaseBackend(keys: { _ in jsonResponse(401, errorBody("unauthenticated")) })
    let outcome = await world.cache.refreshLease(for: C.bob, client: makeClient(expired))
    guard case .failed(.unauthenticated) = outcome else { return failTest("\(outcome)") }
    try expectTrue(world.holds(C.bob) == (true, true))
  }
}

@Suite(.timeLimit(.minutes(1))) struct OfflineCacheRenewalTests {
  private func posts(_ transport: MockTransport) -> Int {
    transport.requests.filter { $0.method == .post && $0.url.path.hasSuffix("/leases") }.count
  }

  @Test func `renewal is due with no lease, and from half the lifetime on`() {
    let lease = StoredLease(token: "t", issuedAt: W.issued, expiresAt: W.expires)
    let half = W.issued.addingTimeInterval(W.expires.timeIntervalSince(W.issued) / 2)
    expectTrue(OfflineCache.needsRenewal(nil, now: W.issued))
    expectFalse(OfflineCache.needsRenewal(lease, now: half.addingTimeInterval(-1)))
    expectTrue(OfflineCache.needsRenewal(lease, now: half))
    expectTrue(OfflineCache.needsRenewal(lease, now: W.expires))
  }

  @Test func `a missing lease is requested, verified and stored with the key set`() async throws {
    let world = C()
    let transport = leaseBackend(lease: { _ in issuedResponse(W.token(W.payload())) }, keys: { _ in keysResponse([W.key()]) })
    let awaited24 = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(awaited24, .renewed(expiresAt: W.expires))
    let awaited25 = try await world.cache.load(C.alice)
    let contents = try unwrap(awaited25)
    expectEqual(contents.lease?.expiresAt, W.expires)
    expectEqual(contents.leaseKeys.map(\.keyID), [W.keyA])
    expectEqual(contents.leaseRenewal, .current(at: W.midway))
    expectEqual(contents.highWaterMark, W.midway)
    expectEqual(posts(transport), 1)
    // Nothing was prompted for: online use needs no unlock.
    expectEqual(world.unlocker.prompts, [])
  }

  @Test func `a lease not yet at half its lifetime is not renewed; past it, it is`() async {
    let world = C(now: W.midway)
    let transport = leaseBackend(lease: { _ in issuedResponse(W.token(W.payload())) }, keys: { _ in keysResponse([W.key()]) })
    _ = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    let awaited26 = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(awaited26, .current(expiresAt: W.expires))
    expectEqual(posts(transport), 1)

    world.clock.now = W.date("2030-01-05T00:00:00Z")
    _ = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(posts(transport), 2)
  }

  @Test func `signing unavailable is recorded and not asked again within the backoff`() async throws {
    let world = C()
    let transport = leaseBackend(lease: { _ in jsonResponse(503, errorBody("lease_signing_unavailable")) }, keys: { _ in keysResponse([W.key()]) })
    let awaited27 = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(awaited27, .signingUnavailable)
    let awaited28 = try await world.cache.load(C.alice)
    expectEqual(awaited28?.leaseRenewal, .signingUnavailable(at: W.midway))
    let awaited29 = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(awaited29, .deferred)
    world.clock.now = W.midway.addingTimeInterval(OfflineCache.renewalBackoff - 1)
    let awaited30 = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(awaited30, .deferred)
    expectEqual(posts(transport), 1)
    world.clock.now = W.midway.addingTimeInterval(OfflineCache.renewalBackoff)
    let awaited31 = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(awaited31, .signingUnavailable)
    expectEqual(posts(transport), 2)
  }

  @Test func `a Backend that does not offer leases is recorded, and its keys are not needed`() async throws {
    let world = C()
    let noKeys = leaseBackend(keys: { _ in jsonResponse(404, errorBody("not_found")) })
    let awaited32 = await world.cache.refreshLease(for: C.alice, client: makeClient(noKeys))
    expectEqual(awaited32, .notOffered)
    expectEqual(posts(noKeys), 0)

    let noLease = leaseBackend(lease: { _ in jsonResponse(404, errorBody("not_found")) }, keys: { _ in keysResponse([W.key()]) })
    let awaited33 = await world.cache.refreshLease(for: C.alice, client: makeClient(noLease))
    expectEqual(awaited33, .notOffered)
    let awaited34 = try await world.cache.load(C.alice)
    expectEqual(awaited34?.leaseRenewal, .notOffered(at: W.midway))
    let awaited35 = await world.cache.refreshLease(for: C.alice, client: makeClient(noLease))
    expectEqual(awaited35, .deferred)
    expectEqual(posts(noLease), 1)
  }

  @Test(arguments: [1.0, 30.0])
  func `a lease issued by a Backend whose clock is ahead of the device's is stored`(ahead: TimeInterval) async throws {
    let world = C(now: W.midway)
    let issuedAt = W.midway.addingTimeInterval(ahead)
    let transport = leaseBackend(lease: { _ in issuedResponse(W.token(W.payload(issuedAt: issuedAt))) },
                                 keys: { _ in keysResponse([W.key()]) })
    let outcome = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(outcome, .renewed(expiresAt: W.expires))
    let awaited = try await world.cache.load(C.alice)
    expectEqual(awaited?.lease?.issuedAt, issuedAt)
  }

  @Test func `a lease issued beyond the skew allowance ahead of the device is refused`() async throws {
    let world = C(now: W.midway)
    let issuedAt = W.midway.addingTimeInterval(LeaseVerifier.issuedAtSkew + 1)
    let transport = leaseBackend(lease: { _ in issuedResponse(W.token(W.payload(issuedAt: issuedAt))) },
                                 keys: { _ in keysResponse([W.key()]) })
    let outcome = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(outcome, .rejected(.notYetValid))
    let awaited = try await world.cache.load(C.alice)
    expectNil(awaited?.lease)
  }

  @Test func `a lease is checked at the time it arrived, not when the request went out`() async throws {
    // A slow request: the key set is read at the midway time, the lease is issued 80 s later
    // (beyond the allowance from the first reading) and arrives at 90 s.
    let world = C(now: W.midway)
    let clock = world.clock
    let issuedAt = W.midway.addingTimeInterval(80)
    let transport = leaseBackend(lease: { _ in
      clock.now = W.midway.addingTimeInterval(90)
      return issuedResponse(W.token(W.payload(issuedAt: issuedAt)))
    }, keys: { _ in keysResponse([W.key()]) })
    let outcome = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(outcome, .renewed(expiresAt: W.expires))
    let awaited = try await world.cache.load(C.alice)
    let contents = try unwrap(awaited)
    expectEqual(contents.lease?.issuedAt, issuedAt)
    // The mark moved to the arrival time.
    expectEqual(contents.highWaterMark, W.midway.addingTimeInterval(90))
  }

  @Test func `a mark moved while the lease request was out is kept, and a clock set back below it is refused`() async throws {
    let world = C(now: W.midway)
    let clock = world.clock
    let cache = world.cache
    let ahead = W.midway.addingTimeInterval(300)
    let transport = MockTransport { request in
      let path = request.url.path
      if path.hasSuffix("/session") { return jsonResponse(sessionData()) }
      if path.hasSuffix("/leases/keys") { return keysResponse([W.key()]) }
      if path.hasSuffix("/leases") {
        // Another call reads the clock set forward, then the clock goes back before the lease arrives.
        clock.now = ahead
        _ = try await cache.trustedClock(for: C.alice)
        clock.now = W.midway.addingTimeInterval(90)
        return issuedResponse(W.token(W.payload(issuedAt: W.midway.addingTimeInterval(80))))
      }
      return HTTPResponse(status: 500)
    }
    let outcome = await cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(outcome, .rejected(.clockRolledBack))
    let awaited = try await cache.load(C.alice)
    let contents = try unwrap(awaited)
    expectNil(contents.lease)
    expectEqual(contents.highWaterMark, ahead)
  }

  @Test func `an issued lease that does not verify is not stored`() async throws {
    let world = C()
    let transport = leaseBackend(lease: { _ in issuedResponse(W.token(W.payload(user: "usr_synthetic_bob"))) },
                                 keys: { _ in keysResponse([W.key()]) })
    let awaited36 = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(awaited36, .rejected(.wrongUser))
    let awaited37 = try await world.cache.load(C.alice)
    let contents = try unwrap(awaited37)
    expectNil(contents.lease)
    guard case .rejected = contents.leaseRenewal else { return failTest("\(contents.leaseRenewal)") }
  }

  @Test func `an expired held lease is dropped and renewed`() async throws {
    let world = C(now: W.midway)
    let transport = leaseBackend(lease: { _ in issuedResponse(W.token(W.payload())) }, keys: { _ in keysResponse([W.key()]) })
    _ = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    world.clock.now = W.expires
    // The Backend now issues a lease that is itself not valid at this time: nothing is kept.
    let outcome = await world.cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(outcome, .rejected(.expired))
    let awaited38 = try await world.cache.load(C.alice)
    expectNil(awaited38?.lease)
  }

  @Test func `a purge while the lease request is out is not undone`() async throws {
    let world = C()
    let cache = world.cache
    let transport = MockTransport { request in
      let path = request.url.path
      if path.hasSuffix("/session") { return jsonResponse(sessionData()) }
      if path.hasSuffix("/leases/keys") { return keysResponse([W.key()]) }
      if path.hasSuffix("/leases") {
        try await cache.purge(C.alice)
        return issuedResponse(W.token(W.payload()))
      }
      return HTTPResponse(status: 500)
    }
    let awaited39 = await cache.refreshLease(for: C.alice, client: makeClient(transport))
    expectEqual(awaited39, .renewed(expiresAt: W.expires))
    try expectTrue(world.holds(C.alice) == (false, false))
  }

  @Test func `a network failure changes nothing`() async throws {
    let world = C()
    try await world.cache.setDraft("Kept", conversationID: "conv_1", for: C.alice)
    let down = MockTransport { _ in throw ReaderAPIError.transport("offline") }
    let outcome = await world.cache.refreshLease(for: C.alice, client: makeClient(down))
    guard case .failed = outcome else { return failTest("\(outcome)") }
    try expectTrue(world.holds(C.alice) == (true, true))
  }
}

@Suite(.timeLimit(.minutes(1))) struct OfflineCacheUnlockTests {
  @Test func `reading for offline use asks for trusted unlock first`() async throws {
    let world = C(allowUnlock: true)
    try await world.cache.recordSnapshot(C.snapshot([C.message("m1", at: W.midway)]), as: C.alice)
    expectEqual(world.unlocker.prompts, [])
    let awaited40 = try await world.cache.readForOffline(C.alice, reason: "Synthetic reason")
    let contents = try unwrap(awaited40)
    expectEqual(contents.history.map(\.messageID), ["m1"])
    expectEqual(contents.conversations.map(\.title), ["Synthetic chat"])
    expectEqual(world.unlocker.prompts, ["Synthetic reason"])
  }

  @Test func `a refused unlock reads nothing`() async throws {
    let world = C(allowUnlock: false)
    try await world.cache.recordSnapshot(C.snapshot([C.message("m1", at: W.midway)]), as: C.alice)
    await #expect(throws: OfflineCacheError.unlockRefused) { try await world.cache.readForOffline(C.alice, reason: "r") }
    // The default unlocker refuses, so a cache built without one never reads offline.
    let unconfigured = OfflineCache(keys: world.keys, files: world.files, cipher: testCipher(), verifier: W.verifier)
    await #expect(throws: OfflineCacheError.unlockRefused) { try await unconfigured.readForOffline(C.alice, reason: "r") }
  }

  @Test func `offline reading applies retention at trusted time`() async throws {
    let world = C(now: W.midway)
    try await world.cache.recordSnapshot(C.snapshot([C.message("m1", at: W.midway)]), as: C.alice)
    world.clock.now = W.midway.addingTimeInterval(31 * 86400)
    let awaited41 = try await world.cache.readForOffline(C.alice, reason: "r")
    let contents = try unwrap(awaited41)
    expectEqual(contents.history.count, 0)
    expectEqual(contents.conversations.count, 0)
  }
}

private extension Result {
  var failure: Failure? {
    if case let .failure(failure) = self { return failure }
    return nil
  }
}
