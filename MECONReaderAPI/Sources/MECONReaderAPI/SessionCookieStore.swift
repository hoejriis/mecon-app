import Foundation
#if canImport(Security)
  import Security
#endif

/// The session cookie as the app persists it. Its description never shows the value.
public struct SessionCookie: Sendable, Equatable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
  /// The cookie name the contract defines (`securitySchemes.sessionCookie`).
  public static let name = "__Host-mecon_session"

  public var value: String
  public var expiresAt: Date?

  public init(value: String, expiresAt: Date? = nil) {
    self.value = value
    self.expiresAt = expiresAt
  }

  public var description: String {
    "SessionCookie(value: <redacted>)"
  }

  public var debugDescription: String {
    description
  }
}

/// Where the app keeps the session cookie between launches. Implementations hold a
/// credential: they must not log it or write it anywhere readable by other apps.
public protocol SessionCookieStore: Sendable {
  func load() throws -> SessionCookie?
  func save(_ cookie: SessionCookie) throws
  func clear() throws
}

/// Keeps the cookie in memory only. For tests, Linux and callers that do not persist.
public final class InMemorySessionCookieStore: SessionCookieStore, @unchecked Sendable {
  private let lock = NSLock()
  private var cookie: SessionCookie?

  public init(initial: SessionCookie? = nil) {
    cookie = initial
  }

  public func load() throws -> SessionCookie? {
    lock.lock(); defer { lock.unlock() }
    return cookie
  }

  public func save(_ cookie: SessionCookie) throws {
    lock.lock(); defer { lock.unlock() }
    self.cookie = cookie
  }

  public func clear() throws {
    lock.lock(); defer { lock.unlock() }
    cookie = nil
  }
}

#if canImport(Security)
  /// Keychain-backed store: a generic password item, readable only while the device is
  /// unlocked and never migrated to another device
  /// (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`).
  public struct KeychainSessionCookieStore: SessionCookieStore {
    public let service: String
    public let account: String

    public init(service: String = "reader-api-session", account: String = "session-cookie") {
      self.service = service
      self.account = account
    }

    private var identity: [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
      ]
    }

    public func load() throws -> SessionCookie? {
      var query = identity
      query[kSecReturnData as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess, let data = result as? Data else { throw Self.failure("read", status) }
      return try? JSONDecoder().decode(SessionCookie.self, from: data)
    }

    public func save(_ cookie: SessionCookie) throws {
      let data = try JSONEncoder().encode(cookie)
      let update = SecItemUpdate(identity as CFDictionary, [kSecValueData as String: data] as CFDictionary)
      if update == errSecSuccess { return }
      guard update == errSecItemNotFound else { throw Self.failure("update", update) }
      var item = identity
      item[kSecValueData as String] = data
      item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      let status = SecItemAdd(item as CFDictionary, nil)
      guard status == errSecSuccess else { throw Self.failure("write", status) }
    }

    public func clear() throws {
      let status = SecItemDelete(identity as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure("delete", status) }
    }

    private static func failure(_ action: String, _ status: OSStatus) -> ReaderAPIError {
      .transport("keychain \(action) failed (status \(status))")
    }
  }
#endif
