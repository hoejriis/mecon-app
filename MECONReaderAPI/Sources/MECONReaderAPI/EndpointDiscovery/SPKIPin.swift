import Foundation
#if canImport(Security)
  import Security
#endif

/// The pin of a `pinned_spki` endpoint: the SHA-256 of the leaf certificate's DER SubjectPublicKeyInfo, written as base64url without
/// padding (43 characters), the same text form as a public key. (The contract says a pin is a listed public key and fixes no text form.)
public enum SPKIPin {
  public static func pin(forSPKI spki: [UInt8], using verifier: any DiscoveryVerifier) -> String {
    DiscoveryEncoding.base64URLEncode(verifier.sha256(spki))
  }

  /// Whether the presented pin is one the catalogue lists. An empty list accepts nothing.
  public static func accepts(presented: String, listed: [String]) -> Bool {
    listed.contains(presented)
  }

  /// The DER SubjectPublicKeyInfo of a key from its raw external representation: the fixed header for the key's algorithm and size, then
  /// the raw key. (A key type with no header here is refused by `spki(of:)`, never accepted unchecked.)
  public static func spki(rawKey: [UInt8], algorithm: KeyAlgorithm) -> [UInt8] {
    algorithm.header + rawKey
  }

  public enum KeyAlgorithm: Sendable, Equatable {
    case ecP256, ecP384, rsa2048, rsa4096

    var header: [UInt8] {
      switch self {
      case .ecP256: [0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00]
      case .ecP384: [0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x05, 0x2B, 0x81, 0x04, 0x00, 0x22, 0x03, 0x62, 0x00]
      case .rsa2048: [0x30, 0x82, 0x01, 0x22, 0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, 0x0F, 0x00]
      case .rsa4096: [0x30, 0x82, 0x02, 0x22, 0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x02, 0x0F, 0x00]
      }
    }
  }

  #if canImport(Security)
    /// The SPKI of a leaf certificate's key; nil for an algorithm or size not in `KeyAlgorithm`.
    static func spki(of certificate: SecCertificate) -> [UInt8]? {
      guard let key = SecCertificateCopyKey(certificate),
            let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
            let type = attributes[kSecAttrKeyType] as? String,
            let bits = attributes[kSecAttrKeySizeInBits] as? Int,
            let raw = SecKeyCopyExternalRepresentation(key, nil) as Data?
      else { return nil }
      let ec = type == (kSecAttrKeyTypeECSECPrimeRandom as String)
      let rsa = type == (kSecAttrKeyTypeRSA as String)
      let algorithm: KeyAlgorithm
      switch (ec, rsa, bits) {
      case (true, _, 256): algorithm = .ecP256
      case (true, _, 384): algorithm = .ecP384
      case (_, true, 2048): algorithm = .rsa2048
      case (_, true, 4096): algorithm = .rsa4096
      default: return nil
      }
      return spki(rawKey: [UInt8](raw), algorithm: algorithm)
    }
  #endif
}
