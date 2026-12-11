import Foundation
import MECONReaderAPI
import Security

/// The coverage outbox sealing key as one Keychain item, readable only while the device is unlocked and never
/// migrated to another device. Deleting it is what makes sealed outbox bytes unreadable after a withdrawal.
struct KeychainCoverageSecretItem: CoverageSecretItem {
  static let defaultService = "io.github.hoejriis.mecon.coverage-outbox"
  static let defaultAccount = "sealing-key"

  let service: String
  let account: String

  init(service: String = defaultService, account: String = defaultAccount) {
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

  func read() throws -> Data? {
    var query = identity
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else {
      throw CoverageKeyStoreError.storeFailed(operation: "read", status: Int(status))
    }
    return data
  }

  func addIfAbsent(_ data: Data) throws -> Bool {
    var item = identity
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    if status == errSecDuplicateItem { return false }
    guard status == errSecSuccess else {
      throw CoverageKeyStoreError.storeFailed(operation: "write", status: Int(status))
    }
    return true
  }

  func remove() throws {
    let status = SecItemDelete(identity as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw CoverageKeyStoreError.storeFailed(operation: "delete", status: Int(status))
    }
  }
}
