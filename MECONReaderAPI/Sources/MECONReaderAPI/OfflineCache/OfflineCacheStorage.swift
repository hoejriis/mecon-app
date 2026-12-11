import Foundation

// Where the offline cache lives: one sealed file per scope, and that scope's key in a secure
// store. Both are named by `OfflineCacheNaming`, never by an id.

/// The per-scope keys.
public protocol OfflineCacheKeyStore: Sendable {
  func read(name: String) throws -> Data?
  /// Stores a key under `name`, replacing any held.
  func write(_ key: Data, name: String) throws
  /// Removing a missing key is not an error.
  func remove(name: String) throws
  /// Every name a key is held under.
  func names() throws -> [String]
}

/// The per-scope sealed files.
public protocol OfflineCacheFileStorage: Sendable {
  func read(name: String) throws -> Data?
  func write(_ data: Data, name: String) throws
  /// Removing a missing file is not an error.
  func remove(name: String) throws
  /// Every name a file is held under.
  func names() throws -> [String]
}

/// For tests and platforms without a secure store: the keys live only as long as the object.
public final class InMemoryOfflineCacheKeyStore: OfflineCacheKeyStore, @unchecked Sendable {
  private let lock = NSLock()
  private var keys: [String: Data] = [:]

  public init() {}

  public func read(name: String) throws -> Data? {
    lock.lock(); defer { lock.unlock() }
    return keys[name]
  }

  public func write(_ key: Data, name: String) throws {
    lock.lock(); defer { lock.unlock() }
    keys[name] = key
  }

  public func remove(name: String) throws {
    lock.lock(); defer { lock.unlock() }
    keys[name] = nil
  }

  public func names() throws -> [String] {
    lock.lock(); defer { lock.unlock() }
    return keys.keys.sorted()
  }
}

/// For tests: files held in memory.
public final class InMemoryOfflineCacheFileStorage: OfflineCacheFileStorage, @unchecked Sendable {
  private let lock = NSLock()
  private var files: [String: Data] = [:]

  public init() {}

  public func read(name: String) throws -> Data? {
    lock.lock(); defer { lock.unlock() }
    return files[name]
  }

  public func write(_ data: Data, name: String) throws {
    lock.lock(); defer { lock.unlock() }
    files[name] = data
  }

  public func remove(name: String) throws {
    lock.lock(); defer { lock.unlock() }
    files[name] = nil
  }

  public func names() throws -> [String] {
    lock.lock(); defer { lock.unlock() }
    return files.keys.sorted()
  }
}

/// One sealed file per scope in a directory of its own. On Apple platforms each file is written
/// with complete file protection (unreadable while the device is locked) and, like the
/// directory, excluded from backups: the key never leaves the device, so a restored file could
/// not be opened anyway.
public struct DirectoryOfflineCacheStorage: OfflineCacheFileStorage {
  public static let fileExtension = "sealed"

  public let directory: URL

  public init(directory: URL) {
    self.directory = directory
  }

  /// `Application Support/MECON/OfflineCache/`.
  public static func defaultDirectory() throws -> URL {
    let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    return base.appendingPathComponent("MECON", isDirectory: true).appendingPathComponent("OfflineCache", isDirectory: true)
  }

  // How a file is written on iOS and iPadOS: atomically, with complete file protection
  // (encrypted by the OS and unreadable while the device is locked).
  #if canImport(Darwin)
    public static let protectedWritingOptions: Data.WritingOptions = [.atomic, .completeFileProtection]
  #endif

  /// How every file is written here. A Mac volume without data protection refuses the
  /// protection class, so elsewhere the write is atomic only.
  public static var writingOptions: Data.WritingOptions {
    #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
      protectedWritingOptions
    #else
      [.atomic]
    #endif
  }

  func url(for name: String) -> URL {
    directory.appendingPathComponent(name).appendingPathExtension(Self.fileExtension)
  }

  public func read(name: String) throws -> Data? {
    guard OfflineCacheNaming.isValid(name) else { return nil }
    let url = url(for: name)
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try Data(contentsOf: url)
  }

  public func write(_ data: Data, name: String) throws {
    guard OfflineCacheNaming.isValid(name) else { throw OfflineCacheError.storeFailed(operation: "name", status: 0) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Self.excludeFromBackup(directory)
    let url = url(for: name)
    try data.write(to: url, options: Self.writingOptions)
    // An atomic write replaces the file, so the flag is set again on every write.
    try Self.excludeFromBackup(url)
  }

  public func remove(name: String) throws {
    guard OfflineCacheNaming.isValid(name) else { return }
    let url = url(for: name)
    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
  }

  public func names() throws -> [String] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: directory.path)
      .filter { $0.hasSuffix("." + Self.fileExtension) }
      .map { String($0.dropLast(Self.fileExtension.count + 1)) }
      .filter(OfflineCacheNaming.isValid)
      .sorted()
  }

  static func excludeFromBackup(_ url: URL) throws {
    #if canImport(Darwin)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var target = url
      try target.setResourceValues(values)
    #endif
  }

  /// Whether `url` is marked excluded from backups (always false where the flag does not exist).
  public static func isExcludedFromBackup(_ url: URL) -> Bool {
    #if canImport(Darwin)
      var fresh = url
      fresh.removeAllCachedResourceValues()
      return (try? fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true
    #else
      return false
    #endif
  }
}

#if canImport(Security)
  import Security

  /// The per-scope keys as generic password items: readable only while the device is unlocked,
  /// never migrated to another device or put in a backup
  /// (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), never synchronised.
  /// Not run by the default tests (an unsigned test host can fail on the Keychain); the query
  /// it writes with is checked instead.
  public struct KeychainOfflineCacheKeyStore: OfflineCacheKeyStore {
    public let service: String

    public init(service: String = "mecon.offline-cache") {
      self.service = service
    }

    /// The accessibility every key is written with.
    public static var accessibility: CFString {
      kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    }

    func identity(_ name: String) -> [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: name,
        kSecAttrSynchronizable as String: false,
      ]
    }

    /// The item `write` adds.
    func addQuery(_ key: Data, name: String) -> [String: Any] {
      var item = identity(name)
      item[kSecValueData as String] = key
      item[kSecAttrAccessible as String] = Self.accessibility
      return item
    }

    public func read(name: String) throws -> Data? {
      var query = identity(name)
      query[kSecReturnData as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess, let data = result as? Data else { throw Self.failure("read", status) }
      return data
    }

    public func write(_ key: Data, name: String) throws {
      // Delete, then add: an update would keep an older item's accessibility.
      try remove(name: name)
      let status = SecItemAdd(addQuery(key, name: name) as CFDictionary, nil)
      guard status == errSecSuccess else { throw Self.failure("write", status) }
    }

    public func remove(name: String) throws {
      let status = SecItemDelete(identity(name) as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure("delete", status) }
    }

    public func names() throws -> [String] {
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrSynchronizable as String: false,
        kSecReturnAttributes as String: true,
        kSecMatchLimit as String: kSecMatchLimitAll,
      ]
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return [] }
      guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw Self.failure("list", status) }
      return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    private static func failure(_ operation: String, _ status: OSStatus) -> OfflineCacheError {
      .storeFailed(operation: operation, status: Int(status))
    }
  }
#endif
