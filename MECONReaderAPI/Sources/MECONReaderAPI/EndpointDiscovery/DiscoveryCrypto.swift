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

  /// Strict base64url without padding; nil for anything else: no `=`, no standard-alphabet characters, no length that no byte string has,
  /// and no non-zero bits after the last whole byte (so one byte string has one text).
  static func base64URLDecode(_ s: String) -> [UInt8]? {
    if s.utf8.count % 4 == 1 { return nil }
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
    if bits > 0, acc & ((1 << UInt32(bits)) - 1) != 0 { return nil }
    return out
  }

  static func base64URLEncode(_ bytes: [UInt8]) -> String {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
    var out: [UInt8] = []
    var i = 0
    while i < bytes.count {
      let b0 = UInt32(bytes[i])
      let b1 = i + 1 < bytes.count ? UInt32(bytes[i + 1]) : 0
      let b2 = i + 2 < bytes.count ? UInt32(bytes[i + 2]) : 0
      let v = b0 << 16 | b1 << 8 | b2
      out.append(alphabet[Int((v >> 18) & 63)])
      out.append(alphabet[Int((v >> 12) & 63)])
      if i + 1 < bytes.count { out.append(alphabet[Int((v >> 6) & 63)]) }
      if i + 2 < bytes.count { out.append(alphabet[Int(v & 63)]) }
      i += 3
    }
    return String(decoding: out, as: UTF8.self)
  }

  /// A public key: exactly 43 base64url characters naming 32 raw bytes.
  static func decodeKey(_ s: String) -> [UInt8]? {
    guard s.utf8.count == 43, let raw = base64URLDecode(s), raw.count == 32 else { return nil }
    return raw
  }
}

public extension DiscoveryVerifier {
  /// `dep_` and the first 32 hex digits (128 bits) of the SHA-256 of the genesis key's 32 raw bytes. Nil when the key is not a 43-character base64url public key.
  func deploymentID(genesisKey: String) -> String? {
    guard let raw = DiscoveryEncoding.decodeKey(genesisKey) else { return nil }
    return "dep_" + String(DiscoveryEncoding.hex(sha256(raw)).prefix(32))
  }

  /// SHA-256, in hex, of the catalogue's canonical form without its signature: what one version of one form is compared by.
  func digest(of catalogue: EndpointCatalogue) -> String {
    DiscoveryEncoding.hex(sha256(catalogue.signedPayload))
  }
}
