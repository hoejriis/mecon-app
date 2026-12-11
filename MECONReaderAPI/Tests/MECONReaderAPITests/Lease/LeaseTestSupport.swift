import Foundation
@testable import MECONReaderAPI

/// A stand-in for Ed25519 that runs on every platform: a signature is the base64url SHA-256 of
/// the public key and the message, so only the holder of the matching public key text verifies.
/// It checks the verifier's logic; the real algorithm is checked in `LeaseEd25519Tests`.
struct FakeLeaseSignature: LeaseSignatureVerifier {
  func sha256(_ bytes: [UInt8]) -> [UInt8] {
    FakeCrypto.sha256(bytes)
  }

  func verify(signature: String, publicKey: String, message: [UInt8]) -> Bool {
    signature == Self.sign(publicKey: publicKey, message: message)
  }

  static func sign(publicKey: String, message: [UInt8]) -> String {
    DiscoveryEncoding.base64URLEncode(FakeCrypto.sha256(Array(publicKey.utf8) + message))
  }
}

/// Synthetic leases and keys. Every id here is made up.
enum LeaseWorld {
  static let alice = "usr_synthetic_alice"
  static let identity = "idn_synthetic_a"
  static let device = "dev_synthetic_c1"
  static let channel = "chn_synthetic_1"
  static let keyA = "key_synthetic_a"
  static let keyB = "key_synthetic_b"
  static let pubA = FakeCrypto.base64URL(FakeCrypto.sha256(Array("lease-key-a".utf8)))
  static let pubB = FakeCrypto.base64URL(FakeCrypto.sha256(Array("lease-key-b".utf8)))

  static func date(_ text: String) -> Date {
    Timestamp.parse(text)!
  }

  static let issued = date("2030-01-01T00:00:00Z")
  static let expires = date("2030-01-08T00:00:00Z")
  static let midway = date("2030-01-04T00:00:00Z")

  static func stamp(_ date: Date) -> String {
    date.formatted(Date.ISO8601FormatStyle())
  }

  static func payload(
    user: String = alice, keyID: String = keyA, issuedAt: Date = issued, expiresAt: Date = expires,
    operations: [String] = ["receive", "send.direct", "send.channel"], contractVersion: String = "1.0",
    devices: [String] = [device], channels: [String] = [channel], extra: [String: Any] = [:]
  ) -> [String: Any] {
    var object: [String: Any] = [
      "lease_id": "lease_synthetic_1", "user_id": user, "key_id": keyID,
      "issued_at": stamp(issuedAt), "expires_at": stamp(expiresAt), "contract_version": contractVersion,
      "identities": [["identity_id": identity, "operations": operations]],
      "devices": devices, "channels": channels
    ]
    for (k, v) in extra {
      object[k] = v
    }
    return object
  }

  /// `payload.signature`, signed with the fake scheme under `publicKey`.
  static func token(_ payload: [String: Any], publicKey: String = pubA, context: [UInt8] = LeaseVerifier.signingContext) -> String {
    token(bytes: Array(jsonData(payload)), publicKey: publicKey, context: context)
  }

  static func token(bytes: [UInt8], publicKey: String = pubA, context: [UInt8] = LeaseVerifier.signingContext) -> String {
    DiscoveryEncoding.base64URLEncode(bytes) + "." + FakeLeaseSignature.sign(publicKey: publicKey, message: context + bytes)
  }

  static func key(_ id: String = keyA, pub: String = pubA, status: String = "active", algorithm: String = "Ed25519",
                  notBefore: Date = date("2029-12-01T00:00:00Z"), notAfter: Date? = nil) -> LeaseKey {
    LeaseKey(keyID: id, algorithm: algorithm, publicKey: pub, status: status,
             notBefore: Timestamp(notBefore), notAfter: notAfter.map(Timestamp.init))
  }

  static let verifier = LeaseVerifier(signatureVerifier: FakeLeaseSignature())

  static func clock(_ now: Date = midway, mark: Date? = nil) -> LeaseClock {
    LeaseClock(deviceNow: now, highWaterMark: mark)
  }

  /// The failure, or nil when the lease verified.
  static func failure(_ token: String, keys: [LeaseKey] = [key()], user: String = alice, clock: LeaseClock = clock()) -> LeaseFailure? {
    if case let .failure(failure) = verifier.verify(token, keys: keys, userID: user, clock: clock) { return failure }
    return nil
  }
}
