import Foundation

// Where the native coverage credential lives on the device: one item per account (user and Deployment or host), in
// the Keychain on Apple platforms, readable after the first unlock, this device only and never synchronised. The value
// never appears in a log, a description or an error.

/// The credential an install holds: which source and credential it is (to revoke it) and its value (to upload).
public struct StoredCoverageCredential: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var sourceID: String
  public var credentialID: String
  private var secret: String

  public init(sourceID: String, credentialID: String, value: String) {
    self.sourceID = sourceID
    self.credentialID = credentialID
    secret = value
  }

  /// The bearer value, for the upload transport only.
  public func reveal() -> String {
    secret
  }

  public var description: String {
    "StoredCoverageCredential(source: \(sourceID), credential: \(credentialID), value withheld)"
  }

  public var debugDescription: String {
    description
  }

  public var customMirror: Mirror {
    Mirror(self, children: ["sourceID": sourceID, "credentialID": credentialID])
  }

  enum CodingKeys: String, CodingKey {
    case sourceID = "source_id"
    case credentialID = "credential_id"
    case secret = "value"
  }
}

public enum CoverageCredentialStoreError: Error, Equatable, Sendable {
  /// The secure store refused an operation; the status carries no secret.
  case storeFailed(operation: String, status: Int)
}

/// One account's credential slot. Implementations are bound to their account when made.
public protocol CoverageCredentialStore: Sendable {
  /// Nil when nothing is stored, or what is stored is not a credential.
  func load() throws -> StoredCoverageCredential?
  /// Replaces what is stored.
  func save(_ credential: StoredCoverageCredential) throws
  /// Forgets it. Deleting nothing is not an error.
  func delete() throws
}

/// The names a credential's Keychain item goes by.
enum CoverageCredentialNaming {
  /// One account name per scope: a digest, so no user id or host appears in the Keychain, and two accounts never share one.
  static func account(for scope: OfflineCacheScope, digest: ([UInt8]) -> [UInt8]) -> String {
    "coverage-credential-" + OfflineCacheNaming.name(for: scope, digest: digest)
  }
}

/// A credential slot over one secret item, bound to one scope. The item decides where it lives.
public struct CoverageItemCredentialStore<Item: CoverageSecretItem>: CoverageCredentialStore {
  private let item: Item

  public init(item: Item) {
    self.item = item
  }

  public func load() throws -> StoredCoverageCredential? {
    guard let data = try item.read() else { return nil }
    return try? JSONDecoder().decode(StoredCoverageCredential.self, from: data)
  }

  public func save(_ credential: StoredCoverageCredential) throws {
    let data = try JSONEncoder().encode(credential)
    // Remove, then add: an update would keep an older item's accessibility.
    try item.remove()
    guard try item.addIfAbsent(data) else { throw CoverageCredentialStoreError.storeFailed(operation: "write", status: 0) }
  }

  public func delete() throws {
    try item.remove()
  }
}

/// For tests and previews: slots are kept by scope on a shelf, so two stores on one shelf see each other only when their
/// scopes are equal.
public final class InMemoryCoverageCredentialShelf: @unchecked Sendable {
  private let lock = NSLock()
  private var slots: [OfflineCacheScope: StoredCoverageCredential] = [:]

  public init() {}

  func load(_ scope: OfflineCacheScope) -> StoredCoverageCredential? {
    lock.lock(); defer { lock.unlock() }
    return slots[scope]
  }

  func save(_ credential: StoredCoverageCredential, _ scope: OfflineCacheScope) {
    lock.lock(); defer { lock.unlock() }
    slots[scope] = credential
  }

  func delete(_ scope: OfflineCacheScope) {
    lock.lock(); defer { lock.unlock() }
    slots[scope] = nil
  }
}

public struct InMemoryCoverageCredentialStore: CoverageCredentialStore {
  private let scope: OfflineCacheScope
  private let shelf: InMemoryCoverageCredentialShelf

  public init(scope: OfflineCacheScope, shelf: InMemoryCoverageCredentialShelf = InMemoryCoverageCredentialShelf()) {
    self.scope = scope
    self.shelf = shelf
  }

  public func load() throws -> StoredCoverageCredential? {
    shelf.load(scope)
  }

  public func save(_ credential: StoredCoverageCredential) throws {
    shelf.save(credential, scope)
  }

  public func delete() throws {
    shelf.delete(scope)
  }
}

#if canImport(Security) && canImport(CryptoKit)
  import CryptoKit

  /// The credential as a generic password item of the account's scope (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,
  /// not synchronisable). Not run by the default tests (an unsigned test host can fail on the Keychain); the query it
  /// writes with is checked instead.
  public struct KeychainCoverageCredentialStore: CoverageCredentialStore {
    public static let defaultService = "mecon.coverage-credential"

    private let core: CoverageItemCredentialStore<KeychainCoverageItem>

    public init(scope: OfflineCacheScope, service: String = KeychainCoverageCredentialStore.defaultService) {
      core = CoverageItemCredentialStore(item: Self.item(scope: scope, service: service))
    }

    static func item(scope: OfflineCacheScope, service: String) -> KeychainCoverageItem {
      KeychainCoverageItem(service: service, account: account(for: scope))
    }

    static func account(for scope: OfflineCacheScope) -> String {
      CoverageCredentialNaming.account(for: scope) { Array(SHA256.hash(data: $0)) }
    }

    public func load() throws -> StoredCoverageCredential? {
      try core.load()
    }

    public func save(_ credential: StoredCoverageCredential) throws {
      try core.save(credential)
    }

    public func delete() throws {
      try core.delete()
    }
  }
#endif

/// The upload route's credential provider over one account's slot. The credential of a source is put here once, when it
/// is issued (`adopt`); the uploader reads it per request; a `credential_revoked` answer deletes it.
public final class StoredCoverageCredentialProvider: CoverageCredentialProvider, @unchecked Sendable {
  private let store: any CoverageCredentialStore
  private let lock = NSLock()

  public init(store: any CoverageCredentialStore) {
    self.store = store
  }

  /// A synchronous section: the lock is never held across an `await`.
  private func locked<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock(); defer { lock.unlock() }
    return try body()
  }

  public func credential(for endpoint: URL) async -> String? {
    locked { (try? store.load())?.reveal() }
  }

  /// The upload route said this credential is revoked. It is deleted, so no retry can use it, but only when it is the one
  /// held: a credential rotated in meanwhile stays.
  public func credentialWasRevoked(_ credential: String) async {
    locked {
      guard let held = try? store.load(), held.reveal() == credential else { return }
      try? store.delete()
    }
  }

  /// What is held, without its value being printed.
  public func current() throws -> StoredCoverageCredential? {
    try locked { try store.load() }
  }

  /// Keeps a freshly issued credential. Call it before anything else with the answer of a creation or a rotation: the
  /// value is shown once. It replaces any credential held for the account.
  public func adopt(_ issued: IssuedCoverageCredential) throws {
    try locked {
      try store.save(StoredCoverageCredential(
        sourceID: issued.sourceID, credentialID: issued.credential.id, value: issued.credential.value.reveal()
      ))
    }
  }

  /// Forgets the credential on this device only. It stays valid on the Backend until revoked there.
  public func forget() throws {
    try locked { try store.delete() }
  }

  /// What `revokeAndForget` did.
  public enum RevokeOutcome: Sendable, Equatable {
    /// Nothing was held.
    case nothingHeld
    /// The Backend revoked it (or answered that it was already revoked or not there) and it is deleted here.
    case revokedAndForgotten
  }

  /// Revokes the held credential on the Backend and then deletes it here. For sign-out: the Backend does not revoke it
  /// when the session ends. When the Backend cannot be reached or refuses, the error is thrown and the credential is
  /// kept, so the revocation can be tried again; `forget()` deletes it here regardless. A 404 means the Backend has no such
  /// credential, so it is deleted here.
  public func revokeAndForget(using revoker: any CoverageCredentialRevoking) async throws -> RevokeOutcome {
    guard let held = try current() else { return .nothingHeld }
    do {
      _ = try await revoker.revokeCoverageCredential(sourceID: held.sourceID, credentialID: held.credentialID)
    } catch ReaderAPIError.notFound {
      // Nothing to revoke there.
    }
    // Delete only what was revoked: a credential adopted while the request was out stays.
    try locked {
      if let now = try store.load(), now.credentialID == held.credentialID { try store.delete() }
    }
    return .revokedAndForgotten
  }
}
