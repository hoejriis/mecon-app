import Foundation
@testable import MECONReaderAPI
import Testing

@Suite(.timeLimit(.minutes(1))) struct LeaseVerifierTests {
  typealias W = LeaseWorld

  // MARK: Signature and keys

  @Test func `a lease signed by a held key verifies and carries its payload`() throws {
    let token = W.token(W.payload())
    let lease = try W.verifier.verify(token, keys: [W.key()], userID: W.alice, clock: W.clock()).get()
    expectEqual(lease.payload.leaseID, "lease_synthetic_1")
    expectEqual(lease.keyID, W.keyA)
    expectEqual(lease.token, token)
    expectEqual(lease.verifiedAt, W.midway)
  }

  @Test func `a payload changed after signing does not verify`() {
    let token = W.token(W.payload())
    let signature = token.split(separator: ".")[1]
    let other = DiscoveryEncoding.base64URLEncode(Array(jsonData(W.payload(user: "usr_synthetic_mallory"))))
    expectEqual(W.failure(other + "." + signature, user: "usr_synthetic_mallory"), .noVerifyingKey)
  }

  @Test func `a signature without the MECON-LEASE-1 context does not verify`() {
    expectEqual(W.failure(W.token(W.payload(), context: [])), .noVerifyingKey)
    expectEqual(W.failure(W.token(W.payload(), context: Array("MECON-LEASE-1".utf8))), .noVerifyingKey)
  }

  @Test func `a retired key still verifies the leases it signed`() {
    let retired = W.key(status: "retired", notAfter: W.date("2030-01-02T00:00:00Z"))
    expectNil(W.failure(W.token(W.payload()), keys: [W.key(W.keyB, pub: W.pubB), retired]))
  }

  @Test func `a revoked key is absent from the set, and its leases fail`() {
    expectEqual(W.failure(W.token(W.payload()), keys: [W.key(W.keyB, pub: W.pubB)]), .noVerifyingKey)
    expectEqual(W.failure(W.token(W.payload()), keys: []), .noVerifyingKey)
  }

  @Test func `a key with an unknown status or algorithm verifies nothing`() {
    expectEqual(W.failure(W.token(W.payload()), keys: [W.key(status: "revoked")]), .noVerifyingKey)
    expectEqual(W.failure(W.token(W.payload()), keys: [W.key(status: "")]), .noVerifyingKey)
    expectEqual(W.failure(W.token(W.payload()), keys: [W.key(algorithm: "Ed448")]), .noVerifyingKey)
  }

  @Test func `the payload must name the key whose signature verified`() {
    // Signed with A, claiming B: B is held but did not sign it.
    let token = W.token(W.payload(keyID: W.keyB))
    expectEqual(W.failure(token, keys: [W.key(), W.key(W.keyB, pub: W.pubB)]), .keyMismatch)
  }

  @Test func `issued_at must fall within the key's validity`() {
    let key = W.key(notBefore: W.issued, notAfter: W.issued)
    expectNil(W.failure(W.token(W.payload()), keys: [key]))
    let before = W.issued.addingTimeInterval(-1)
    expectEqual(W.failure(W.token(W.payload()), keys: [W.key(notBefore: W.issued.addingTimeInterval(1))]), .keyNotValidAtIssue)
    expectEqual(W.failure(W.token(W.payload()), keys: [W.key(notAfter: before)]), .keyNotValidAtIssue)
  }

  // MARK: User, version and lifetime

  @Test func `a lease for another user is refused`() {
    expectEqual(W.failure(W.token(W.payload()), user: "usr_synthetic_bob"), .wrongUser)
    expectEqual(W.failure(W.token(W.payload()), user: ""), .wrongUser)
  }

  @Test func `contract version must be 1 dot minor`() {
    expectNil(W.failure(W.token(W.payload(contractVersion: "1.12"))))
    for bad in ["2.0", "1.", "1", "1.x", "1.0.0", "11.0", " 1.0"] {
      expectEqual(W.failure(W.token(W.payload(contractVersion: bad))), .unsupportedContractVersion(bad), bad)
    }
  }

  @Test func `a lifetime of exactly 7 days is accepted, one second more is not`() {
    let week = W.issued.addingTimeInterval(604_800)
    expectNil(W.failure(W.token(W.payload(expiresAt: week))))
    expectEqual(W.failure(W.token(W.payload(expiresAt: week.addingTimeInterval(1)))), .lifetimeTooLong)
    expectEqual(W.failure(W.token(W.payload(expiresAt: W.date("2031-01-01T00:00:00Z")))), .lifetimeTooLong)
  }

  @Test func `a lease that expires at or before it was issued is refused`() {
    expectEqual(W.failure(W.token(W.payload(expiresAt: W.issued)), clock: W.clock(W.issued)), .nonPositiveLifetime)
    expectEqual(W.failure(W.token(W.payload(expiresAt: W.issued.addingTimeInterval(-60))), clock: W.clock(W.issued)), .nonPositiveLifetime)
    expectNil(W.failure(W.token(W.payload(expiresAt: W.issued.addingTimeInterval(1))), clock: W.clock(W.issued)))
  }

  // MARK: Trusted time

  @Test func `valid from the skew allowance before issued_at to expires_at exclusive`() {
    let token = W.token(W.payload())
    let allowance = LeaseVerifier.issuedAtSkew
    expectEqual(allowance, 60)
    expectEqual(W.failure(token, clock: W.clock(W.issued.addingTimeInterval(-allowance - 1))), .notYetValid)
    // A device clock up to the allowance behind the issuing Backend's.
    expectNil(W.failure(token, clock: W.clock(W.issued.addingTimeInterval(-allowance))))
    expectNil(W.failure(token, clock: W.clock(W.issued.addingTimeInterval(-1))))
    expectNil(W.failure(token, clock: W.clock(W.issued)))
    expectNil(W.failure(token, clock: W.clock(W.expires.addingTimeInterval(-1))))
    expectEqual(W.failure(token, clock: W.clock(W.expires)), .expired)
    expectEqual(W.failure(token, clock: W.clock(W.expires.addingTimeInterval(86400))), .expired)
  }

  @Test func `a clock earlier than the high-water mark fails closed`() {
    let token = W.token(W.payload())
    // The lease would be valid at the device time, but the device has seen a later time.
    expectEqual(W.failure(token, clock: W.clock(W.midway, mark: W.midway.addingTimeInterval(1))), .clockRolledBack)
    expectNil(W.failure(token, clock: W.clock(W.midway, mark: W.midway)))
    expectNil(W.failure(token, clock: W.clock(W.midway, mark: W.issued)))
    // A rollback is reported even when the rolled-back time is before issued_at.
    expectEqual(W.failure(token, clock: W.clock(W.issued.addingTimeInterval(-10), mark: W.midway)), .clockRolledBack)
  }

  @Test func `the high-water mark never moves back`() {
    expectEqual(W.clock(W.midway).nextHighWaterMark, W.midway)
    expectEqual(W.clock(W.midway, mark: W.issued).nextHighWaterMark, W.midway)
    expectEqual(W.clock(W.issued, mark: W.midway).nextHighWaterMark, W.midway)
    expectTrue(W.clock(W.issued, mark: W.midway).isRolledBack)
    expectFalse(W.clock(W.midway, mark: W.midway).isRolledBack)
    expectFalse(W.clock(W.midway).isRolledBack)
  }

  // MARK: Malformed input

  @Test func `malformed tokens are refused before any key is tried`() {
    let good = W.token(W.payload())
    let parts = good.split(separator: ".").map(String.init)
    let bad = [
      "", ".", parts[0], parts[0] + ".", "." + parts[1], good + "." + parts[1], parts[0] + "=." + parts[1],
      parts[0] + "." + parts[1] + "=", "+" + parts[0] + "." + parts[1],
      parts[0] + ". " + parts[1], String(repeating: "A", count: 16384) + "." + parts[1]
    ]
    for token in bad {
      expectEqual(W.failure(token), .malformedToken, String(token.prefix(40)))
    }
  }

  @Test func `a signed payload that is not a lease is refused`() {
    guard case .malformedPayload = W.failure(W.token(bytes: Array("not json".utf8))) else { return failTest("not json") }
    var missing = W.payload()
    missing.removeValue(forKey: "channels")
    guard case .malformedPayload = W.failure(W.token(missing)) else { return failTest("missing channels") }
    guard case .malformedPayload = W.failure(W.token(W.payload(extra: ["issued_at": "yesterday"]))) else { return failTest("bad time") }
  }

  @Test func `unknown payload members are ignored`() {
    expectNil(W.failure(W.token(W.payload(extra: ["future_field": ["x": 1]]))))
  }

  // MARK: Scope

  @Test func `scope queries answer for identity, operation, device and channel`() throws {
    let lease = try W.verifier.verify(W.token(W.payload(operations: ["receive", "send.direct"])), keys: [W.key()], userID: W.alice, clock: W.clock()).get()
    expectTrue(lease.permits(.receive, identity: W.identity))
    expectTrue(lease.permits(.sendDirect, identity: W.identity))
    expectFalse(lease.permits(.sendChannel, identity: W.identity))
    expectFalse(lease.permits(.receive, identity: "idn_synthetic_other"))
    expectTrue(lease.includesDevice(W.device))
    expectFalse(lease.includesDevice("dev_synthetic_other"))
    expectTrue(lease.includesChannel(W.channel))
    expectFalse(lease.includesChannel("chn_synthetic_other"))
    expectTrue(lease.permitsAnySend)
  }

  @Test func `an unknown operation is never permitted, even when listed`() throws {
    let lease = try W.verifier.verify(W.token(W.payload(operations: ["receive", "send.broadcast"])), keys: [W.key()], userID: W.alice, clock: W.clock()).get()
    expectFalse(lease.permits(operationNamed: "send.broadcast", identity: W.identity))
    expectFalse(lease.permits(operationNamed: "", identity: W.identity))
    expectTrue(lease.permits(operationNamed: "receive", identity: W.identity))
    expectFalse(lease.permitsAnySend)
  }

  @Test func `authorize refuses each missing piece with its own reason`() {
    let token = W.token(W.payload(operations: ["receive", "send.direct"]))
    func decide(_ action: LeaseAction, clock: LeaseClock = W.clock()) -> LeaseAuthorization {
      W.verifier.authorize(action, token: token, keys: [W.key()], userID: W.alice, clock: clock)
    }
    let direct = LeaseAction(operation: .sendDirect, identityID: W.identity, deviceID: W.device)
    expectTrue(decide(direct).isPermitted)
    expectEqual(decide(LeaseAction(operation: .sendDirect, identityID: "idn_synthetic_x", deviceID: W.device)), .refused(.identityNotCovered))
    expectEqual(decide(LeaseAction(operation: .sendChannel, identityID: W.identity, deviceID: W.device, channelID: W.channel)), .refused(.operationNotGranted))
    expectEqual(decide(LeaseAction(operation: .sendDirect, identityID: W.identity, deviceID: "dev_synthetic_x")), .refused(.deviceNotCovered))
    expectEqual(decide(LeaseAction(operation: .receive, identityID: W.identity, deviceID: W.device, channelID: "chn_synthetic_x")), .refused(.channelNotCovered))
    expectTrue(decide(LeaseAction(operation: .receive, identityID: W.identity, deviceID: W.device, channelID: W.channel)).isPermitted)
    expectEqual(decide(direct, clock: W.clock(W.expires)), .refused(.invalidLease(.expired)))
    expectEqual(decide(direct, clock: W.clock(W.midway, mark: W.expires)), .refused(.invalidLease(.clockRolledBack)))
  }

  @Test func `a channel send needs a listed channel`() {
    let token = W.token(W.payload())
    func decide(_ channel: String?) -> LeaseAuthorization {
      W.verifier.authorize(LeaseAction(operation: .sendChannel, identityID: W.identity, deviceID: W.device, channelID: channel),
                           token: token, keys: [W.key()], userID: W.alice, clock: W.clock())
    }
    expectTrue(decide(W.channel).isPermitted)
    expectEqual(decide(nil), .refused(.channelRequired))
    expectEqual(decide("chn_synthetic_x"), .refused(.channelNotCovered))
  }

  // MARK: Models

  @Test func `a lease key needs not_after present, null or a time`() throws {
    var object: [String: Any] = [
      "key_id": "k", "algorithm": "Ed25519", "public_key": W.pubA, "status": "active", "not_before": "2030-01-01T00:00:00Z", "not_after": NSNull()
    ]
    try expectNil(JSONDecoder().decode(LeaseKey.self, from: jsonData(object)).notAfter)
    object["not_after"] = "2030-02-01T00:00:00Z"
    try expectNotNil(JSONDecoder().decode(LeaseKey.self, from: jsonData(object)).notAfter)
    object["not_after"] = "later"
    try expectThrows(JSONDecoder().decode(LeaseKey.self, from: jsonData(object)))
    // Without it a retired key would read as one that still signs.
    object.removeValue(forKey: "not_after")
    try expectThrows(JSONDecoder().decode(LeaseKey.self, from: jsonData(object)))
  }

  @Test func `the vendored fixtures decode`() throws {
    let issued = try JSONDecoder().decode(LeaseIssued.self, from: Contract.fixture("lease-issued"))
    expectEqual(issued.expiresAt.date, W.expires)
    let keys = try JSONDecoder().decode(LeaseKeyList.self, from: Contract.fixture("lease-keys"))
    expectEqual(keys.keys.map(\.keyID), ["key_synthetic_test_only_1"])
    expectTrue(keys.keys[0].isUsable)
    let roundTrip = try JSONDecoder().decode(LeaseKeyList.self, from: JSONEncoder().encode(keys))
    expectEqual(roundTrip, keys)
  }
}
