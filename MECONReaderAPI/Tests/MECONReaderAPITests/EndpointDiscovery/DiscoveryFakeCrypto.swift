import Foundation
@testable import MECONReaderAPI

/// The contract's stand-in for Ed25519: a key pair is named by a label, its public key is 32 bytes derived from the label
/// (base64url), a signature is a hash of the public key and the payload, and a verifier recomputes it from the public key alone.
struct FakeCrypto: DiscoveryVerifier {
  func sha256(_ bytes: [UInt8]) -> [UInt8] {
    Self.sha256(bytes)
  }

  func verify(signature: String, publicKey: String, message: [UInt8]) -> Bool {
    signature == Self.sign(publicKey: publicKey, message: message)
  }

  static func sha256(_ bytes: [UInt8]) -> [UInt8] {
    let hex = SHA256.hex(Data(bytes))
    var out: [UInt8] = []
    var i = hex.startIndex
    while i < hex.endIndex {
      let j = hex.index(i, offsetBy: 2)
      out.append(UInt8(hex[i..<j], radix: 16) ?? 0)
      i = j
    }
    return out
  }

  static func sha(_ s: String) -> String {
    SHA256.hex(Data(s.utf8))
  }

  static func base64URL(_ bytes: [UInt8]) -> String {
    Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  /// The public key of the key pair named by a label.
  static func pub(_ label: String) -> String {
    base64URL(sha256(Array("public-key:\(label)".utf8)))
  }

  static func sign(publicKey: String, message: [UInt8]) -> String {
    "sig:" + String(SHA256.hex(Data(Array(publicKey.utf8) + message)).prefix(32))
  }

  static func sign(label: String, payload: JSONValue) -> String {
    sign(publicKey: pub(label), message: payload.canonicalBytes)
  }
}

enum DiscoveryFixtures {
  static func json(_ url: URL) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
  }

  static func world() throws -> JSONValue {
    try json(DiscoveryContract.fixtures.appendingPathComponent("world.json"))
  }

  static func examples() throws -> JSONValue {
    try json(DiscoveryContract.fixtures.appendingPathComponent("examples.json"))
  }

  static func caseFile(_ name: String) throws -> JSONValue {
    try json(DiscoveryContract.cases.appendingPathComponent("\(name).json"))
  }
}

extension JSONValue {
  /// The expected value is a subset of the actual one; arrays and scalars compare exactly; an empty expected object means an empty one.
  static func subset(_ expected: JSONValue, of actual: JSONValue?) -> Bool {
    switch expected {
    case .null, .bool, .int, .double, .string: return expected == actual
    case let .array(items):
      guard case let .array(other)? = actual else { return false }
      return items == other
    case let .object(o):
      guard case let .object(a)? = actual else { return false }
      if o.isEmpty { return a.isEmpty }
      return o.allSatisfy { k, v in a[k] != nil && subset(v, of: a[k]) }
    }
  }
}
