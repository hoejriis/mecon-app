/// The cryptography the discovery client needs, supplied by the app: SHA-256 and signature verification (Ed25519 over the RFC 8785 form in the contract).
/// This package ships no implementation; the conformance tests use a stand-in that matches the contract's fake signatures.
public protocol DiscoveryVerifier: Sendable {
  func sha256(_ bytes: [UInt8]) -> [UInt8]
  /// Whether `signature` is a valid signature by `publicKey` (base64url, 32 raw bytes) over `message` (a canonical payload).
  func verify(signature: String, publicKey: String, message: [UInt8]) -> Bool
}

enum DiscoveryEncoding {
  static func hex(_ bytes: [UInt8]) -> String {
    let digits = Array("0123456789abcdef")
    var out = ""
    out.reserveCapacity(bytes.count * 2)
    for b in bytes {
      out.append(digits[Int(b >> 4)])
      out.append(digits[Int(b & 15)])
    }
    return out
  }

  /// Strict base64url without padding; nil for anything else.
  static func base64URLDecode(_ s: String) -> [UInt8]? {
    var out: [UInt8] = []
    var acc: UInt32 = 0
    var bits = 0
    for ch in s.utf8 {
      let v: UInt32
      switch ch {
      case UInt8(ascii: "A")...UInt8(ascii: "Z"): v = UInt32(ch - UInt8(ascii: "A"))
      case UInt8(ascii: "a")...UInt8(ascii: "z"): v = UInt32(ch - UInt8(ascii: "a")) + 26
      case UInt8(ascii: "0")...UInt8(ascii: "9"): v = UInt32(ch - UInt8(ascii: "0")) + 52
      case UInt8(ascii: "-"): v = 62
      case UInt8(ascii: "_"): v = 63
      default: return nil
      }
      acc = (acc << 6) | v
      bits += 6
      if bits >= 8 {
        bits -= 8
        out.append(UInt8((acc >> UInt32(bits)) & 0xFF))
      }
    }
    return out
  }
}

public extension DiscoveryVerifier {
  /// `dep_` and the first 32 hex digits (128 bits) of the SHA-256 of the genesis key's 32 raw bytes. Nil when the key is not base64url.
  func deploymentID(genesisKey: String) -> String? {
    guard let raw = DiscoveryEncoding.base64URLDecode(genesisKey) else { return nil }
    return "dep_" + String(DiscoveryEncoding.hex(sha256(raw)).prefix(32))
  }

  /// SHA-256, in hex, of the catalogue's canonical form without its signature: what one version of one form is compared by.
  func digest(of catalogue: EndpointCatalogue) -> String {
    DiscoveryEncoding.hex(sha256(catalogue.signedPayload))
  }
}
