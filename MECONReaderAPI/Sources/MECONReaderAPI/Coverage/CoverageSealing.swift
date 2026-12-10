import Foundation
#if canImport(CryptoKit)
  import CryptoKit

  /// AES-256-GCM over the whole outbox blob; a fresh random nonce per seal, authenticated.
  /// The 32-byte key is supplied by the app (Keychain storage is not part of this package).
  public struct AESGCMCoverageSealer: CoverageSealer {
    private let key: SymmetricKey

    public init?(keyData: Data) {
      guard keyData.count == 32 else { return nil }
      key = SymmetricKey(data: keyData)
    }

    public func seal(_ plaintext: Data) throws -> Data {
      guard let combined = try AES.GCM.seal(plaintext, using: key).combined else { throw CoverageOutboxError.sealFailed }
      return combined
    }

    public func open(_ sealed: Data) throws -> Data {
      try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key)
    }
  }
#endif
