import Foundation

// The key that seals the coverage outbox: 256 bits, made once, kept where the app keeps secrets, and deleted when
// consent is withdrawn so that sealed bytes left anywhere (a backup, a copy of the file) can no longer be read.

/// Holds the outbox sealing key.
public protocol CoverageKeyStore: Sendable {
  /// The key, made on first use. Always 32 bytes.
  func loadOrCreateKey() throws -> Data
  /// The key if one exists; never makes one.
  func existingKey() throws -> Data?
  /// Forgets the key. Nothing sealed with it can be opened afterwards. Deleting a missing key is not an error.
  func deleteKey() throws
}

public enum CoverageKeyStoreError: Error, Equatable, Sendable {
  /// The secure store refused an operation; the status code carries no secret.
  case storeFailed(operation: String, status: Int)
}

/// One secret item in some secure store: the part of a key store that differs per platform.
public protocol CoverageSecretItem: Sendable {
  func read() throws -> Data?
  /// Stores `data` only if nothing is stored yet; false when an item already exists (another writer won).
  func addIfAbsent(_ data: Data) throws -> Bool
  func remove() throws
}

/// Key logic over a `CoverageSecretItem`: create once, never keep a key of the wrong size, survive a lost race.
public struct CoverageItemKeyStore<Item: CoverageSecretItem>: CoverageKeyStore {
  public static var keyLength: Int {
    32
  }

  private let item: Item

  public init(item: Item) {
    self.item = item
  }

  public func existingKey() throws -> Data? {
    guard let data = try item.read() else { return nil }
    // A stored value of another size is damage: it is not a key, and it is replaced rather than used.
    return data.count == Self.keyLength ? data : nil
  }

  public func loadOrCreateKey() throws -> Data {
    if let key = try existingKey() { return key }
    // An item of the wrong size would block `addIfAbsent`: clear it first.
    if try item.read() != nil { try item.remove() }
    let key = Self.randomKey()
    if try item.addIfAbsent(key) { return key }
    // Another writer stored a key between the read and the add: use theirs.
    if let key = try existingKey() { return key }
    throw CoverageKeyStoreError.storeFailed(operation: "create", status: 0)
  }

  public func deleteKey() throws {
    try item.remove()
  }

  static func randomKey() -> Data {
    var generator = SystemRandomNumberGenerator()
    var bytes = Data()
    for _ in 0..<(keyLength / 8) {
      withUnsafeBytes(of: generator.next()) { bytes.append(contentsOf: $0) }
    }
    return bytes
  }
}

/// For tests and platforms without a secure store. The key lives only as long as the object.
public final class InMemoryCoverageKeyStore: CoverageKeyStore, @unchecked Sendable {
  private let lock = NSLock()
  private var key: Data?

  public init(key: Data? = nil) {
    self.key = key
  }

  public func existingKey() throws -> Data? {
    lock.lock(); defer { lock.unlock() }
    return key
  }

  public func loadOrCreateKey() throws -> Data {
    lock.lock(); defer { lock.unlock() }
    if let key { return key }
    let made = CoverageItemKeyStore<NeverItem>.randomKey()
    key = made
    return made
  }

  public func deleteKey() throws {
    lock.lock(); defer { lock.unlock() }
    key = nil
  }

  private struct NeverItem: CoverageSecretItem {
    func read() throws -> Data? {
      nil
    }

    func addIfAbsent(_ data: Data) throws -> Bool {
      true
    }

    func remove() throws {}
  }
}

#if canImport(CryptoKit)
  /// Seals with the key store's key, fetched on every call: after `deleteKey` a new seal makes a new key, and an
  /// old sealed file fails to open instead of being read with a key held in memory.
  public struct KeyStoreCoverageSealer: CoverageSealer {
    private let keyStore: any CoverageKeyStore

    public init(keyStore: any CoverageKeyStore) {
      self.keyStore = keyStore
    }

    public func seal(_ plaintext: Data) throws -> Data {
      guard let sealer = try AESGCMCoverageSealer(keyData: keyStore.loadOrCreateKey()) else { throw CoverageOutboxError.sealFailed }
      return try sealer.seal(plaintext)
    }

    public func open(_ sealed: Data) throws -> Data {
      guard let key = try keyStore.existingKey(), let sealer = AESGCMCoverageSealer(keyData: key) else { throw CoverageOutboxError.sealFailed }
      return try sealer.open(sealed)
    }
  }
#endif

#if canImport(Security)
  import Security

  /// The key as a generic password item: this device only, readable after the first unlock (a background flush
  /// must work while the phone is locked), never synchronised. Not run on an unsigned simulator by the default tests.
  public struct KeychainCoverageKeyStore: CoverageKeyStore {
    private let core: CoverageItemKeyStore<KeychainCoverageItem>

    public init(service: String = "mecon.coverage-outbox", account: String = "sealing-key") {
      core = CoverageItemKeyStore(item: KeychainCoverageItem(service: service, account: account))
    }

    public func existingKey() throws -> Data? {
      try core.existingKey()
    }

    public func loadOrCreateKey() throws -> Data {
      try core.loadOrCreateKey()
    }

    public func deleteKey() throws {
      try core.deleteKey()
    }
  }

  struct KeychainCoverageItem: CoverageSecretItem {
    let service: String
    let account: String

    var identity: [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecAttrSynchronizable as String: false,
      ]
    }

    /// What `addIfAbsent` writes: this device only, readable after the first unlock (a background flush must work
    /// while the phone is locked), never synchronised.
    func addQuery(_ data: Data) -> [String: Any] {
      var item = identity
      item[kSecValueData as String] = data
      item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      return item
    }

    func read() throws -> Data? {
      var query = identity
      query[kSecReturnData as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess, let data = result as? Data else { throw Self.failure("read", status) }
      return data
    }

    func addIfAbsent(_ data: Data) throws -> Bool {
      let status = SecItemAdd(addQuery(data) as CFDictionary, nil)
      if status == errSecDuplicateItem { return false }
      guard status == errSecSuccess else { throw Self.failure("write", status) }
      return true
    }

    func remove() throws {
      let status = SecItemDelete(identity as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure("delete", status) }
    }

    private static func failure(_ operation: String, _ status: OSStatus) -> CoverageKeyStoreError {
      .storeFailed(operation: operation, status: Int(status))
    }
  }
#endif
