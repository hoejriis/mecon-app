import Foundation
@testable import MECONReaderAPI
import Testing

// Offline mode (Issue 51, slice 3): detecting it, the gate for sends and receives through a
// directly connected Companion, recorded attempts that are never sent again, drafts across a
// restart, and purge winning while offline. Synthetic data and the fake lease signature only.

private typealias W = LeaseWorld
private typealias C = CacheWorld

/// A Companion key whose hex starts with the identity's prefix, and one that does not.
private enum Keys {
  static let prefix = "a1b2c3d4"
  static let companion = Data([0xA1, 0xB2, 0xC3, 0xD4] + [UInt8](repeating: 0x11, count: 28))
  static let other = Data([0xA1, 0xB2, 0xC3, 0xFF] + [UInt8](repeating: 0x22, count: 28))
}

private enum O {
  static let contactChat = CachedConversation(id: "conv_contact", identityID: W.identity, targetKind: .contact,
                                              targetID: "contact_synthetic_1", title: "Synthetic peer",
                                              lastActivityAt: W.midway)
  static let channelChat = CachedConversation(id: "conv_channel", identityID: W.identity, targetKind: .channel,
                                              targetID: W.channel, title: "Synthetic channel", lastActivityAt: W.midway)
  static let otherChannelChat = CachedConversation(id: "conv_other_channel", identityID: W.identity, targetKind: .channel,
                                                   targetID: "chn_synthetic_other", title: "Other channel",
                                                   lastActivityAt: W.midway)

  static func identity(prefix: String = Keys.prefix, device: String? = W.device, direct: Bool = true) -> CachedIdentity {
    CachedIdentity(id: W.identity, displayName: "Synthetic identity", publicKeyPrefix: prefix, deviceID: device,
                   directPermitted: direct)
  }

  /// Seeds the scope with conversations, the identity and (unless `token` is nil) a lease.
  static func seed(_ world: C, _ scope: OfflineCacheScope = C.alice, token: String? = W.token(W.payload()),
                   identity: CachedIdentity = identity(), history: [CachedMessage] = []) async throws {
    try await world.cache.mutate(scope) { contents in
      contents.conversations = [contactChat, channelChat, otherChannelChat]
      contents.identities = [identity]
      contents.history = history
      if let token {
        contents.lease = StoredLease(token: token, issuedAt: W.issued, expiresAt: W.expires)
        contents.leaseKeys = [W.key()]
      }
    }
  }

  /// Seeds and unlocks the scope for offline use.
  static func unlocked(_ world: C, _ scope: OfflineCacheScope = C.alice, token: String? = W.token(W.payload()),
                       identity: CachedIdentity = identity(), history: [CachedMessage] = []) async throws {
    try await seed(world, scope, token: token, identity: identity, history: history)
    _ = try await world.cache.readForOffline(scope, reason: "Synthetic reason")
  }
}

/// Counts transmissions; answers as told.
private final class Radio: Sendable {
  private let calls = Lock<[String]>([])
  let outcome: OfflineTransmitOutcome

  init(_ outcome: OfflineTransmitOutcome = .sent) {
    self.outcome = outcome
  }

  var sent: [String] {
    calls.with { $0 }
  }

  func transmit(_ text: String) async -> OfflineTransmitOutcome {
    calls.with { $0.append(text) }
    return outcome
  }
}

@Suite(.timeLimit(.minutes(1))) struct OfflineDetectorTests {
  private func offline(_ sync: SyncStatus?, session: Bool = false, discovery: Bool = false, backend: Bool = true) -> Bool {
    OfflineDetector.isOffline(BackendReachability(hasBackend: backend, sessionUnreachable: session, sync: sync,
                                                  discoveryWithoutEndpoint: discovery))
  }

  @Test func `standalone MeshCore use is never offline, whatever else is seen`() {
    expectFalse(offline(nil, session: true, discovery: true, backend: false))
    expectFalse(offline(.reconnecting(attempt: 9, lastSyncedAt: nil), backend: false))
    expectFalse(offline(.ended(.failed(.transport("down"))), backend: false))
  }

  @Test func `a running sync is online; repeated failed reconnects are offline`() {
    expectFalse(offline(.live(since: W.midway)))
    expectFalse(offline(.connecting))
    expectFalse(offline(.reloading))
    expectFalse(offline(.reconnecting(attempt: 1, lastSyncedAt: W.midway)))
    expectTrue(offline(.reconnecting(attempt: 2, lastSyncedAt: W.midway)))
    expectTrue(offline(.reconnecting(attempt: 5, lastSyncedAt: nil)))
    // While a sync runs, the session read answered: its old failure does not count.
    expectFalse(offline(.live(since: W.midway), session: true, discovery: true))
  }

  @Test func `a sync that stopped unreachable is offline; one the Backend ended is not`() {
    expectTrue(offline(.ended(.failed(.transport("down")))))
    expectTrue(offline(.ended(.failed(.timeout))))
    expectTrue(offline(.ended(.failed(.server(status: 503, nil)))))
    expectFalse(offline(.ended(.failed(.forbidden(nil)))))
    expectFalse(offline(.ended(.failed(.decoding("bad")))))
    expectFalse(offline(.ended(.signedOut)))
    expectFalse(offline(.ended(.revoked)))
    expectFalse(offline(.ended(.accountChanged)))
  }

  @Test func `with no sync, an unanswered session read or no discovered endpoint is offline`() {
    expectTrue(offline(nil, session: true))
    expectTrue(offline(nil, discovery: true))
    expectFalse(offline(nil))
  }

  @Test func `the session read records whether the endpoint answered`() async {
    let status = Lock(503)
    let transport = MockTransport { request in
      let code = status.with { $0 }
      guard request.url.path.hasSuffix("/session"), code == 200 else { return jsonResponse(code, errorBody("synthetic")) }
      return jsonResponse(sessionData())
    }
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: baseURL),
      cookieStores: { _ in InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic")) },
      makeClient: { _, _ in makeClient(transport) }
    )
    await account.restore()
    let unreachable = await account.sessionUnreachable
    expectTrue(unreachable)
    status.with { $0 = 401 }
    await account.refreshSession()
    let refused = await account.sessionUnreachable
    expectFalse(refused, "a 401 is an answer")
    status.with { $0 = 503 }
    await account.refreshSession()
    let again = await account.sessionUnreachable
    expectTrue(again)
    status.with { $0 = 200 }
    await account.refreshSession()
    let answered = await account.sessionUnreachable
    expectFalse(answered)
  }
}

@Suite(.timeLimit(.minutes(1))) struct OfflineGateTests {
  private func decide(_ world: C, _ conversation: String = O.contactChat.id, _ operation: OfflineOperation = .send,
                      companion: Data? = Keys.companion, scope: OfflineCacheScope = C.alice) async throws -> OfflineDecision {
    try await world.cache.decideOffline(operation, conversationID: conversation, companionPublicKey: companion, for: scope)
  }

  @Test func `a valid lease and the identity's own Companion permit sending, direct and channel`() async throws {
    let world = C()
    try await O.unlocked(world)
    let direct = try await decide(world)
    expectEqual(direct, .permitted(LeaseAction(operation: .sendDirect, identityID: W.identity, deviceID: W.device)))
    let channel = try await decide(world, O.channelChat.id)
    expectEqual(channel, .permitted(LeaseAction(operation: .sendChannel, identityID: W.identity, deviceID: W.device,
                                                channelID: W.channel)))
    let receive = try await decide(world, O.channelChat.id, .receive)
    expectEqual(receive, .permitted(LeaseAction(operation: .receive, identityID: W.identity, deviceID: W.device,
                                                channelID: W.channel)))
  }

  @Test func `an expired lease blocks sending and receiving`() async throws {
    let world = C()
    try await O.unlocked(world)
    world.clock.now = W.expires
    let send = try await decide(world)
    expectEqual(send, .blocked(.lease(.invalidLease(.expired))))
    let receive = try await decide(world, O.contactChat.id, .receive)
    expectEqual(receive, .blocked(.lease(.invalidLease(.expired))))
    // One second before expiry it still sends.
    let fresh = C(now: W.expires.addingTimeInterval(-1))
    try await O.unlocked(fresh)
    let lastSecond = try await decide(fresh)
    expectTrue(lastSecond.isPermitted)
  }

  @Test func `a clock set back behind the trusted mark blocks, and stays blocked until it catches up`() async throws {
    let world = C()
    try await O.unlocked(world)
    world.clock.now = W.midway.addingTimeInterval(3600)
    let later = try await decide(world)
    expectTrue(later.isPermitted)
    world.clock.now = W.midway
    let rolledBack = try await decide(world)
    expectEqual(rolledBack, .blocked(.lease(.invalidLease(.clockRolledBack))))
    // The mark did not move back with the clock.
    let stored = try await world.cache.load(C.alice)
    expectEqual(stored?.highWaterMark, W.midway.addingTimeInterval(3600))
    world.clock.now = W.midway.addingTimeInterval(3600)
    let caughtUp = try await decide(world)
    expectTrue(caughtUp.isPermitted)
  }

  @Test func `no lease, or a lease that does not cover the action, blocks`() async throws {
    let none = C()
    try await O.unlocked(none, token: nil)
    let noLease = try await decide(none)
    expectEqual(noLease, .blocked(.noLease))

    let otherDevice = C()
    try await O.unlocked(otherDevice, token: W.token(W.payload(devices: ["dev_synthetic_other"])))
    let device = try await decide(otherDevice)
    expectEqual(device, .blocked(.lease(.deviceNotCovered)))

    let world = C()
    try await O.unlocked(world)
    let channel = try await decide(world, O.otherChannelChat.id)
    expectEqual(channel, .blocked(.lease(.channelNotCovered)))

    let receiveOnly = C()
    try await O.unlocked(receiveOnly, token: W.token(W.payload(operations: ["receive"])))
    let send = try await decide(receiveOnly)
    expectEqual(send, .blocked(.lease(.operationNotGranted)))
    let receive = try await decide(receiveOnly, O.contactChat.id, .receive)
    expectTrue(receive.isPermitted)

    let anotherUser = C()
    try await O.unlocked(anotherUser, token: W.token(W.payload(user: "usr_synthetic_bob")))
    let wrongUser = try await decide(anotherUser)
    expectEqual(wrongUser, .blocked(.lease(.invalidLease(.wrongUser))))
  }

  @Test func `only a connected Companion holding the identity may send`() async throws {
    let world = C()
    try await O.unlocked(world)
    let none = try await decide(world, companion: nil)
    expectEqual(none, .blocked(.noCompanion))
    let other = try await decide(world, companion: Keys.other)
    expectEqual(other, .blocked(.companionNotIdentity))

    let short = C()
    try await O.unlocked(short, identity: O.identity(prefix: "a1b2c"))
    let tooShort = try await decide(short)
    expectEqual(tooShort, .blocked(.identityKeyTooShort))
    let six = C()
    try await O.unlocked(six, identity: O.identity(prefix: "A1B2C3"))
    let sixDigits = try await decide(six)
    expectTrue(sixDigits.isPermitted, "six digits, any case, suffice")
  }

  @Test func `an identity with no device, no direct path or not cached blocks`() async throws {
    let noDevice = C()
    try await O.unlocked(noDevice, identity: O.identity(device: nil))
    let a = try await decide(noDevice)
    expectEqual(a, .blocked(.identityWithoutDevice))
    let noDirect = C()
    try await O.unlocked(noDirect, identity: O.identity(direct: false))
    let b = try await decide(noDirect)
    expectEqual(b, .blocked(.directNotPermitted))
    let world = C()
    try await O.unlocked(world)
    let c = try await decide(world, "conv_unknown")
    expectEqual(c, .blocked(.conversationUnknown))
    try await world.cache.mutate(C.alice) { $0.identities = nil }
    let d = try await decide(world)
    expectEqual(d, .blocked(.identityUnknown))
  }

  @Test func `nothing is decided before unlock, after a refused unlock, or after locking`() async throws {
    let world = C()
    try await O.seed(world)
    let before = try await decide(world)
    expectEqual(before, .blocked(.locked))

    let refusing = C(allowUnlock: false)
    try await O.seed(refusing)
    await #expect(throws: OfflineCacheError.unlockRefused) {
      try await refusing.cache.readForOffline(C.alice, reason: "Synthetic reason")
    }
    let refused = try await decide(refusing)
    expectEqual(refused, .blocked(.locked))

    _ = try await world.cache.readForOffline(C.alice, reason: "Synthetic reason")
    let unlocked = try await decide(world)
    expectTrue(unlocked.isPermitted)
    await world.cache.lockOffline()
    let locked = try await decide(world)
    expectEqual(locked, .blocked(.locked))
  }

  @Test func `one account's unlock and lease never serve another's`() async throws {
    let world = C()
    try await O.unlocked(world, C.alice)
    try await O.seed(world, C.bob, token: nil)
    let bob = try await decide(world, scope: C.bob)
    expectEqual(bob, .blocked(.locked))
    _ = try await world.cache.readForOffline(C.bob, reason: "Synthetic reason")
    let bobUnlocked = try await decide(world, scope: C.bob)
    expectEqual(bobUnlocked, .blocked(.noLease), "Alice's lease is not Bob's")
    let elsewhere = try await decide(world, scope: C.aliceElsewhere)
    expectEqual(elsewhere, .blocked(.locked))
  }
}

@Suite(.timeLimit(.minutes(1))) struct OfflineSendTests {
  private func send(_ world: C, _ radio: Radio, id: String = "att_synthetic_1", text: String = "Synthetic text",
                    companion: Data? = Keys.companion) async throws -> OfflineSendResult {
    try await world.cache.sendOffline(text: text, conversationID: O.contactChat.id, attemptID: id,
                                      companionPublicKey: companion, for: C.alice, transmit: radio.transmit)
  }

  private func attempts(_ world: C) async throws -> [CachedAttempt] {
    try await world.cache.load(C.alice)?.attempts ?? []
  }

  @Test func `a permitted send transmits once, recorded before and after`() async throws {
    let world = C()
    try await O.unlocked(world)
    let cache = world.cache
    let seen = Lock<[String]>([])
    let result = try await cache.sendOffline(
      text: "Synthetic text", conversationID: O.contactChat.id, attemptID: "att_synthetic_1",
      companionPublicKey: Keys.companion, for: C.alice
    ) { text in
      // Recorded as sending before the Companion is asked.
      let stored = try? await cache.load(C.alice)?.attempts.map(\.state)
      seen.with { $0 = stored ?? [] }
      _ = text
      return .sent
    }
    expectEqual(result, .attempted(.sent))
    expectEqual(seen.with { $0 }, ["sending"])
    let recorded = try await attempts(world)
    expectEqual(recorded.map(\.state), ["sent"])
    expectEqual(recorded.map(\.text), ["Synthetic text"])
  }

  @Test func `an uncertain send is recorded and never transmitted again`() async throws {
    let world = C()
    try await O.unlocked(world)
    let radio = Radio(.notConfirmed)
    let first = try await send(world, radio)
    expectEqual(first, .attempted(.notConfirmed))
    let again = try await send(world, radio)
    expectEqual(again, .alreadyAttempted)
    expectEqual(radio.sent.count, 1)
    let recorded = try await attempts(world)
    expectEqual(recorded.map(\.state), ["not_confirmed"])
    // After a restart the attempt is still there, still uncertain, and still not sent again.
    let restarted = OfflineCache(keys: world.keys, files: world.files, cipher: testCipher(), unlocker: world.unlocker,
                                 verifier: W.verifier, now: { W.midway })
    _ = try await restarted.readForOffline(C.alice, reason: "Synthetic reason")
    let replay = try await restarted.sendOffline(text: "Synthetic text", conversationID: O.contactChat.id,
                                                 attemptID: "att_synthetic_1", companionPublicKey: Keys.companion,
                                                 for: C.alice, transmit: radio.transmit)
    expectEqual(replay, .alreadyAttempted)
    expectEqual(radio.sent.count, 1)
  }

  @Test func `a send cut off mid-way shows as not confirmed, never as sending`() {
    expectEqual(OfflineAttemptState.shown("sending", inFlight: false), .notConfirmed)
    expectEqual(OfflineAttemptState.shown("sending", inFlight: true), .sending)
    expectEqual(OfflineAttemptState.shown("sent", inFlight: false), .sent)
    expectEqual(OfflineAttemptState.shown("failed", inFlight: false), .failed)
    expectEqual(OfflineAttemptState.shown("not_confirmed", inFlight: true), .notConfirmed)
    expectEqual(OfflineAttemptState.shown("something_new", inFlight: false), .notConfirmed)
  }

  @Test func `a blocked send transmits nothing and records nothing`() async throws {
    let world = C()
    try await O.unlocked(world)
    let radio = Radio()
    let other = try await send(world, radio, companion: Keys.other)
    expectEqual(other, .blocked(.companionNotIdentity))
    world.clock.now = W.expires
    let expired = try await send(world, radio)
    expectEqual(expired, .blocked(.lease(.invalidLease(.expired))))
    expectEqual(radio.sent, [])
    let recorded = try await attempts(world)
    expectEqual(recorded, [])
  }

  @Test func `after expiry the unlocked cache is read-only: history reads, nothing sends`() async throws {
    let world = C()
    try await O.unlocked(world, history: [C.message("m1", at: W.midway)])
    world.clock.now = W.expires.addingTimeInterval(3600)
    let read = try await world.cache.readForOffline(C.alice, reason: "Synthetic reason")
    expectEqual(read?.history.map(\.messageID), ["m1"])
    let radio = Radio()
    let result = try await send(world, radio)
    expectEqual(result, .blocked(.lease(.invalidLease(.expired))))
    expectEqual(radio.sent, [])
  }

  @Test func `a purge while the Companion sends writes nothing back`() async throws {
    let world = C()
    try await O.unlocked(world)
    let cache = world.cache
    let result = try await cache.sendOffline(text: "Synthetic text", conversationID: O.contactChat.id,
                                             attemptID: "att_synthetic_1", companionPublicKey: Keys.companion,
                                             for: C.alice) { _ in
      try? await cache.purge(C.alice)
      return .sent
    }
    expectEqual(result, .attempted(.sent))
    try expectTrue(world.holds(C.alice) == (false, false))
  }

  @Test func `attempts are bounded, newest kept, their text cut to the draft bound`() async throws {
    let world = C(limits: OfflineCacheLimits(draftBytes: 4, attempts: 2))
    try await O.unlocked(world)
    for index in 0..<3 {
      world.clock.now = W.midway.addingTimeInterval(Double(index))
      _ = try await send(world, Radio(), id: "att_\(index)", text: "Synthetic \(index)")
    }
    let recorded = try await attempts(world)
    expectEqual(recorded.map(\.clientAttemptID), ["att_2", "att_1"])
    expectEqual(recorded.map(\.text), ["Synt", "Synt"])
  }
}

@Suite(.timeLimit(.minutes(1))) struct OfflineAccountTests {
  @Test func `activation remembers the account; another user replaces it; purge forgets it`() async throws {
    let world = C()
    try await world.cache.activate(C.alice)
    let alice = try await world.cache.rememberedAccount(namespace: C.alice.namespace)
    expectEqual(alice, C.alice)
    let marker = world.cache.accountMarkerName(C.alice.namespace)
    expectTrue(OfflineCacheNaming.isValid(marker))
    expectFalse(marker == world.cache.storageName(for: C.alice))
    // Activating the same account again keeps it remembered.
    try await world.cache.activate(C.alice)
    let still = try await world.cache.rememberedAccount(namespace: C.alice.namespace)
    expectEqual(still, C.alice)
    let elsewhere = try await world.cache.rememberedAccount(namespace: C.aliceElsewhere.namespace)
    expectNil(elsewhere)

    try await world.cache.activate(C.bob)
    let bob = try await world.cache.rememberedAccount(namespace: C.alice.namespace)
    expectEqual(bob, C.bob)
    // Purging another scope leaves Bob remembered; purging Bob forgets him.
    try await world.cache.purge(C.alice)
    let afterAlice = try await world.cache.rememberedAccount(namespace: C.alice.namespace)
    expectEqual(afterAlice, C.bob)
    try await world.cache.purge(C.bob)
    let afterBob = try await world.cache.rememberedAccount(namespace: C.alice.namespace)
    expectNil(afterBob)
  }

  @Test func `leaving the namespace or another user signing in ends an earlier unlock`() async throws {
    let world = C()
    try await O.unlocked(world)
    try await world.cache.purgeNamespace(C.alice.namespace)
    try await world.cache.setDraft("Synthetic draft", conversationID: "conv_1", for: C.alice)
    let afterLeaving = try await world.cache.unlockedContents(C.alice)
    expectNil(afterLeaving)

    let changed = C()
    try await O.unlocked(changed)
    try await changed.cache.activate(C.bob)
    try await changed.cache.setDraft("Synthetic draft", conversationID: "conv_1", for: C.alice)
    let afterChange = try await changed.cache.unlockedContents(C.alice)
    expectNil(afterChange)
  }

  @Test func `a remembered account naming another namespace is not used`() async throws {
    let world = C()
    try world.keys.write(JSONEncoder().encode(C.aliceElsewhere), name: world.cache.accountMarkerName(C.alice.namespace))
    let remembered = try await world.cache.rememberedAccount(namespace: C.alice.namespace)
    expectNil(remembered)
  }

  @Test func `signing out forgets the account and every store of the namespace`() async throws {
    let world = C()
    try await world.cache.activate(C.alice)
    try await world.cache.setDraft("Synthetic draft", conversationID: "conv_1", for: C.alice)
    try await world.cache.purgeNamespace(C.alice.namespace)
    let remembered = try await world.cache.rememberedAccount(namespace: C.alice.namespace)
    expectNil(remembered)
    try expectEqual(world.keys.names(), [])
    try expectEqual(world.files.names(), [])
  }

  @Test func `revocation while offline: purge still wins over an unlocked cache`() async throws {
    let world = C()
    try await world.cache.activate(C.alice)
    try await O.unlocked(world, history: [C.message("m1", at: W.midway)])
    let before = try await world.cache.decideOffline(.send, conversationID: O.contactChat.id,
                                                     companionPublicKey: Keys.companion, for: C.alice)
    expectTrue(before.isPermitted)
    let revoked = ReaderAPIError.unauthenticated(APIErrorBody(code: "session_revoked", message: "s", requestID: "r", retryable: false))
    let purged = await world.cache.handle(revoked, for: C.alice)
    expectTrue(purged)
    let after = try await world.cache.decideOffline(.send, conversationID: O.contactChat.id,
                                                    companionPublicKey: Keys.companion, for: C.alice)
    expectEqual(after, .blocked(.locked))
    let unlocked = await world.cache.isUnlocked(C.alice)
    expectFalse(unlocked)
    let read = try await world.cache.readForOffline(C.alice, reason: "Synthetic reason")
    expectNil(read)
    let remembered = try await world.cache.rememberedAccount(namespace: C.alice.namespace)
    expectNil(remembered)
    // A store written again afterwards (a draft) is not unlocked by the earlier unlock.
    try await world.cache.setDraft("Synthetic draft", conversationID: O.contactChat.id, for: C.alice)
    let rewritten = try await world.cache.unlockedContents(C.alice)
    expectNil(rewritten)
    let radio = Radio()
    let send = try await world.cache.sendOffline(text: "x", conversationID: O.contactChat.id, attemptID: "att_x",
                                                 companionPublicKey: Keys.companion, for: C.alice,
                                                 transmit: radio.transmit)
    expectEqual(send, .blocked(.locked))
    expectEqual(radio.sent, [])
  }

  @Test func `drafts survive a restart, bounded, and need no unlock online`() async throws {
    let world = C(limits: OfflineCacheLimits(drafts: 2, draftBytes: 8))
    for (index, conversation) in ["conv_1", "conv_2", "conv_3"].enumerated() {
      world.clock.now = W.midway.addingTimeInterval(Double(index))
      try await world.cache.setDraft("Draft text \(index)", conversationID: conversation, for: C.alice)
    }
    let restarted = OfflineCache(keys: world.keys, files: world.files, cipher: testCipher(), verifier: W.verifier,
                                 limits: OfflineCacheLimits(drafts: 2, draftBytes: 8), now: { W.midway })
    let drafts = try await restarted.drafts(for: C.alice)
    expectEqual(drafts.map(\.conversationID), ["conv_3", "conv_2"])
    expectEqual(drafts.map(\.text), ["Draft te", "Draft te"])
    let bob = try await restarted.drafts(for: C.bob)
    expectEqual(bob, [])
  }

  @Test func `offline reads apply retention and the storage bound at trusted time`() async throws {
    let old = C.message("m_old", at: W.midway.addingTimeInterval(-31 * 86400))
    let kept = C.message("m_kept", at: W.midway.addingTimeInterval(-29 * 86400), text: String(repeating: "a", count: 100))
    let newest = C.message("m_new", at: W.midway, text: String(repeating: "b", count: 100))
    let world = C(limits: OfflineCacheLimits(historyBytes: kept.storageBytes + newest.storageBytes))
    try await world.cache.mutate(C.alice) { $0.highWaterMark = W.midway }
    // Stored as they were before the bounds applied: the offline read applies them.
    let name = world.cache.storageName(for: C.alice)
    let loaded = try await world.cache.load(C.alice)
    var contents = try unwrap(loaded)
    contents.history = [old, kept, newest]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let key = try unwrap(world.keys.read(name: name))
    try world.files.write(testCipher().seal(encoder.encode(contents), key: key, associatedData: C.alice.associatedData),
                          name: name)
    // A clock set back does not bring the old message back.
    world.clock.now = W.midway.addingTimeInterval(-40 * 86400)
    let read = try await world.cache.readForOffline(C.alice, reason: "Synthetic reason")
    expectEqual(read?.history.map(\.messageID), ["m_kept", "m_new"])
    // Over the storage bound, the oldest goes first.
    let tight = OfflineCache(keys: world.keys, files: world.files, cipher: testCipher(), unlocker: world.unlocker,
                             verifier: W.verifier, limits: OfflineCacheLimits(historyBytes: newest.storageBytes),
                             now: { W.midway })
    let bounded = try await tight.readForOffline(C.alice, reason: "Synthetic reason")
    expectEqual(bounded?.history.map(\.messageID), ["m_new"])
  }

  @Test func `a snapshot keeps the identities, contacts and channels an offline send needs`() async throws {
    let world = C()
    let decoder = JSONDecoder()
    var snapshot = try C.snapshot([C.message("m1", at: W.midway)])
    snapshot.identities = try [decoder.decode(Identity.self, from: jsonData([
      "id": W.identity, "display_name": "Synthetic identity", "public_key_prefix": Keys.prefix,
      "device_id": W.device, "can_send": true, "paths": ["backend": "available", "direct": "not_permitted"],
    ] as [String: Any]))]
    snapshot.contacts = try [decoder.decode(Contact.self, from: jsonData([
      "id": "contact_synthetic_1", "display_name": "Peer", "public_key_prefix": "0a0b0c0d", "last_heard_at": NSNull(),
    ] as [String: Any]))]
    snapshot.channels = try [decoder.decode(Channel.self, from: jsonData([
      "id": W.channel, "name": "Synthetic", "visibility": "private", "hash": "5e",
    ] as [String: Any]))]
    try await world.cache.recordSnapshot(snapshot, as: C.alice)
    let stored = try await world.cache.load(C.alice)
    expectEqual(stored?.identities, [CachedIdentity(id: W.identity, displayName: "Synthetic identity", publicKeyPrefix: Keys.prefix,
                                                    deviceID: W.device, directPermitted: false)])
    expectEqual(stored?.contacts, [CachedContact(id: "contact_synthetic_1", publicKeyPrefix: "0a0b0c0d")])
    expectEqual(stored?.channels, [CachedChannel(id: W.channel, name: "Synthetic", hash: "5e")])
  }

  @Test func `a store written before these fields opens, with none of them`() throws {
    let json = #"{"attempts":[{"clientAttemptID":"a","conversationID":"c","createdAt":0,"state":"sent"}],"conversations":[],"drafts":[],"format":1,"history":[],"leaseKeys":[],"leaseRenewal":{"none":{}},"namespace":"deployment:d","userID":"u"}"#
    let contents = try JSONDecoder().decode(OfflineCacheContents.self, from: Data(json.utf8))
    expectNil(contents.identities)
    expectNil(contents.contacts)
    expectEqual(contents.attempts.first?.text, nil)
  }
}

@Suite(.timeLimit(.minutes(1))) struct OfflineMappingTests {
  private let contacts = [CachedContact(id: "contact_synthetic_1", publicKeyPrefix: "0A0B0C")]
  private let channels = [CachedChannel(id: W.channel, name: "Synthetic", hash: "5e")]
  private let deviceKey = Data([0x0A, 0x0B, 0x0C, 0x0D] + [UInt8](repeating: 0, count: 28))

  @Test func `a kept conversation maps onto the device's tables by the same rules`() {
    let contact = LocalMapping.map(O.contactChat, contacts: contacts, channels: channels, deviceContactKeys: [deviceKey],
                                   deviceChannels: [])
    expectEqual(contact, .mapped(.contact(publicKey: deviceKey)))
    let channel = LocalMapping.map(O.channelChat, contacts: contacts, channels: channels, deviceContactKeys: [],
                                   deviceChannels: [DeviceChannelSlot(slot: 3, name: " Synthetic ", hash: 0x5E)])
    expectEqual(channel, .mapped(.channel(slot: 3)))
    let renamed = LocalMapping.map(O.channelChat, contacts: contacts, channels: channels, deviceContactKeys: [],
                                   deviceChannels: [DeviceChannelSlot(slot: 3, name: "Other", hash: 0x5E)])
    expectEqual(renamed, .refused(.channelNameMismatch))
    let unknown = LocalMapping.map(O.otherChannelChat, contacts: contacts, channels: channels, deviceContactKeys: [],
                                   deviceChannels: [])
    expectEqual(unknown, .refused(.targetUnknown))
    let missing = LocalMapping.map(O.contactChat, contacts: contacts, channels: channels, deviceContactKeys: [],
                                   deviceChannels: [])
    expectEqual(missing, .refused(.contactNotOnDevice))
  }

  @Test func `contents are read again without a prompt only while unlocked`() async throws {
    let world = C()
    try await O.seed(world)
    let locked = try await world.cache.unlockedContents(C.alice)
    expectNil(locked)
    _ = try await world.cache.readForOffline(C.alice, reason: "Synthetic reason")
    expectEqual(world.unlocker.prompts.count, 1)
    let unlocked = try await world.cache.unlockedContents(C.alice)
    expectEqual(unlocked?.conversations.count, 3)
    expectEqual(world.unlocker.prompts.count, 1)
    await world.cache.lockOffline()
    let relocked = try await world.cache.unlockedContents(C.alice)
    expectNil(relocked)
  }
}
