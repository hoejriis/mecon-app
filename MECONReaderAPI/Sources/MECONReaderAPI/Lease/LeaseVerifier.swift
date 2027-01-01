import Foundation

/// The signature check a lease needs: Ed25519 by a base64url public key (43 characters) over
/// raw bytes. The same shape as discovery's, so `Ed25519DiscoveryVerifier` (CryptoKit, Apple
/// platforms only) is the production implementation; a build without CryptoKit has none, and
/// so cannot accept any lease, rather than a weak check.
public typealias LeaseSignatureVerifier = DiscoveryVerifier

/// Why a lease is not valid now. Any of these means: no offline outbound action.
public enum LeaseFailure: Error, Sendable, Equatable {
  /// Not `payload.signature` in base64url, empty, or longer than the contract allows.
  case malformedToken
  /// No usable key in the held set verifies the signature. A revoked key is absent from the
  /// set, so every lease it signed ends here.
  case noVerifyingKey
  /// The signature verified but the payload is not a `LeasePayload`.
  case malformedPayload(String)
  /// The payload names another `key_id` than the key whose signature verified.
  case keyMismatch
  /// `issued_at` lies outside the verifying key's `not_before`...`not_after`.
  case keyNotValidAtIssue
  /// `contract_version` is not `1.<minor>`.
  case unsupportedContractVersion(String)
  /// The lease was issued to another user than the one signed in.
  case wrongUser
  /// `expires_at` is not after `issued_at`.
  case nonPositiveLifetime
  /// `expires_at` is more than 7 days after `issued_at`.
  case lifetimeTooLong
  /// The device clock is earlier than the latest trusted time already seen.
  case clockRolledBack
  /// Trusted time is more than `LeaseVerifier.issuedAtSkew` before `issued_at`.
  case notYetValid
  /// Trusted time is at or after `expires_at`.
  case expired
}

/// Trusted time for a lease check: the device clock, refused when it reads earlier than the
/// latest time already trusted (a persisted high-water mark). The package keeps no state:
/// the caller stores `nextHighWaterMark` after each reading and passes it back next time.
public struct LeaseClock: Sendable, Equatable {
  public var deviceNow: Date
  /// The latest trusted time seen before; nil on first use.
  public var highWaterMark: Date?

  public init(deviceNow: Date, highWaterMark: Date?) {
    self.deviceNow = deviceNow
    self.highWaterMark = highWaterMark
  }

  /// Whether the device clock went back past a time already trusted.
  public var isRolledBack: Bool {
    guard let highWaterMark else { return false }
    return deviceNow < highWaterMark
  }

  /// The trusted time, or `clockRolledBack`.
  public var trustedNow: Result<Date, LeaseFailure> {
    isRolledBack ? .failure(.clockRolledBack) : .success(deviceNow)
  }

  /// The mark to persist after this reading. It never moves back, so a rolled-back clock
  /// stays refused until it again reads at least the mark.
  public var nextHighWaterMark: Date {
    guard let highWaterMark else { return deviceNow }
    return max(deviceNow, highWaterMark)
  }
}

/// A lease whose signature, key, user, lifetime and time checked out at `verifiedAt`.
/// It says nothing about any later time: verify again (or use `LeaseVerifier.authorize`)
/// before each outbound action.
public struct VerifiedLease: Sendable, Equatable {
  public let payload: LeasePayload
  public let token: String
  /// The key whose signature verified.
  public let keyID: String
  public let verifiedAt: Date

  /// Whether `operation` is granted for `identity`.
  public func permits(_ operation: LeaseOperation, identity: String) -> Bool {
    payload.identities.contains { $0.identityID == identity && $0.operations.contains(operation.rawValue) }
  }

  /// Whether the operation named `name` is granted for `identity`. A name outside the
  /// contract's set is never permitted, even when the lease lists it.
  public func permits(operationNamed name: String, identity: String) -> Bool {
    guard let operation = LeaseOperation(rawValue: name) else { return false }
    return permits(operation, identity: identity)
  }

  public func includesIdentity(_ id: String) -> Bool {
    payload.identities.contains { $0.identityID == id }
  }

  public func includesDevice(_ id: String) -> Bool {
    payload.devices.contains(id)
  }

  public func includesChannel(_ id: String) -> Bool {
    payload.channels.contains(id)
  }

  /// Whether any identity may send. False for a lease issued while sending was switched off.
  public var permitsAnySend: Bool {
    payload.identities.contains { grant in
      grant.operations.contains { LeaseOperation(rawValue: $0)?.isSend == true }
    }
  }
}

/// One offline action to authorize against a lease.
public struct LeaseAction: Sendable, Equatable {
  public var operation: LeaseOperation
  public var identityID: String
  /// The locally connected device the action goes through.
  public var deviceID: String
  /// The channel, for `sendChannel` (required) or a channel receive.
  public var channelID: String?

  public init(operation: LeaseOperation, identityID: String, deviceID: String, channelID: String? = nil) {
    self.operation = operation
    self.identityID = identityID
    self.deviceID = deviceID
    self.channelID = channelID
  }
}

/// Why an offline action is refused.
public enum LeaseRefusal: Error, Sendable, Equatable {
  case invalidLease(LeaseFailure)
  case identityNotCovered
  case operationNotGranted
  case deviceNotCovered
  case channelNotCovered
  /// A channel send named no channel.
  case channelRequired
}

public enum LeaseAuthorization: Sendable, Equatable {
  case permitted(VerifiedLease)
  case refused(LeaseRefusal)

  public var isPermitted: Bool {
    if case .permitted = self { return true }
    return false
  }
}

/// Verifies Reader API v1 leases offline against a held key set. Pure: no clock, network or
/// storage of its own.
public struct LeaseVerifier: Sendable {
  /// 7 days, the longest lifetime a lease may have.
  public static let maximumLifetime: TimeInterval = 604_800
  /// How far trusted time may be before `issued_at` and the lease still counts as begun: a
  /// device clock a little behind the Backend's that issued it. `expires_at` has no allowance,
  /// so a lease never lasts longer for it, and the high-water mark still never moves back.
  public static let issuedAtSkew: TimeInterval = 60
  /// The contract's `LeaseToken` `maxLength`.
  public static let maximumTokenLength = 16384
  /// `MECON-LEASE-1` and one 0x00 byte: prefixed to the payload bytes before signing.
  public static let signingContext: [UInt8] = Array("MECON-LEASE-1".utf8) + [0]

  private let signatureVerifier: any LeaseSignatureVerifier

  public init(signatureVerifier: any LeaseSignatureVerifier) {
    self.signatureVerifier = signatureVerifier
  }

  #if canImport(CryptoKit)
    /// Ed25519 from CryptoKit.
    public init() {
      self.init(signatureVerifier: Ed25519DiscoveryVerifier())
    }
  #endif

  /// Checks `token` for `userID` at the clock's trusted time. The signature is checked over
  /// the bytes received, before they are parsed.
  public func verify(_ token: String, keys: [LeaseKey], userID: String, clock: LeaseClock) -> Result<VerifiedLease, LeaseFailure> {
    guard let (payloadBytes, signature) = Self.split(token) else { return .failure(.malformedToken) }
    let message = Self.signingContext + payloadBytes
    guard let key = keys.first(where: { $0.isUsable && signatureVerifier.verify(signature: signature, publicKey: $0.publicKey, message: message) })
    else { return .failure(.noVerifyingKey) }

    let payload: LeasePayload
    do {
      payload = try JSONDecoder().decode(LeasePayload.self, from: Data(payloadBytes))
    } catch let error as DecodingError {
      return .failure(.malformedPayload(ReaderAPIClient.describe(error)))
    } catch {
      return .failure(.malformedPayload(String(describing: error)))
    }

    guard payload.keyID == key.keyID else { return .failure(.keyMismatch) }
    let issued = payload.issuedAt.date
    let expires = payload.expiresAt.date
    guard issued >= key.notBefore.date, key.notAfter.map({ issued <= $0.date }) ?? true else { return .failure(.keyNotValidAtIssue) }
    guard Self.isSupported(contractVersion: payload.contractVersion) else {
      return .failure(.unsupportedContractVersion(payload.contractVersion))
    }
    guard payload.userID == userID else { return .failure(.wrongUser) }
    let lifetime = expires.timeIntervalSince(issued)
    guard lifetime > 0 else { return .failure(.nonPositiveLifetime) }
    guard lifetime <= Self.maximumLifetime else { return .failure(.lifetimeTooLong) }

    let now: Date
    switch clock.trustedNow {
    case let .success(date): now = date
    case let .failure(failure): return .failure(failure)
    }
    guard now >= issued.addingTimeInterval(-Self.issuedAtSkew) else { return .failure(.notYetValid) }
    guard now < expires else { return .failure(.expired) }
    return .success(VerifiedLease(payload: payload, token: token, keyID: key.keyID, verifiedAt: now))
  }

  /// Verifies the lease and checks that it covers `action`. Fails closed: anything short of a
  /// valid lease naming the identity, operation, device and (where given) channel refuses.
  public func authorize(_ action: LeaseAction, token: String, keys: [LeaseKey], userID: String, clock: LeaseClock) -> LeaseAuthorization {
    let lease: VerifiedLease
    switch verify(token, keys: keys, userID: userID, clock: clock) {
    case let .success(verified): lease = verified
    case let .failure(failure): return .refused(.invalidLease(failure))
    }
    guard lease.includesIdentity(action.identityID) else { return .refused(.identityNotCovered) }
    guard lease.permits(action.operation, identity: action.identityID) else { return .refused(.operationNotGranted) }
    guard lease.includesDevice(action.deviceID) else { return .refused(.deviceNotCovered) }
    if action.operation == .sendChannel, action.channelID == nil { return .refused(.channelRequired) }
    if let channel = action.channelID, !lease.includesChannel(channel) { return .refused(.channelNotCovered) }
    return .permitted(lease)
  }

  /// The decoded payload bytes and the signature text of a compact `payload.signature` token.
  static func split(_ token: String) -> ([UInt8], String)? {
    guard token.utf8.count <= maximumTokenLength else { return nil }
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
          let payload = DiscoveryEncoding.base64URLDecode(String(parts[0])),
          DiscoveryEncoding.base64URLDecode(String(parts[1])) != nil
    else { return nil }
    return (payload, String(parts[1]))
  }

  /// `^1\.[0-9]+$`.
  static func isSupported(contractVersion: String) -> Bool {
    guard contractVersion.hasPrefix("1.") else { return false }
    let minor = contractVersion.utf8.dropFirst(2)
    return !minor.isEmpty && minor.allSatisfy { (48...57).contains($0) }
  }
}
