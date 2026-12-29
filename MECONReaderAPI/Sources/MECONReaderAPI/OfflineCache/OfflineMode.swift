import Foundation

// Offline mode (Issue 51, slice 3): when no trusted Backend endpoint answers, the app reads the
// unlocked cache, and sends through a directly connected Companion only under a valid lease.
// Everything here is pure; `OfflineCache` applies it to a scope's stored lease and contents.

/// What the app already knows about reaching its Backend. Each signal comes from work the app
/// does anyway (the session read, the event stream's reconnects, endpoint discovery's choice),
/// so detecting offline mode needs no polling of its own.
public struct BackendReachability: Sendable, Equatable {
  /// An endpoint is configured or a Deployment is joined. Without one the app is standalone
  /// MeshCore and never offline.
  public var hasBackend: Bool
  /// The last session read got no usable answer (`ReaderAccount.sessionUnreachable`).
  public var sessionUnreachable: Bool
  /// The read-only sync's status; nil when no sync runs.
  public var sync: SyncStatus?
  /// A joined Deployment whose endpoint discovery currently chooses no endpoint.
  public var discoveryWithoutEndpoint: Bool

  public init(hasBackend: Bool, sessionUnreachable: Bool = false, sync: SyncStatus? = nil,
              discoveryWithoutEndpoint: Bool = false) {
    self.hasBackend = hasBackend
    self.sessionUnreachable = sessionUnreachable
    self.sync = sync
    self.discoveryWithoutEndpoint = discoveryWithoutEndpoint
  }
}

/// Decides when the app is offline: no trusted Backend endpoint answers.
public enum OfflineDetector {
  /// The event stream's consecutive failed reconnects before the app counts as offline, so one
  /// dropped connection that comes straight back does not switch modes.
  public static let reconnectAttemptsBeforeOffline = 2

  public static func isOffline(_ reachability: BackendReachability) -> Bool {
    guard reachability.hasBackend else { return false }
    switch reachability.sync {
    case .live, .connecting, .loading, .reloading:
      // A session read answered and the sync is running.
      return false
    case let .reconnecting(attempt, _):
      return attempt >= reconnectAttemptsBeforeOffline
    case let .ended(.failed(error)):
      return isUnreachable(error)
    case .ended:
      // Signed out, revoked or another account: the Backend answered.
      return false
    case nil:
      return reachability.sessionUnreachable || reachability.discoveryWithoutEndpoint
    }
  }

  /// Whether an error means no endpoint answered usefully, rather than an answer refusing.
  public static func isUnreachable(_ error: ReaderAPIError) -> Bool {
    switch error {
    case .transport, .timeout, .server: true
    default: false
    }
  }
}

/// An offline action through the connected Companion.
public enum OfflineOperation: Sendable, Equatable {
  case send
  case receive
}

/// Why an offline action is not permitted. The app shows it, and keeps the text as a draft.
public enum OfflineSendBlock: Sendable, Equatable {
  /// The cache has not been unlocked for offline use.
  case locked
  /// The conversation is not in the cache.
  case conversationUnknown
  /// The conversation's identity is not in the cache.
  case identityUnknown
  /// No Backend device holds the identity, so no lease can name one for it.
  case identityWithoutDevice
  /// The Backend does not permit the direct path for the identity.
  case directNotPermitted
  /// No lease is held: the Backend never issued one, or it was purged.
  case noLease
  /// The lease refused: expired, clock rolled back, bad signature, or the identity, operation,
  /// device or channel is not covered.
  case lease(LeaseRefusal)
  /// No Companion is connected.
  case noCompanion
  /// The identity's key prefix is too short to tell which Companion holds it.
  case identityKeyTooShort
  /// The connected Companion does not hold the conversation's identity.
  case companionNotIdentity
}

/// What an offline action may do.
public enum OfflineDecision: Sendable, Equatable {
  /// Permitted through the connected Companion, for exactly this action.
  case permitted(LeaseAction)
  /// Not permitted; a send keeps its text as a draft.
  case blocked(OfflineSendBlock)

  public var isPermitted: Bool {
    if case .permitted = self { true } else { false }
  }

  public var block: OfflineSendBlock? {
    if case let .blocked(block) = self { block } else { nil }
  }
}

/// The offline gate: a send or receive through the connected Companion needs both a lease that
/// authorizes it now (`LeaseVerifier.authorize`: signature, user, expiry, trusted time,
/// identity, operation, device, channel) and a Companion that holds the conversation's identity.
/// Anything less blocks. No offline action ever goes through the Backend.
public enum OfflineGate {
  /// The shortest identity key prefix trusted to tell a Companion apart: three bytes.
  public static let minimumIdentityPrefixDigits = LocalMapping.minimumPrefixDigits

  /// The lease action for `operation` in `conversation` as `identity`.
  public static func action(_ operation: OfflineOperation, conversation: CachedConversation,
                            identity: CachedIdentity, deviceID: String) -> LeaseAction {
    let channel = conversation.targetKind == .channel ? conversation.targetID : nil
    switch operation {
    case .send:
      return LeaseAction(operation: channel == nil ? .sendDirect : .sendChannel, identityID: identity.id,
                         deviceID: deviceID, channelID: channel)
    case .receive:
      return LeaseAction(operation: .receive, identityID: identity.id, deviceID: deviceID, channelID: channel)
    }
  }

  /// - Parameters:
  ///   - authorize: checks an action against the held lease at trusted time; nil when no
  ///     lease is held.
  public static func decide(_ operation: OfflineOperation, conversation: CachedConversation?,
                            identities: [CachedIdentity], companionPublicKey: Data?,
                            authorize: (LeaseAction) -> LeaseAuthorization?) -> OfflineDecision {
    guard let conversation else { return .blocked(.conversationUnknown) }
    guard let identity = identities.first(where: { $0.id == conversation.identityID }) else {
      return .blocked(.identityUnknown)
    }
    guard let deviceID = identity.deviceID else { return .blocked(.identityWithoutDevice) }
    guard identity.directPermitted else { return .blocked(.directNotPermitted) }
    let action = action(operation, conversation: conversation, identity: identity, deviceID: deviceID)
    switch authorize(action) {
    case nil: return .blocked(.noLease)
    case let .refused(refusal)?: return .blocked(.lease(refusal))
    case .permitted?: break
    }
    guard let key = companionPublicKey else { return .blocked(.noCompanion) }
    let prefix = identity.publicKeyPrefix.lowercased()
    guard prefix.count >= minimumIdentityPrefixDigits else { return .blocked(.identityKeyTooShort) }
    guard hex(key).hasPrefix(prefix) else { return .blocked(.companionNotIdentity) }
    return .permitted(action)
  }

  static func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }
}

/// Where an offline send attempt stands. Stored as the raw value in `CachedAttempt.state`.
public enum OfflineAttemptState: String, Sendable, Equatable, CaseIterable {
  /// Recorded before the Companion was asked; the answer has not come yet.
  case sending
  /// The Companion took it for transmission.
  case sent
  /// The Companion refused it before transmitting; nothing was sent.
  case failed
  /// No answer that proves either way: it may have been transmitted. Never sent again by itself.
  case notConfirmed = "not_confirmed"

  /// The state to show for a stored attempt. A stored `sending` that the app is not working on
  /// now was cut off (the app ended mid-send), so it may have gone out: not confirmed. An
  /// unknown word is shown as not confirmed too.
  public static func shown(_ stored: String, inFlight: Bool) -> OfflineAttemptState {
    guard let state = OfflineAttemptState(rawValue: stored) else { return .notConfirmed }
    if state == .sending, !inFlight { return .notConfirmed }
    return state
  }
}

/// What the Companion did with one offline send.
public enum OfflineTransmitOutcome: Sendable, Equatable {
  case sent
  /// Refused before it reached the radio; nothing was transmitted.
  case failed
  /// No answer that proves either way.
  case notConfirmed

  var attemptState: OfflineAttemptState {
    switch self {
    case .sent: .sent
    case .failed: .failed
    case .notConfirmed: .notConfirmed
    }
  }
}

/// What `OfflineCache.sendOffline` came to.
public enum OfflineSendResult: Sendable, Equatable {
  /// Not sent and nothing was transmitted; the text stays a draft.
  case blocked(OfflineSendBlock)
  /// An attempt with this id is already recorded: it is never transmitted again.
  case alreadyAttempted
  /// Transmitted once through the Companion (or refused by it), with the recorded state.
  case attempted(OfflineAttemptState)
}
