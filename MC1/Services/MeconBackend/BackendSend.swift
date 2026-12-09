import Foundation
import MC1Services
import MECONReaderAPI

/// The path a send from a MECON Backend conversation takes. It is decided before Send
/// and shown in the composer, so a send never takes a path the user did not see.
enum BackendSendRoute: Equatable {
  /// The connected Companion holds the conversation's identity, so the radio
  /// conversation is the path. The Backend composer does not send in this case.
  case direct
  /// Through the Backend. `options` is nil when the Backend does not serve the chat
  /// send extensions; then the byte budget is not known and the Backend refuses a
  /// too-long text (a definite refusal: nothing is sent).
  case backend(SendOptions?)
  case unavailable(Reason)
  /// Not decided yet: the send options are still loading.
  case pending

  enum Reason: Equatable {
    /// The account no longer has the conversation's identity (for example revoked).
    case noIdentity
    /// The Backend session does not offer sending.
    case notOffered
    case receiveOnly
    /// The Companion that holds the identity is not reachable by the Backend.
    case deviceAbsent
    /// The Backend path is unavailable, with the Backend's reason code when given.
    case backendUnavailable(String?)
  }

  /// Decides the route. It never picks another identity than the conversation's own.
  ///
  /// - Parameters:
  ///   - identity: the conversation's identity in the account's snapshot, nil if gone.
  ///   - canSend: the session's `send` capability is available.
  ///   - hasExtensions: the session's `send_extensions` capability is available.
  ///   - options: `GET /send-options` for this identity and target; nil while loading
  ///     (or always, without the extensions).
  ///   - companionPublicKey: the connected Companion's own public key, if one is connected.
  static func decide(identity: Identity?, canSend: Bool, hasExtensions: Bool,
                     options: SendOptions?, companionPublicKey: Data?) -> BackendSendRoute {
    guard let identity else { return .unavailable(.noIdentity) }
    if let key = companionPublicKey, holds(key, identity), identity.paths?.direct != .notPermitted {
      return .direct
    }
    guard canSend else { return .unavailable(.notOffered) }
    guard identity.canSend else { return .unavailable(.receiveOnly) }
    if let reason = reason(identity.sendAuthorization) { return .unavailable(reason) }
    guard hasExtensions else {
      return identity.paths?.backend == .unavailable ? .unavailable(.backendUnavailable(nil)) : .backend(nil)
    }
    guard let options else { return .pending }
    if let reason = reason(options.sendAuthorization) { return .unavailable(reason) }
    guard options.paths.backend.isAvailable else {
      return .unavailable(.backendUnavailable(options.paths.backend.reason))
    }
    guard options.budget != nil else { return .unavailable(.receiveOnly) }
    return .backend(options)
  }

  /// Whether `key` is the identity's own key, by the identity's public-key prefix.
  static func holds(_ key: Data, _ identity: Identity) -> Bool {
    let prefix = identity.publicKeyPrefix.lowercased()
    return !prefix.isEmpty && key.hexString.hasPrefix(prefix)
  }

  private static func reason(_ authorization: Identity.SendAuthorization?) -> Reason? {
    switch authorization {
    case .receiveOnly: .receiveOnly
    case .deviceAbsent: .deviceAbsent
    case .authorized, nil: nil
    }
  }

  private static func reason(_ authorization: SendOptions.Authorization) -> Reason? {
    switch authorization {
    case .receiveOnly: .receiveOnly
    case .deviceAbsent: .deviceAbsent
    case .authorized: nil
    }
  }
}

/// One send from a Backend conversation, kept by the account model so it outlives the
/// view that started it. `request` never changes: repeating a send repeats it exactly
/// (same attempt id, same text, same scope), which the Backend deduplicates.
struct BackendOutgoing: Identifiable, Equatable {
  enum Phase: Equatable {
    /// The request is on its way.
    case submitting
    /// No answer that proves either way: the attempt may exist. Never resent by itself.
    case notConfirmed
    /// The Backend definitely refused it; no attempt exists.
    case refused(Refusal)
    /// The Backend has the attempt.
    case accepted(SendAttempt)
  }

  enum Refusal: Equatable {
    case overBudget(usedBytes: Int?, maxBytes: Int?)
    case notAllowed
    case rateLimited
    case conflict
    case signedOut
    case other
  }

  let conversationID: String
  let targetKind: Target.Kind
  let request: SendRequest
  let createdAt: Date
  var phase: Phase

  var id: String {
    request.clientAttemptID
  }

  /// The Backend's attempt id, once accepted.
  var attemptID: String? {
    if case let .accepted(attempt) = phase { attempt.id } else { nil }
  }

  /// Whether the Backend may still change the status, so it is worth reading again.
  var isOpen: Bool {
    switch phase {
    case .submitting, .notConfirmed: true
    case .refused: false
    case let .accepted(attempt): !attempt.status.isFinal
    }
  }

  /// Whether "check again" may be offered: an unconfirmed send, or an accepted one
  /// still open. Checking an unconfirmed send posts the same request again.
  var canCheckAgain: Bool {
    switch phase {
    case .notConfirmed: true
    case .accepted: isOpen
    case .submitting, .refused: false
    }
  }

  /// The sends to list after the history: those the history does not hold yet. A send
  /// the history holds (its message carries the attempt id) shows its status on that
  /// message instead, so a send is never listed twice.
  static func pending(_ items: [BackendOutgoing], history: [MECONReaderAPI.Message]) -> [BackendOutgoing] {
    let held = Set(history.compactMap(\.attemptID))
    return items.filter { item in item.attemptID.map { !held.contains($0) } ?? true }
  }

  static func refusal(for error: ReaderAPIError) -> Refusal {
    switch error {
    case let .overBudget(budget, used, _): .overBudget(usedBytes: used, maxBytes: budget?.maxBytes)
    case .forbidden, .unsupportedOperation: .notAllowed
    case .rateLimited: .rateLimited
    case .conflict: .conflict
    case .unauthenticated: .signedOut
    default: .other
    }
  }
}
