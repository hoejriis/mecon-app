#if canImport(CryptoKit)
  import CryptoKit
  import Foundation

  /// The production `DiscoveryVerifier`: SHA-256 and Ed25519 from CryptoKit. Only Apple platforms have it; elsewhere the type does not exist,
  /// so a build for Linux has no signature check at all rather than a weak one.
  ///
  /// Encodings (the contract fixes the key and the signed bytes; the signature text is this package's choice, see the README):
  /// a public key is 32 raw bytes as base64url without padding (exactly 43 characters); a signature is 64 raw bytes as base64url without
  /// padding (exactly 86 characters); the signed bytes are the RFC 8785 form of the document without its signature, as the caller supplies them.
  /// Anything malformed is simply not valid: `verify` never throws and never accepts on a parse failure.
  public struct Ed25519DiscoveryVerifier: DiscoveryVerifier {
    public init() {}

    public func sha256(_ bytes: [UInt8]) -> [UInt8] {
      Array(SHA256.hash(data: bytes))
    }

    public func verify(signature: String, publicKey: String, message: [UInt8]) -> Bool {
      guard let rawKey = DiscoveryEncoding.decodeKey(publicKey),
            signature.utf8.count == 86, let rawSignature = DiscoveryEncoding.base64URLDecode(signature), rawSignature.count == 64,
            let key = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey)
      else { return false }
      return key.isValidSignature(rawSignature, for: message)
    }
  }
#endif
