import Foundation
import MECONReaderAPI

/// One contact or channel write made from the Backend's screens, kept by the account model
/// so it keeps its `Idempotency-Key` while the user moves around the app.
///
/// A write goes through the Backend to the identity's Companion; it never goes over the
/// app's own Bluetooth link. An accepted write is not done: only `applied` reads as done.
/// After an answer that proves nothing (a 5xx, a timeout, an unreadable answer) the only
/// follow-up is the same request with the same key, and only when the user asks.
///
/// A channel key or invite in the request is held only while the request may have to be
/// posted again, and is never printed: `description`, `debugDescription` and the mirror
/// leave it out.
struct BackendWrite: Identifiable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  enum Request: Equatable {
    case addContact(ContactSource)
    case removeContact(contactID: String)
    case joinChannel(ChannelSource)
    case leaveChannel(channelID: String)

    var kind: DeviceWriteKind {
      switch self {
      case .addContact: .contactAdd
      case .removeContact: .contactRemove
      case .joinChannel: .channelAdd
      case .leaveChannel: .channelLeave
      }
    }

    /// The target's id when the request names it.
    var targetID: String? {
      switch self {
      case let .addContact(.contact(id)): id
      case let .removeContact(id), let .leaveChannel(id): id
      case let .joinChannel(.catalogue(id)): id
      case .addContact, .joinChannel: nil
      }
    }
  }

  enum Phase: Equatable {
    /// The request is on its way.
    case submitting
    /// No answer that proves either way: the Backend may have the write. Never posted
    /// again by itself.
    case notConfirmed
    /// The Backend definitely refused it; nothing was changed.
    case refused(BackendWriteRefusal)
    /// The Backend has the write; its status says what the Companion did.
    case accepted(DeviceWrite)
  }

  /// How the write reads.
  enum Outcome: Equatable {
    case sending
    case notConfirmed
    case refused(BackendWriteRefusal)
    case queued
    case applied
    /// The Companion did not take it; the reason code when the Backend gave one.
    case failed(String?)
    /// A status this app does not know: neither done nor failed. Read it again.
    case unknown
  }

  /// The `Idempotency-Key`: chosen once, sent with every post of this write.
  let id: String
  let identityID: String
  let kind: DeviceWriteKind
  /// The target's name as the user saw it. Never a key or an invite.
  let title: String
  /// The target's id, when the request names it or once the Backend answered.
  private(set) var targetID: String?
  let createdAt: Date
  private(set) var phase: Phase
  /// The request, while it may have to be posted again; nil once the Backend answered.
  private(set) var request: Request?
  /// In discovery mode, the instance the write was first posted to; it is never posted to
  /// another. Nil in manual mode.
  let instance: String?

  init(id: String, identityID: String, request: Request, title: String, createdAt: Date = .now, instance: String? = nil) {
    self.id = id
    self.identityID = identityID
    kind = request.kind
    self.title = title
    targetID = request.targetID
    self.createdAt = createdAt
    phase = .submitting
    self.request = request
    self.instance = instance
  }

  /// A new, opaque `Idempotency-Key`.
  static func newKey() -> String {
    "idem_" + UUID().uuidString.lowercased()
  }

  /// Moves to `next`. Once the Backend has answered (accepted or refused) the request is
  /// dropped: nothing may post it again, and a channel key is held no longer.
  mutating func move(to next: Phase) {
    phase = next
    switch next {
    case let .accepted(write):
      request = nil
      targetID = write.target.id
    case .refused:
      request = nil
    case .submitting, .notConfirmed:
      break
    }
  }

  /// Marks a write whose answer has not come as not confirmed (at an endpoint switch).
  mutating func interrupt() {
    if phase == .submitting { phase = .notConfirmed }
  }

  var deviceWrite: DeviceWrite? {
    if case let .accepted(write) = phase { write } else { nil }
  }

  var outcome: Outcome {
    switch phase {
    case .submitting: .sending
    case .notConfirmed: .notConfirmed
    case let .refused(refusal): .refused(refusal)
    case let .accepted(write):
      switch write.status {
      case .queued: .queued
      case .applied: .applied
      case .failed: .failed(write.reasonCode)
      case .unknown: .unknown
      }
    }
  }

  /// Only an applied write is done.
  var isDone: Bool {
    outcome == .applied
  }

  /// Whether the Backend may still change the status, so it is worth reading again.
  var isOpen: Bool {
    if case let .accepted(write) = phase { !write.status.isFinal } else { false }
  }

  /// Whether "Try Again" may be offered: the same request with the same key.
  var canTryAgain: Bool {
    phase == .notConfirmed && request != nil
  }

  /// Whether "Check Again" may be offered: an accepted write still open.
  var canCheckAgain: Bool {
    isOpen
  }

  var description: String {
    "BackendWrite(\(id), \(kind.rawValue), identity: \(identityID), \(phase.summary))"
  }

  var debugDescription: String {
    description
  }

  /// `description` for the log, with every value that came from outside filtered.
  var logDescription: String {
    "BackendWrite(\(MeconLog.id(id)), \(kind.rawValue), identity: \(MeconLog.id(identityID)), \(phase.logName))"
  }

  /// What `dump` and debuggers show: no request, so no key or invite.
  var customMirror: Mirror {
    Mirror(self, children: ["id": id, "kind": kind.rawValue, "identityID": identityID, "phase": phase.summary],
           displayStyle: .struct)
  }
}

private extension BackendWrite.Phase {
  var logName: String {
    switch self {
    case .submitting: "submitting"
    case .notConfirmed: "not confirmed"
    case let .refused(refusal): "refused \(refusal.logName)"
    case let .accepted(write): "\(write.status.rawValue) \(MeconLog.id(write.id))"
    }
  }

  var summary: String {
    switch self {
    case .submitting: "submitting"
    case .notConfirmed: "not confirmed"
    case let .refused(refusal): "refused \(refusal)"
    case let .accepted(write): "\(write.status.rawValue) \(write.id)"
    }
  }
}

/// Why the Backend refused a contact or channel write, a label change or an invite. A
/// refusal is definite: nothing was changed.
enum BackendWriteRefusal: Equatable {
  case notOffered
  case identityReceiveOnly
  case identityDeviceAbsent
  case alreadyHeld
  case notHeld
  case alreadyMember
  case notMember
  case publicChannelFixed
  case notShareable
  case revisionConflict
  case invalidLink
  /// A 409 without one of the codes above: the key was used for another request.
  case keyReused
  /// Not found or not visible; an invite that expired or is used up.
  case notFound
  /// Not found for a write made as an identity: the identity may have changed.
  case identityChanged
  case notAllowed
  case invalidInput
  case rateLimited
  case signedOut
  /// Another definite refusal, with the Backend's code when it gave one.
  case other(String?)

  init(_ error: ReaderAPIError) {
    switch Self.code(of: error) {
    case "identity_receive_only": self = .identityReceiveOnly
    case "identity_device_absent": self = .identityDeviceAbsent
    case "already_held": self = .alreadyHeld
    case "not_held": self = .notHeld
    case "already_member": self = .alreadyMember
    case "not_member": self = .notMember
    case "public_channel_fixed": self = .publicChannelFixed
    case "channel_not_shareable": self = .notShareable
    case "revision_conflict": self = .revisionConflict
    case "invalid_link": self = .invalidLink
    default: self = Self.byStatus(error)
    }
  }

  private static func byStatus(_ error: ReaderAPIError) -> BackendWriteRefusal {
    switch error {
    case .unsupportedOperation: .notOffered
    case .conflict: .keyReused
    case .notFound: .notFound
    case .forbidden: .notAllowed
    case .invalidRequest, .invalidArgument, .overBudget: .invalidInput
    case .rateLimited: .rateLimited
    case .unauthenticated: .signedOut
    default: .other(code(of: error))
    }
  }

  /// The case, and the Backend's code only when it is shaped like one.
  var logName: String {
    switch self {
    case .notOffered: "not offered"
    case .identityReceiveOnly: "identity receive only"
    case .identityDeviceAbsent: "identity device absent"
    case .alreadyHeld: "already held"
    case .notHeld: "not held"
    case .alreadyMember: "already member"
    case .notMember: "not member"
    case .publicChannelFixed: "public channel fixed"
    case .notShareable: "not shareable"
    case .revisionConflict: "revision conflict"
    case .invalidLink: "invalid link"
    case .keyReused: "key reused"
    case .notFound: "not found"
    case .identityChanged: "identity changed"
    case .notAllowed: "not allowed"
    case .invalidInput: "invalid input"
    case .rateLimited: "rate limited"
    case .signedOut: "signed out"
    case let .other(code): "other code=\(MeconLog.id(code))"
    }
  }

  /// The code of the contract's error body, if the error carries one.
  static func code(of error: ReaderAPIError) -> String? {
    switch error {
    case let .unauthenticated(body), let .forbidden(body), let .notFound(body), let .gone(body), let .conflict(body),
         let .invalidRequest(body), let .server(_, body), let .unexpectedStatus(_, body), let .overBudget(_, _, body),
         let .rateLimited(_, body):
      body?.code
    case .decoding, .unsupportedOperation, .invalidArgument, .timeout, .transport, .insecureBaseURL, .limitExceeded:
      nil
    }
  }
}

/// The latest change of a contact's own label or favourite.
enum BackendContactEdit: Equatable {
  case saving
  case saved
  /// The Backend refused it; `revisionConflict` means it changed elsewhere: reload.
  case refused(BackendWriteRefusal)
  /// No answer that proves either way. Reload to see; nothing is sent again by itself.
  case notConfirmed
}

/// The latest invite created for a channel. Each creation mints another invite.
enum BackendChannelInvite: Equatable {
  case creating
  case created(ChannelInvite)
  case refused(BackendWriteRefusal)
  /// An invite may have been created; creating again makes another.
  case notConfirmed
}

/// The channel catalogue as last read.
enum BackendCatalogue: Equatable {
  case loading
  case loaded([ChannelCatalogueEntry])
  case failed
}

// MARK: How a write reads

extension BackendWrite {
  private typealias Strings = L10n.Settings.MeconBackend.Writes

  /// The change, by kind and the target's name: "Join Ops".
  var titleText: String {
    switch kind {
    case .contactAdd: Strings.Kind.addContact(title)
    case .contactRemove: Strings.Kind.removeContact(title)
    case .channelAdd: Strings.Kind.joinChannel(title)
    case .channelLeave: Strings.Kind.leaveChannel(title)
    }
  }

  /// The state. Only an applied write reads as done; an unknown state is not a failure.
  var statusText: String {
    switch outcome {
    case .sending: Strings.Status.sending
    case .notConfirmed: Strings.Status.notConfirmed
    case let .refused(refusal): refusal.text
    case .queued: Strings.Status.queued
    case .applied: Strings.Status.applied
    case .failed(nil): Strings.Status.failed
    case let .failed(code?): Strings.Status.failedReason(Self.reasonText(code))
    case .unknown: Strings.Status.unknown
    }
  }

  static func reasonText(_ code: String) -> String {
    switch code {
    case "device_full": Strings.Reason.deviceFull
    case "no_free_slot": Strings.Reason.noFreeSlot
    case "queue_expired": Strings.Reason.queueExpired
    default: code
    }
  }
}

extension BackendWriteRefusal {
  private typealias Strings = L10n.Settings.MeconBackend.Writes.Refused

  var text: String {
    switch self {
    case .notOffered: Strings.notOffered
    case .identityReceiveOnly: Strings.identityReceiveOnly
    case .identityDeviceAbsent: Strings.identityDeviceAbsent
    case .alreadyHeld: Strings.alreadyHeld
    case .notHeld: Strings.notHeld
    case .alreadyMember: Strings.alreadyMember
    case .notMember: Strings.notMember
    case .publicChannelFixed: Strings.publicChannelFixed
    case .notShareable: Strings.notShareable
    case .revisionConflict: Strings.revisionConflict
    case .invalidLink: Strings.invalidLink
    case .keyReused: Strings.keyReused
    case .notFound: Strings.notFound
    case .identityChanged: Strings.identityChanged
    case .notAllowed: Strings.notAllowed
    case .invalidInput: Strings.invalidInput
    case .rateLimited: Strings.rateLimited
    case .signedOut: Strings.signedOut
    case let .other(code?): Strings.other(code)
    case .other(nil): Strings.otherPlain
    }
  }
}
