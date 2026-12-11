import Foundation

// Merges what the connected Companion gave the app with the Backend's history of one
// conversation into one timeline. Pure: no I/O, no clock, no MeshCore types.
//
// The rules (Issue #7, approved design):
// - A local copy joins a Backend message only when the account, the identity and the
//   destination are the same, and only on a reliable native correlation: the Backend's
//   own link to a local-send record (`message_id`, `attempt_id`) or the same native
//   packet hash. Never on text, sender or time.
// - A Companion not assigned to a MECON identity stays standalone; its messages are
//   never part of a MECON conversation.
// - Local messages from before the integration point are not imported.
// - A send whose outcome is not known is shown as not confirmed. Nothing here sends.

/// The one conversation a timeline is built for.
public struct ReconciliationKey: Sendable, Equatable {
  /// The signed-in user on one Backend host or Deployment.
  public var account: AccountScope
  /// The caller's own identity in the conversation.
  public var identityID: String
  /// The contact or channel the conversation is with.
  public var destination: Target

  public init(account: AccountScope, identityID: String, destination: Target) {
    self.account = account
    self.identityID = identityID
    self.destination = destination
  }
}

/// Whose Companion produced a local message.
public enum CompanionAuthority: Sendable, Equatable {
  /// Not assigned to a MECON identity: ordinary standalone MeshCore use, never merged.
  case unassigned
  /// Holds `identityID`, which the Backend of `account` lists for the signed-in user.
  case assigned(account: AccountScope, identityID: String)
}

/// The radio evidence of one local reception, as the Companion reported it.
public struct LocalPathEvidence: Sendable, Equatable {
  /// The encoded path length the frame carried.
  public var pathLength: UInt8
  /// The hops, as hex, when the app correlated the frame with a raw packet.
  public var hops: [String]
  public var snr: Double?

  public init(pathLength: UInt8, hops: [String] = [], snr: Double? = nil) {
    self.pathLength = pathLength
    self.hops = hops
    self.snr = snr
  }
}

/// A local send and what the Backend recorded of it.
public struct LocalSendOutcome: Sendable, Equatable {
  /// What the device reported.
  public var status: LocalSendReport.Status
  /// `LocalSendRecord.id`, once the Backend recorded the report.
  public var recordID: String?
  /// `LocalSendRecord.message_id`: the one history message the record is.
  public var messageID: String?

  public init(status: LocalSendReport.Status, recordID: String? = nil, messageID: String? = nil) {
    self.status = status
    self.recordID = recordID
    self.messageID = messageID
  }
}

/// One message as the connected Companion gave it: received by it, or sent through it.
public struct LocalReception: Sendable, Equatable {
  /// The app's own stable id for this copy.
  public var localID: String
  public var authority: CompanionAuthority
  /// The Backend target the local contact or channel maps to; nil when it maps to none.
  public var destination: Target?
  public var direction: Message.Direction
  public var text: String
  public var senderLabel: String?
  /// When the app received it, or sent it.
  public var receivedAt: Date
  /// The sender's own clock. Shown as evidence; never a correlation key.
  public var senderTimestamp: Date?
  /// The native packet hash, 16 hex digits in either case, when the app knows it.
  public var packetHash: String?
  public var path: LocalPathEvidence?
  /// Set on a message this app sent through the Companion.
  public var send: LocalSendOutcome?

  public init(localID: String, authority: CompanionAuthority, destination: Target?, direction: Message.Direction,
              text: String, senderLabel: String? = nil, receivedAt: Date, senderTimestamp: Date? = nil,
              packetHash: String? = nil, path: LocalPathEvidence? = nil, send: LocalSendOutcome? = nil) {
    self.localID = localID
    self.authority = authority
    self.destination = destination
    self.direction = direction
    self.text = text
    self.senderLabel = senderLabel
    self.receivedAt = receivedAt
    self.senderTimestamp = senderTimestamp
    self.packetHash = packetHash
    self.path = path
    self.send = send
  }
}

/// The Backend's history of one conversation, read for one account.
public struct BackendHistory: Sendable, Equatable {
  public var account: AccountScope
  public var conversation: Conversation
  public var messages: [Message]

  public init(account: AccountScope, conversation: Conversation, messages: [Message]) {
    self.account = account
    self.conversation = conversation
    self.messages = messages
  }
}

/// How a local copy was found to be the same message as another copy.
public enum Correlation: String, Sendable, Equatable, Comparable {
  /// The local-send record's `message_id` names the Backend message.
  case recordMessageID
  /// The Backend message's `attempt_id` is the local-send record's id.
  case recordAttemptID
  /// Both copies carry the same native packet hash.
  case packetHash

  public static func < (lhs: Correlation, rhs: Correlation) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

/// One copy's evidence of a message.
public struct ReceptionEvidence: Sendable, Equatable {
  public enum Source: Sendable, Equatable {
    /// The Backend's history, with its `source_path`.
    case backend(Message.SourcePath)
    /// The connected Companion, with its local id.
    case companion(localID: String)
  }

  public var source: Source
  public var at: Date
  public var path: LocalPathEvidence?
  /// The Backend's `heard.count`, on a message it transmitted.
  public var heardCount: Int?

  public init(source: Source, at: Date, path: LocalPathEvidence? = nil, heardCount: Int? = nil) {
    self.source = source
    self.at = at
    self.path = path
    self.heardCount = heardCount
  }
}

/// What the timeline shows about a message.
public enum ReconciledState: Sendable, Hashable {
  case received
  /// Transmitted, by the device's report or because the Backend lists it.
  case sent
  /// The recipient acknowledged it.
  case acknowledged
  /// The outcome is not known. Never shown as failed, never sent again.
  case notConfirmed
  /// The device reported that it did not go out.
  case failed
}

/// One message in the merged timeline, with every copy's evidence.
public struct TimelineEntry: Sendable, Equatable, Identifiable {
  /// `backend:<message_id>` when the Backend lists it, otherwise `local:<local id>` of its
  /// first copy. Stable across runs over the same inputs.
  public var id: String
  public var direction: Message.Direction
  public var text: String
  public var senderLabel: String?
  /// The Backend's `observed_at` when it lists the message, otherwise the first local copy.
  public var at: Date
  public var backendMessageID: String?
  public var localIDs: [String]
  /// The normalised (uppercase) packet hash, when any copy carries one.
  public var packetHash: String?
  /// How local copies were joined; empty when the entry has one copy.
  public var correlations: [Correlation]
  public var state: ReconciledState
  public var evidence: [ReceptionEvidence]
}

/// Why an input is not in the timeline.
public enum ExclusionReason: Sendable, Equatable {
  /// The Companion is not assigned to a MECON identity: standalone traffic.
  case unassignedCompanion
  /// The Companion's identity is in another account.
  case otherAccount
  /// The Companion holds another identity than the conversation's.
  case otherIdentity
  /// The local message is for another contact or channel, or maps to none.
  case otherDestination
  /// The local message is older than the integration point; history is not imported.
  case beforeIntegration
  /// The Backend history was read for another account, identity or destination.
  case backendOtherConversation
  /// The message is filed under another conversation than the history's.
  case backendMessageOtherConversation
}

public struct Exclusion: Sendable, Equatable {
  public enum Item: Sendable, Equatable {
    case local(String)
    case backend(String)
  }

  public var item: Item
  public var reason: ExclusionReason
}

/// The merged timeline, oldest first, and what was left out with the reason.
public struct ReconciledTimeline: Sendable, Equatable {
  public var entries: [TimelineEntry]
  public var exclusions: [Exclusion]
}

public enum ConversationReconciler {
  /// Normalises a native packet hash to 16 uppercase hex digits; anything else is no hash.
  public static func normalisedPacketHash(_ hash: String?) -> String? {
    guard let hash, hash.count == 16 else { return nil }
    let upper = hash.uppercased()
    let hex = Set("0123456789ABCDEF")
    return upper.allSatisfy { hex.contains($0) } ? upper : nil
  }

  /// Builds the timeline of `key`'s conversation.
  ///
  /// - Parameters:
  ///   - integratedAt: When this account was linked on this device. Local messages
  ///     received or sent before it are not imported.
  ///   - backend: The Backend's history of the conversation, if read.
  ///   - local: Local messages; those not eligible are listed as exclusions.
  ///
  /// The result depends only on the inputs as sets: their order does not matter, and
  /// running it again with the same inputs gives the same timeline. When an id appears
  /// twice in one input, the later copy is used.
  public static func reconcile(key: ReconciliationKey, integratedAt: Date, backend: BackendHistory?,
                               local: [LocalReception]) -> ReconciledTimeline {
    var exclusions: [Exclusion] = []
    var entries: [Builder] = []

    if let backend {
      if eligible(backend, for: key) {
        for message in latest(backend.messages, id: \.messageID).sorted(by: backendOrder) {
          guard message.conversationID == backend.conversation.id else {
            exclusions.append(Exclusion(item: .backend(message.messageID), reason: .backendMessageOtherConversation))
            continue
          }
          let mergeable = (message.identityID ?? backend.conversation.identityID) == key.identityID
          entries.append(Builder(message: message, mergeable: mergeable))
        }
      } else {
        for message in latest(backend.messages, id: \.messageID) {
          exclusions.append(Exclusion(item: .backend(message.messageID), reason: .backendOtherConversation))
        }
      }
    }

    for reception in latest(local, id: \.localID).sorted(by: localOrder) {
      if let reason = exclusionReason(reception, key: key, integratedAt: integratedAt) {
        exclusions.append(Exclusion(item: .local(reception.localID), reason: reason))
        continue
      }
      if let (index, correlation) = match(reception, in: entries) {
        entries[index].add(reception, correlation: correlation)
      } else {
        entries.append(Builder(reception: reception))
      }
    }

    let built = entries.map(\.entry).sorted { ($0.at, $0.id) < ($1.at, $1.id) }
    return ReconciledTimeline(entries: built, exclusions: exclusions.sorted { "\($0.item)" < "\($1.item)" })
  }

  // MARK: Eligibility

  static func eligible(_ backend: BackendHistory, for key: ReconciliationKey) -> Bool {
    backend.account == key.account
      && backend.conversation.identityID == key.identityID
      && backend.conversation.target == key.destination
  }

  static func exclusionReason(_ reception: LocalReception, key: ReconciliationKey, integratedAt: Date) -> ExclusionReason? {
    guard case let .assigned(account, identityID) = reception.authority else { return .unassignedCompanion }
    if account != key.account { return .otherAccount }
    if identityID != key.identityID { return .otherIdentity }
    if reception.destination != key.destination { return .otherDestination }
    if reception.receivedAt < integratedAt { return .beforeIntegration }
    return nil
  }

  // MARK: Correlation

  /// The one entry `reception` is the same message as, by the strongest key that names
  /// exactly one entry. A key that names several entries proves nothing.
  static func match(_ reception: LocalReception, in entries: [Builder]) -> (Int, Correlation)? {
    let candidates = entries.indices.filter { entries[$0].mergeable && entries[$0].direction == reception.direction }
    func only(_ test: (Builder) -> Bool) -> Int? {
      let found = candidates.filter { test(entries[$0]) }
      return found.count == 1 ? found[0] : nil
    }
    if let messageID = reception.send?.messageID, let index = only({ $0.backendMessageID == messageID }) {
      return (index, .recordMessageID)
    }
    if let recordID = reception.send?.recordID, let index = only({ $0.backendAttemptID == recordID }) {
      return (index, .recordAttemptID)
    }
    if let hash = normalisedPacketHash(reception.packetHash), let index = only({ $0.packetHash == hash }) {
      return (index, .packetHash)
    }
    return nil
  }

  // MARK: Ordering

  static func latest<T>(_ items: [T], id: KeyPath<T, String>) -> [T] {
    var byID: [String: T] = [:]
    for item in items {
      byID[item[keyPath: id]] = item
    }
    return Array(byID.values)
  }

  static func backendOrder(_ a: Message, _ b: Message) -> Bool {
    (a.observedAt.date, a.messageID) < (b.observedAt.date, b.messageID)
  }

  static func localOrder(_ a: LocalReception, _ b: LocalReception) -> Bool {
    (a.receivedAt, a.localID) < (b.receivedAt, b.localID)
  }

  // MARK: Building entries

  struct Builder {
    var entry: TimelineEntry
    var mergeable: Bool
    var backendAttemptID: String?

    var backendMessageID: String? {
      entry.backendMessageID
    }

    var direction: Message.Direction {
      entry.direction
    }

    var packetHash: String? {
      entry.packetHash
    }

    init(message: Message, mergeable: Bool) {
      self.mergeable = mergeable
      backendAttemptID = message.attemptID
      entry = TimelineEntry(
        id: "backend:\(message.messageID)", direction: message.direction, text: message.content.text,
        senderLabel: message.senderLabel, at: message.observedAt.date, backendMessageID: message.messageID,
        localIDs: [], packetHash: ConversationReconciler.normalisedPacketHash(message.packetHash), correlations: [],
        state: message.direction == .inbound ? .received : .sent,
        evidence: [ReceptionEvidence(source: .backend(message.sourcePath), at: message.observedAt.date,
                                     heardCount: message.heard?.count)]
      )
    }

    init(reception: LocalReception) {
      mergeable = true
      entry = TimelineEntry(
        id: "local:\(reception.localID)", direction: reception.direction, text: reception.text,
        senderLabel: reception.senderLabel, at: reception.receivedAt, backendMessageID: nil,
        localIDs: [reception.localID], packetHash: ConversationReconciler.normalisedPacketHash(reception.packetHash),
        correlations: [], state: Self.state(of: reception),
        evidence: [Self.evidence(reception)]
      )
    }

    mutating func add(_ reception: LocalReception, correlation: Correlation) {
      entry.localIDs.append(reception.localID)
      entry.evidence.append(Self.evidence(reception))
      if !entry.correlations.contains(correlation) {
        entry.correlations.append(correlation)
        entry.correlations.sort()
      }
      if entry.packetHash == nil { entry.packetHash = ConversationReconciler.normalisedPacketHash(reception.packetHash) }
      entry.state = Self.stronger(entry.state, Self.state(of: reception))
    }

    static func evidence(_ reception: LocalReception) -> ReceptionEvidence {
      ReceptionEvidence(source: .companion(localID: reception.localID), at: reception.receivedAt, path: reception.path)
    }

    static func state(of reception: LocalReception) -> ReconciledState {
      guard reception.direction == .outbound else { return .received }
      switch reception.send?.status {
      case .acked: return .acknowledged
      case .transmitted: return .sent
      case .failed: return .failed
      case .timedOut, .unknown, nil: return .notConfirmed
      }
    }

    /// Joined copies are one transmission, so the best evidence of it holds: an
    /// acknowledgement beats a transmission, which beats an unknown outcome.
    static func stronger(_ a: ReconciledState, _ b: ReconciledState) -> ReconciledState {
      let rank: [ReconciledState: Int] = [.failed: 0, .notConfirmed: 1, .received: 2, .sent: 3, .acknowledged: 4]
      return (rank[a] ?? 0) >= (rank[b] ?? 0) ? a : b
    }
  }
}
