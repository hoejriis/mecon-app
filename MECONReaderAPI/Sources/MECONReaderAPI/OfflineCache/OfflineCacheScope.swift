import Foundation

// The encrypted offline cache (Issue 51, slice 2): one store per account on one Deployment,
// sealed with a key of its own. Nothing read for one scope is ever opened for another.

/// Whose offline cache: one user on one Deployment (discovery) or one Backend host (a manual
/// endpoint). The namespace is the part that stays when the user changes: a different user in
/// the same namespace is another account, and the previous one's store is purged.
public struct OfflineCacheScope: Sendable, Hashable, Codable, CustomStringConvertible {
  /// `deployment:<id>` or `host:<lower-cased host>`.
  public var namespace: String
  public var userID: String

  public init(namespace: String, userID: String) {
    self.namespace = namespace
    self.userID = userID
  }

  /// A Deployment joined through endpoint discovery: every endpoint of it shares one store.
  public static func deployment(_ deploymentID: String, userID: String) -> OfflineCacheScope {
    OfflineCacheScope(namespace: deploymentNamespace(deploymentID), userID: userID)
  }

  /// A manually configured endpoint: one store per host.
  public static func host(_ host: String, userID: String) -> OfflineCacheScope {
    OfflineCacheScope(namespace: hostNamespace(host), userID: userID)
  }

  public static func deploymentNamespace(_ deploymentID: String) -> String {
    "deployment:" + deploymentID
  }

  public static func hostNamespace(_ host: String) -> String {
    "host:" + host.lowercased()
  }

  public var description: String {
    "\(userID)@\(namespace)"
  }

  /// The bytes every seal of this scope's store authenticates: a store moved to another
  /// scope's name fails to open even under that scope's key.
  var associatedData: Data {
    Data("MECON-OFFLINE-CACHE-1".utf8) + Data([0]) + Data(namespace.utf8) + Data([0]) + Data(userID.utf8)
  }
}

/// The names a scope's file and Keychain item go by: `<namespace tag>-<scope tag>`, both hex
/// digests, so no id appears in a file name and every user of one namespace shares its prefix.
enum OfflineCacheNaming {
  static let namespaceTagLength = 16
  static let scopeTagLength = 32

  static func name(for scope: OfflineCacheScope, digest: ([UInt8]) -> [UInt8]) -> String {
    namespacePrefix(scope.namespace, digest: digest) + "-" + tag(scope.associatedData, length: scopeTagLength, digest: digest)
  }

  /// The prefix every scope of the namespace shares, with its separator.
  static func namespacePrefix(_ namespace: String, digest: ([UInt8]) -> [UInt8]) -> String {
    tag(Data("MECON-OFFLINE-NS-1".utf8) + Data([0]) + Data(namespace.utf8), length: namespaceTagLength, digest: digest)
  }

  /// Whether `name` has the form this package writes, so a listed name is safe to use as a
  /// file name and nothing else in the directory is ever touched.
  static func isValid(_ name: String) -> Bool {
    let parts = name.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0].count == namespaceTagLength, parts[1].count == scopeTagLength else { return false }
    return name.utf8.allSatisfy { $0 == UInt8(ascii: "-") || (48...57).contains($0) || (97...102).contains($0) }
  }

  private static func tag(_ bytes: Data, length: Int, digest: ([UInt8]) -> [UInt8]) -> String {
    String(DiscoveryEncoding.hex(digest(Array(bytes))).prefix(length))
  }
}
