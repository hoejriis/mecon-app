import Foundation
import MC1Services
import MECONReaderAPI

/// When an account was linked on this device, kept per account (user and Deployment or
/// host). Local messages from before it never enter a MECON conversation. It is not a
/// credential. Signing out forgets it, so a later sign-in is a new link.
struct BackendIntegrationStore {
  static let keyPrefix = "meconBackend.integratedAt."
  let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  static func key(_ scope: OfflineCacheScope) -> String {
    keyPrefix + scope.namespace + "|" + scope.userID
  }

  func integratedAt(_ scope: OfflineCacheScope) -> Date? {
    defaults.object(forKey: Self.key(scope)) as? Date
  }

  /// Records `now` as the link time unless one is kept already; returns the kept time.
  @discardableResult
  func recordIfFirst(_ scope: OfflineCacheScope, now: Date) -> Date {
    if let kept = integratedAt(scope) { return kept }
    defaults.set(now, forKey: Self.key(scope))
    return now
  }

  func forget(_ scope: OfflineCacheScope) {
    defaults.removeObject(forKey: Self.key(scope))
  }
}

/// Builds the reconciler's inputs from the app's own data. No decision about merging is
/// made here: eligibility and correlation stay in `ConversationReconciler`.
enum BackendReconciliation {
  /// The Companion's authority: assigned only when it is connected, the account lists the
  /// conversation's identity, and the Companion's key starts with that identity's key prefix of at least six hex digits.
  static func authority(companionKey: Data?, identity: Identity?, account: AccountScope) -> CompanionAuthority {
    guard let companionKey, let identity, BackendSendRoute.holds(companionKey, identity),
          identity.publicKeyPrefix.count >= LocalMapping.minimumPrefixDigits
    else { return .unassigned }
    return .assigned(account: account, identityID: identity.id)
  }

  /// What the Companion received in the mapped contact or channel, as reconciler inputs.
  /// Only received messages: the app's own sends are shown from their send state and the
  /// Backend's record of them. `target` is the conversation's target when it maps to the
  /// Companion's contact or channel, else nil.
  static func receptions(_ messages: [MessageDTO], authority: CompanionAuthority, target: Target?) -> [LocalReception] {
    messages.filter { $0.direction == .incoming }.map { message in
      LocalReception(
        localID: message.id.uuidString, authority: authority, destination: target, direction: .inbound,
        text: message.text, senderLabel: message.senderNodeName, receivedAt: message.createdAt,
        senderTimestamp: message.senderTimestamp.map { Date(timeIntervalSince1970: TimeInterval($0)) },
        packetHash: message.readerPacketHash,
        path: LocalPathEvidence(pathLength: message.pathLength, snr: message.snr)
      )
    }
  }

  /// The conversation's timeline. Nil until an integration time is known: without one
  /// nothing local can be imported, and the caller shows the Backend history alone.
  static func timeline(conversation: MECONReaderAPI.Conversation, account: AccountScope, integratedAt: Date?,
                       history: [MECONReaderAPI.Message], authority: CompanionAuthority, mapping: LocalMapping?,
                       local: [MessageDTO]) -> ReconciledTimeline {
    let key = ReconciliationKey(account: account, identityID: conversation.identityID, destination: conversation.target)
    let target = mapping?.destination == nil ? nil : conversation.target
    // No integration time: an unreachable cut-off, so no local message qualifies.
    let cutOff = integratedAt ?? .distantFuture
    return ConversationReconciler.reconcile(
      key: key, integratedAt: cutOff,
      backend: BackendHistory(account: account, conversation: conversation, messages: history),
      local: receptions(local, authority: authority, target: target)
    )
  }
}
