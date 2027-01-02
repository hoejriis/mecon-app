import Foundation
import MECONReaderAPI

/// One offer to assign a device to the signed-in account, and the user's answer to it.
///
/// An answer keeps its `Idempotency-Key`. After an answer that proves nothing (a 5xx, a
/// timeout, an unreadable answer) the only follow-up is the same request with the same key,
/// and only when the user asks.
struct BackendOffer: Identifiable, Equatable {
  enum Choice: String {
    case accept, decline
  }

  enum Phase: Equatable {
    case submitting
    /// No answer that proves either way: the Backend may have it.
    case notConfirmed
    /// The Backend definitely refused it; nothing was changed.
    case refused(BackendOfferRefusal)
    case done
  }

  struct Answer: Equatable {
    let choice: Choice
    let key: String
    /// In discovery mode, the instance the answer was first posted to; it is never posted to
    /// another, which cannot deduplicate it. Nil in manual mode.
    let instance: String?
    var phase: Phase
  }

  /// The offer's own id, which the Backend is asked with.
  let offer: AssignmentOffer
  /// The id it is listed under: with the instance too when the offer's id is its instance's
  /// own, so an answer kept for one instance is never taken for another's offer.
  let id: String
  var answer: Answer?

  init(offer: AssignmentOffer, idInstance: String? = nil) {
    self.offer = offer
    id = idInstance.map { "\($0)/\(offer.id)" } ?? offer.id
  }

  /// Under way or not confirmed: nothing else may be asked about the offer meanwhile.
  var isOpen: Bool {
    switch answer?.phase {
    case .submitting, .notConfirmed: true
    case .refused, .done, nil: false
    }
  }

  var canDecline: Bool {
    switch answer?.phase {
    case nil: true
    case let .refused(refusal): !refusal.endsOffer
    case .submitting, .notConfirmed, .done: false
    }
  }

  /// Not once the offerer may no longer assign the device: the contract leaves a decline only.
  var canAccept: Bool {
    canDecline && answer?.phase != .refused(.offer(.authorityLost))
  }

  /// Whether "Try Again" may be offered: the same answer with the same key.
  var canTryAgain: Bool {
    answer?.phase == .notConfirmed
  }

  /// Marks an answer still under way as not confirmed (at an endpoint switch).
  mutating func interrupt() {
    if answer?.phase == .submitting { answer?.phase = .notConfirmed }
  }
}

/// Why the Backend refused an answer to an offer. A refusal is definite: nothing was changed.
enum BackendOfferRefusal: Equatable {
  case offer(AssignmentOfferRefusal)
  case notFound
  case notOffered
  case other(BackendWriteRefusal)

  init(_ error: ReaderAPIError) {
    if let refusal = error.assignmentOfferRefusal, refusal != .keyReused {
      self = .offer(refusal)
      return
    }
    switch error {
    case .notFound: self = .notFound
    case .unsupportedOperation: self = .notOffered
    default: self = .other(BackendWriteRefusal(error))
    }
  }

  /// Whether the offer's own state says what became of it. Any other refusal of a repeated
  /// answer (signed out, rate limited) says nothing of the first one, which may have been taken.
  var settlesRepeat: Bool {
    switch self {
    case .offer, .notFound, .other(.keyReused): true
    case .notOffered, .other: false
    }
  }

  /// The offer takes no further answer.
  var endsOffer: Bool {
    switch self {
    case .offer(.expired), .offer(.answered), .offer(.withdrawn), .notFound, .notOffered: true
    case .offer(.authorityLost), .offer(.deviceAssigned), .offer(.keyReused), .other: false
    }
  }
}

// MARK: How an offer reads

extension BackendOffer {
  private typealias Strings = L10n.Settings.MeconBackend.Offers

  /// Nil until the user answers.
  var statusText: String? {
    switch answer?.phase {
    case nil: nil
    case .submitting: L10n.Settings.MeconBackend.Writes.Status.sending
    case .notConfirmed: L10n.Settings.MeconBackend.Writes.Status.notConfirmed
    case let .refused(refusal): refusal.text
    case .done: answer?.choice == .accept ? Strings.accepted : Strings.declined
    }
  }
}

extension BackendOfferRefusal {
  private typealias Strings = L10n.Settings.MeconBackend.Offers.Refused

  var text: String {
    switch self {
    case .offer(.expired): Strings.expired
    case .offer(.answered): Strings.answered
    case .offer(.withdrawn): Strings.withdrawn
    case .offer(.authorityLost): Strings.authorityLost
    case .offer(.deviceAssigned): Strings.deviceAssigned
    case .offer(.keyReused): BackendWriteRefusal.keyReused.text
    case .notFound: Strings.notFound
    case .notOffered: Strings.notOffered
    case let .other(refusal): refusal.text
    }
  }
}

extension MECONReaderAPI.Device.Role {
  private typealias Strings = L10n.Settings.MeconBackend.Devices.Role

  var text: String {
    switch self {
    case .companion: Strings.companion
    case .repeater: Strings.repeater
    case .roomServer: Strings.roomServer
    case .unknown: Strings.unknown
    }
  }
}
