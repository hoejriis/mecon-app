#if canImport(CryptoKit)
  import CryptoKit
  import Foundation
  @testable import MECONReaderAPI
  import Testing

  /// The verifier with real Ed25519 (CryptoKit, Apple platforms only), against the contract's
  /// signed fixture and keys made here from fixed seeds.
  @Suite(.timeLimit(.minutes(1))) struct LeaseEd25519Tests {
    typealias W = LeaseWorld

    private func fixture() throws -> (token: String, keys: [LeaseKey]) {
      let issued = try JSONDecoder().decode(LeaseIssued.self, from: Contract.fixture("lease-issued"))
      let keys = try JSONDecoder().decode(LeaseKeyList.self, from: Contract.fixture("lease-keys"))
      return (issued.lease, keys.keys)
    }

    private func failure(_ token: String, keys: [LeaseKey], user: String = W.alice, clock: LeaseClock = W.clock()) -> LeaseFailure? {
      if case let .failure(failure) = LeaseVerifier().verify(token, keys: keys, userID: user, clock: clock) { return failure }
      return nil
    }

    private func realToken(_ payload: [String: Any], key: RealKey) -> String {
      let bytes = Array(jsonData(payload))
      return DiscoveryEncoding.base64URLEncode(bytes) + "." + key.sign(LeaseVerifier.signingContext + bytes)
    }

    @Test func `the contract's signed lease verifies under the served key`() throws {
      let (token, keys) = try fixture()
      let lease = try LeaseVerifier().verify(token, keys: keys, userID: W.alice, clock: W.clock()).get()
      expectEqual(lease.payload.leaseID, "lease_synthetic_1")
      expectEqual(lease.keyID, "key_synthetic_test_only_1")
      expectEqual(lease.payload.devices, ["dev_synthetic_c1"])
      expectEqual(lease.payload.channels, ["chn_synthetic_1"])
      expectTrue(lease.permits(.sendDirect, identity: "idn_synthetic_a"))
      expectTrue(lease.permits(.sendChannel, identity: "idn_synthetic_a"))
      expectTrue(lease.permits(.receive, identity: "idn_synthetic_a"))
      // Exactly 7 days, the longest allowed.
      expectEqual(lease.payload.expiresAt.date.timeIntervalSince(lease.payload.issuedAt.date), LeaseVerifier.maximumLifetime)
    }

    @Test func `the contract's lease fails for another user, out of time, or without its key`() throws {
      let (token, keys) = try fixture()
      expectEqual(failure(token, keys: keys, user: "usr_synthetic_bob"), .wrongUser)
      expectEqual(failure(token, keys: keys, clock: W.clock(W.expires)), .expired)
      expectEqual(failure(token, keys: keys, clock: W.clock(W.issued.addingTimeInterval(-LeaseVerifier.issuedAtSkew - 1))), .notYetValid)
      expectEqual(failure(token, keys: keys, clock: W.clock(W.midway, mark: W.expires)), .clockRolledBack)
      expectEqual(failure(token, keys: []), .noVerifyingKey)
      // The same key id with another public key.
      var swapped = keys
      swapped[0].publicKey = RealKey("lease-other").pub
      expectEqual(failure(token, keys: swapped), .noVerifyingKey)
    }

    @Test func `one flipped bit in the payload or the signature fails`() throws {
      let (token, keys) = try fixture()
      let parts = token.split(separator: ".").map(String.init)
      var payload = try unwrap(DiscoveryEncoding.base64URLDecode(parts[0]))
      payload[payload.count / 2] ^= 0x01
      expectEqual(failure(DiscoveryEncoding.base64URLEncode(payload) + "." + parts[1], keys: keys), .noVerifyingKey)
      var signature = try unwrap(DiscoveryEncoding.base64URLDecode(parts[1]))
      signature[10] ^= 0x01
      expectEqual(failure(parts[0] + "." + DiscoveryEncoding.base64URLEncode(signature), keys: keys), .noVerifyingKey)
    }

    @Test func `a real key pair: retired verifies, a key not in the set does not`() {
      let old = RealKey("lease-old")
      let new = RealKey("lease-new")
      let token = realToken(W.payload(keyID: "key_old"), key: old)
      let retired = W.key("key_old", pub: old.pub, status: "retired", notAfter: W.midway)
      let active = W.key("key_new", pub: new.pub, notBefore: W.midway)
      expectNil(failure(token, keys: [active, retired]))
      expectEqual(failure(token, keys: [active]), .noVerifyingKey)
      // Signed by new while claiming old: the signature verifies only under new.
      expectEqual(failure(realToken(W.payload(keyID: "key_old"), key: new), keys: [retired, active]), .keyMismatch)
    }
  }
#endif
