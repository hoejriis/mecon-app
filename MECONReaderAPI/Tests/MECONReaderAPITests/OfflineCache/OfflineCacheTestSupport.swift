import Foundation
@testable import MECONReaderAPI

/// A stand-in for AES-GCM that runs on every platform: the sealed form is a SHA-256 tag over the
/// key, the associated data and the plaintext, then the plaintext. Only the same key and
/// associated data open it. It checks the cache's logic; `testCipher` uses the real AES-GCM
/// wherever CryptoKit exists, so on Apple platforms every test runs with the real cipher.
struct FakeOfflineCacheCipher: OfflineCacheCipher {
  func newKey() -> Data {
    Data((0..<32).map { _ in UInt8.random(in: 0...255) })
  }

  private func tag(_ plaintext: Data, key: Data, associatedData: Data) -> Data {
    Data(FakeCrypto.sha256(Array(key) + [0] + Array(associatedData) + [0] + Array(plaintext)))
  }

  func seal(_ plaintext: Data, key: Data, associatedData: Data) throws -> Data {
    guard key.count == 32 else { throw OfflineCacheError.badKey }
    return tag(plaintext, key: key, associatedData: associatedData) + plaintext
  }

  func open(_ sealed: Data, key: Data, associatedData: Data) throws -> Data {
    guard key.count == 32 else { throw OfflineCacheError.badKey }
    guard sealed.count >= 32 else { throw OfflineCacheError.unreadable }
    let plaintext = Data(sealed.dropFirst(32))
    guard Data(sealed.prefix(32)) == tag(plaintext, key: key, associatedData: associatedData) else { throw OfflineCacheError.unreadable }
    return plaintext
  }

  func digest(_ bytes: [UInt8]) -> [UInt8] {
    FakeCrypto.sha256(bytes)
  }
}

/// The real cipher where it exists.
func testCipher() -> any OfflineCacheCipher {
  #if canImport(CryptoKit)
    AESGCMOfflineCacheCipher()
  #else
    FakeOfflineCacheCipher()
  #endif
}

/// Unlocks or refuses as told, and records each prompt's reason.
final class ScriptedUnlocker: OfflineCacheUnlocker, Sendable {
  private let allow: Bool
  private let reasons = Lock<[String]>([])

  init(allow: Bool) {
    self.allow = allow
  }

  var prompts: [String] {
    reasons.with { $0 }
  }

  func unlock(reason: String) async -> Bool {
    reasons.with { $0.append(reason) }
    return allow
  }
}

/// A settable clock.
final class TestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ start: Date) {
    current = start
  }

  var now: Date {
    get {
      lock.lock(); defer { lock.unlock() }
      return current
    }
    set {
      lock.lock(); defer { lock.unlock() }
      current = newValue
    }
  }
}

/// One cache over in-memory stores, with the fake lease signature and a settable clock.
struct CacheWorld {
  static let alice = OfflineCacheScope.deployment("dep_synthetic_1", userID: LeaseWorld.alice)
  static let bob = OfflineCacheScope.deployment("dep_synthetic_1", userID: "usr_synthetic_bob")
  static let aliceElsewhere = OfflineCacheScope.host("reader.example.invalid", userID: LeaseWorld.alice)

  let keys = InMemoryOfflineCacheKeyStore()
  let files = InMemoryOfflineCacheFileStorage()
  let clock: TestClock
  let unlocker: ScriptedUnlocker
  let cache: OfflineCache

  init(now: Date = LeaseWorld.midway, limits: OfflineCacheLimits = .standard, allowUnlock: Bool = true,
       cipher: any OfflineCacheCipher = testCipher()) {
    let clock = TestClock(now)
    self.clock = clock
    unlocker = ScriptedUnlocker(allow: allowUnlock)
    cache = OfflineCache(keys: keys, files: files, cipher: cipher, unlocker: unlocker, verifier: LeaseWorld.verifier,
                         limits: limits, now: { clock.now })
  }

  /// Whether the scope's file or key is still held.
  func holds(_ scope: OfflineCacheScope) throws -> (file: Bool, key: Bool) {
    let name = cache.storageName(for: scope)
    return try (files.read(name: name) != nil, keys.read(name: name) != nil)
  }

  static func message(_ id: String, conversation: String = "conv_synthetic_1", at: Date, text: String = "Synthetic text") -> CachedMessage {
    CachedMessage(messageID: id, conversationID: conversation, identityID: LeaseWorld.identity, direction: .inbound,
                  senderLabel: "Peer", sourcePath: .backend, observedAt: at, text: text, attemptID: nil)
  }

  /// A snapshot of `scope`'s user holding the given messages in one conversation.
  static func snapshot(_ messages: [CachedMessage], user: String = LeaseWorld.alice, activity: Date = LeaseWorld.midway) throws -> ReadSnapshot {
    let decoder = JSONDecoder()
    let conversation = try decoder.decode(Conversation.self, from: jsonData([
      "id": "conv_synthetic_1", "identity_id": LeaseWorld.identity, "target": ["kind": "contact", "id": "contact_synthetic_1"],
      "title": "Synthetic chat", "unread_count": 0, "last_activity_at": LeaseWorld.stamp(activity),
    ] as [String: Any]))
    let decoded = try messages.map { m in
      try decoder.decode(Message.self, from: jsonData([
        "message_id": m.messageID, "conversation_id": m.conversationID, "identity_id": m.identityID as Any? ?? NSNull(),
        "direction": m.direction.rawValue, "sender_label": m.senderLabel as Any? ?? NSNull(), "source_path": m.sourcePath.rawValue,
        "observed_at": LeaseWorld.stamp(m.observedAt), "content": ["kind": "text", "text": m.text],
      ] as [String: Any]))
    }
    let sessionUser = try decoder.decode(Session.User.self, from: jsonData(["id": user, "display_name": "Synthetic user"]))
    return ReadSnapshot(
      scope: AccountScope(host: "reader.example.invalid", userID: user), user: sessionUser,
      capabilities: ReaderCapabilities(contractVersion: "1.0", states: [:]), devices: [], identities: [],
      conversations: [conversation], contacts: [], channels: [], messages: ["conv_synthetic_1": decoded],
      moreHistory: [], unservedLists: [], loadedAt: activity
    )
  }
}

/// Routes for the lease calls, as a Backend that holds a session for Alice.
func leaseBackend(lease: @escaping @Sendable (HTTPRequest) -> HTTPResponse = { _ in HTTPResponse(status: 500) },
                  keys: @escaping @Sendable (HTTPRequest) -> HTTPResponse) -> MockTransport {
  MockTransport { request in
    let path = request.url.path
    if path.hasSuffix("/session") { return jsonResponse(sessionData()) }
    if path.hasSuffix("/leases/keys") { return keys(request) }
    if path.hasSuffix("/leases") { return lease(request) }
    return HTTPResponse(status: 500)
  }
}

func keysResponse(_ keys: [LeaseKey]) -> HTTPResponse {
  let encoded = (try? JSONEncoder().encode(LeaseKeyList(keys: keys, asOf: Timestamp(LeaseWorld.midway)))) ?? Data()
  return jsonResponse(encoded)
}

func issuedResponse(_ token: String, expires: Date = LeaseWorld.expires) -> HTTPResponse {
  jsonResponse(jsonData(["lease": token, "expires_at": LeaseWorld.stamp(expires)]))
}
