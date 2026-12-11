import Foundation

/// Why the offline cache refused an operation. None carries a key or cached content.
public enum OfflineCacheError: Error, Sendable, Equatable {
  /// A key that is not 32 bytes.
  case badKey
  /// The sealed bytes did not open: another scope's key or name, a damaged or altered file.
  case unreadable
  /// The opened contents name another scope than the one asked for.
  case scopeMismatch
  /// The contents are in a format this build does not know.
  case unknownFormat(Int)
  /// Trusted local unlock was refused or is not available; nothing was read.
  case unlockRefused
  /// A store refused an operation; the status code carries no secret.
  case storeFailed(operation: String, status: Int)
}

/// Authenticated encryption for the offline cache. AES-256-GCM from CryptoKit on Apple platforms
/// (`AESGCMOfflineCacheCipher`); a build without CryptoKit has none, so it cannot keep an
/// encrypted cache at all rather than a weak one.
public protocol OfflineCacheCipher: Sendable {
  /// A fresh random 256-bit key.
  func newKey() -> Data
  /// Seals `plaintext`, authenticating `associatedData` with it.
  func seal(_ plaintext: Data, key: Data, associatedData: Data) throws -> Data
  /// Opens what `seal` made with the same key and associated data; throws otherwise.
  func open(_ sealed: Data, key: Data, associatedData: Data) throws -> Data
  /// SHA-256, for the scope's storage name.
  func digest(_ bytes: [UInt8]) -> [UInt8]
}

#if canImport(CryptoKit)
  import CryptoKit

  /// AES-256-GCM with a random 96-bit nonce per seal; the sealed form is CryptoKit's combined
  /// representation (nonce, ciphertext, 128-bit tag).
  public struct AESGCMOfflineCacheCipher: OfflineCacheCipher {
    public static let keyLength = 32

    public init() {}

    public func newKey() -> Data {
      SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    public func seal(_ plaintext: Data, key: Data, associatedData: Data) throws -> Data {
      guard key.count == Self.keyLength else { throw OfflineCacheError.badKey }
      let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), authenticating: associatedData)
      guard let combined = box.combined else { throw OfflineCacheError.unreadable }
      return combined
    }

    public func open(_ sealed: Data, key: Data, associatedData: Data) throws -> Data {
      guard key.count == Self.keyLength else { throw OfflineCacheError.badKey }
      do {
        let box = try AES.GCM.SealedBox(combined: sealed)
        return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: associatedData)
      } catch {
        throw OfflineCacheError.unreadable
      }
    }

    public func digest(_ bytes: [UInt8]) -> [UInt8] {
      Array(SHA256.hash(data: bytes))
    }
  }
#endif
