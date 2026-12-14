import Foundation

// Keeps a `DiscoveryStore` between launches. The session ids (the cookie values) are secrets and go to a secure store; everything
// else (the catalogue, the pinned root and its digests, cursors, drafts, send attempts, the endpoints of pending sign-outs) goes to one
// file. The selected endpoint, its probes and its hold-down are not kept: the contract has a restarted client choose again from its
// first probes, with no hold-down on that first choice.

/// One blob of non-secret bytes, replaced whole.
public protocol DiscoveryBlobStorage: Sendable {
  func load() throws -> Data?
  func save(_ data: Data) throws
  func delete() throws
}

/// One secret item in a secure store, replaced whole.
public protocol DiscoverySecretItem: Sendable {
  func read() throws -> Data?
  func write(_ data: Data) throws
  /// Removing a missing item is not an error.
  func remove() throws
}

/// What a load found.
public enum DiscoveryLoadStatus: Sendable, Equatable {
  /// Nothing was stored: not enrolled.
  case empty
  /// Everything stored was read back.
  case restored
  /// The file was read, but the secure store had no session id for these endpoints (sessions and pending sign-outs): those were dropped
  /// and need a new sign-in. The rest was restored.
  case restoredWithoutSessions(endpoints: [String])
  /// The file could not be read as a store. It was discarded with any session ids, and the client starts not enrolled.
  case recovered(reason: String)
}

public struct DiscoveryStoreLoad: Sendable, Equatable {
  public var store: DiscoveryStore
  public var status: DiscoveryLoadStatus
}

/// A `DiscoveryStore` split between a file and a secret item. One per enrolled Deployment.
///
/// - `save` writes the session ids first, then the file. A store with no session and no pending sign-out removes the secret item.
/// - `load` never throws for damaged bytes: an unreadable file or an unknown format is reported as `.recovered` with a not-enrolled store,
///   and unreadable secrets as `.restoredWithoutSessions`. It throws only when a store refuses to be read (a Keychain error, say), so that
///   a caller that cannot read now does not overwrite what is there.
public struct DiscoveryStoreArchive: Sendable {
  public static let format = 1

  public let file: any DiscoveryBlobStorage
  public let secrets: any DiscoverySecretItem

  public init(file: any DiscoveryBlobStorage, secrets: any DiscoverySecretItem) {
    self.file = file
    self.secrets = secrets
  }

  struct FileHeader: Decodable {
    var format: Int
  }

  struct FileForm: Codable {
    var format: Int
    var store: DiscoveryStore
  }

  struct SecretForm: Codable, Equatable {
    var sessions: [String: String] = [:]
    var revocations: [String: String] = [:]
  }

  public func save(_ store: DiscoveryStore) throws {
    var plain = store
    var secret = SecretForm()
    for (endpoint, session) in store.sessions {
      secret.sessions[endpoint] = session.sid
      plain.sessions[endpoint]?.sid = ""
    }
    for (i, pending) in store.pendingRevocations.enumerated() {
      secret.revocations[pending.endpoint] = pending.sid
      plain.pendingRevocations[i].sid = ""
    }
    if secret == SecretForm() {
      try secrets.remove()
    } else {
      try secrets.write(Self.encoder.encode(secret))
    }
    try file.save(Self.encoder.encode(FileForm(format: Self.format, store: plain)))
  }

  public func load() throws -> DiscoveryStoreLoad {
    guard let bytes = try file.load() else {
      // Session ids with no file to name their endpoints are of no use.
      try? secrets.remove()
      return DiscoveryStoreLoad(store: DiscoveryStore(), status: .empty)
    }
    guard let header = try? JSONDecoder().decode(FileHeader.self, from: bytes) else { return recover("unreadable") }
    guard header.format == Self.format else { return recover("unknown_format") }
    guard let form = try? JSONDecoder().decode(FileForm.self, from: bytes) else { return recover("unreadable") }
    let held = try secrets.read().flatMap { try? JSONDecoder().decode(SecretForm.self, from: $0) } ?? SecretForm()
    var store = form.store
    var missing: Set<String> = []
    for endpoint in store.sessions.keys {
      if let sid = held.sessions[endpoint], !sid.isEmpty { store.sessions[endpoint]?.sid = sid } else { missing.insert(endpoint) }
    }
    for endpoint in missing {
      store.sessions[endpoint] = nil
    }
    store.pendingRevocations = store.pendingRevocations.compactMap { pending in
      guard let sid = held.revocations[pending.endpoint], !sid.isEmpty else {
        missing.insert(pending.endpoint)
        return nil
      }
      return PendingRevocation(endpoint: pending.endpoint, sid: sid)
    }
    return DiscoveryStoreLoad(store: store, status: missing.isEmpty ? .restored : .restoredWithoutSessions(endpoints: missing.sorted()))
  }

  /// Forgets everything: the file and the session ids. Both are attempted; the first failure is reported.
  public func erase() throws {
    var failure: Error?
    do { try file.delete() } catch { failure = error }
    do { try secrets.remove() } catch { failure = failure ?? error }
    if let failure { throw failure }
  }

  private func recover(_ reason: String) -> DiscoveryStoreLoad {
    // Best effort: a damaged file and the ids it named are discarded, so the next launch starts cleanly.
    try? file.delete()
    try? secrets.remove()
    return DiscoveryStoreLoad(store: DiscoveryStore(), status: .recovered(reason: reason))
  }

  private static var encoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }
}

/// A file replaced atomically on each save. On Apple platforms it is written with file protection until the first unlock after a restart
/// (a background refresh must read it while the device is locked), and the file and its directory are excluded from device backups:
/// the enrolment belongs to this device, like the session ids kept beside it in the Keychain (this device only).
public struct FileDiscoveryBlobStorage: DiscoveryBlobStorage {
  public let url: URL

  public init(url: URL) {
    self.url = url
  }

  /// `Application Support/MECON/EndpointDiscovery/<name>.json`, one name per enrolled Deployment.
  public static func defaultURL(name: String = "default") throws -> URL {
    let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    return base.appendingPathComponent("MECON", isDirectory: true).appendingPathComponent("EndpointDiscovery", isDirectory: true)
      .appendingPathComponent("\(name).json")
  }

  public func load() throws -> Data? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try Data(contentsOf: url)
  }

  public func save(_ data: Data) throws {
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try BackupExclusion.exclude(directory)
    #if canImport(Darwin)
      try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    #else
      try data.write(to: url, options: .atomic)
    #endif
    // An atomic write replaces the file, so the flag is set again on every save.
    try BackupExclusion.exclude(url)
  }

  /// Whether the file reads as excluded from device backups (always false where the flag does not exist).
  public var isExcludedFromBackup: Bool {
    BackupExclusion.isExcluded(url)
  }

  public func delete() throws {
    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
  }
}

/// For tests: a blob held in memory.
public final class InMemoryDiscoveryBlobStorage: DiscoveryBlobStorage, @unchecked Sendable {
  private let lock = NSLock()
  private var data: Data?

  public init(data: Data? = nil) {
    self.data = data
  }

  public var contents: Data? {
    lock.lock(); defer { lock.unlock() }
    return data
  }

  public func load() throws -> Data? {
    contents
  }

  public func save(_ data: Data) throws {
    lock.lock(); defer { lock.unlock() }
    self.data = data
  }

  public func delete() throws {
    lock.lock(); defer { lock.unlock() }
    data = nil
  }
}

/// For tests and platforms without a secure store: the secret lives only as long as the object.
public final class InMemoryDiscoverySecretItem: DiscoverySecretItem, @unchecked Sendable {
  private let lock = NSLock()
  private var data: Data?

  public init(data: Data? = nil) {
    self.data = data
  }

  public func read() throws -> Data? {
    lock.lock(); defer { lock.unlock() }
    return data
  }

  public func write(_ data: Data) throws {
    lock.lock(); defer { lock.unlock() }
    self.data = data
  }

  public func remove() throws {
    lock.lock(); defer { lock.unlock() }
    data = nil
  }
}

public enum DiscoverySecretItemError: Error, Equatable, Sendable {
  /// The secure store refused an operation; the status code carries no secret.
  case storeFailed(operation: String, status: Int)
}

#if canImport(Security)
  import Security

  /// The session ids as one generic password item: this device only, readable after the first unlock, never synchronised.
  /// Not run by the default tests (an unsigned test host can fail on it); `MECON_KEYCHAIN_TESTS=1` runs them.
  public struct KeychainDiscoverySecretItem: DiscoverySecretItem {
    public let service: String
    public let account: String

    public init(service: String = "mecon.endpoint-discovery", account: String = "sessions-default") {
      self.service = service
      self.account = account
    }

    private var identity: [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecAttrSynchronizable as String: false,
      ]
    }

    public func read() throws -> Data? {
      var query = identity
      query[kSecReturnData as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess, let data = result as? Data else { throw Self.failure("read", status) }
      return data
    }

    public func write(_ data: Data) throws {
      let attributes: [String: Any] = [
        kSecValueData as String: data,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
      ]
      let updated = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
      if updated == errSecSuccess { return }
      guard updated == errSecItemNotFound else { throw Self.failure("update", updated) }
      let added = SecItemAdd(identity.merging(attributes) { $1 } as CFDictionary, nil)
      guard added == errSecSuccess else { throw Self.failure("write", added) }
    }

    public func remove() throws {
      let status = SecItemDelete(identity as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure("delete", status) }
    }

    private static func failure(_ operation: String, _ status: OSStatus) -> DiscoverySecretItemError {
      .storeFailed(operation: operation, status: Int(status))
    }
  }
#endif
