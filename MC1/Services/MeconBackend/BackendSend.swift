import Foundation
import MC1Services
import MECONReaderAPI
import MeshCore

/// The path a send from a MECON Backend conversation takes. It is decided before Send
/// and shown in the composer, so a send never takes a path the user did not see.
enum BackendSendRoute: Equatable {
  /// The connected Companion holds the conversation's identity, so it sends, to the one
  /// device contact or channel slot the conversation's target maps to. The Backend does
  /// not send in this case.
  case direct(LocalDestination)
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
    /// No connected Companion holds the identity, and the Backend does not offer sending.
    case noDevice
    /// The connected Companion holds the identity, but the target does not map to exactly
    /// one of its contacts or channels. The Backend is not used in its place.
    case localUnmapped(LocalMappingRefusal)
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
  ///   - localMapping: the target mapped on that Companion; nil while it is being read.
  static func decide(identity: Identity?, canSend: Bool, hasExtensions: Bool,
                     options: SendOptions?, companionPublicKey: Data?,
                     localMapping: LocalMapping? = nil) -> BackendSendRoute {
    guard let identity else { return .unavailable(.noIdentity) }
    if let key = companionPublicKey, holds(key, identity), identity.paths?.direct != .notPermitted {
      // The Companion takes precedence: an unmapped target refuses, never the Backend.
      switch localMapping {
      case let .mapped(destination)?: return .direct(destination)
      case let .refused(reason)?: return .unavailable(.localUnmapped(reason))
      case nil: return .pending
      }
    }
    guard canSend else { return .unavailable(companionPublicKey == nil ? .noDevice : .notOffered) }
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
  /// The path the send took; chosen once, before Send, and never changed.
  enum Path: Equatable {
    case backend
    /// Through the connected Companion, over Bluetooth or Wi-Fi.
    case local(LocalDestination)
  }

  enum Phase: Equatable {
    /// The request is on its way.
    case submitting
    /// No answer that proves either way: the attempt may exist. Never resent by itself.
    case notConfirmed
    /// The Backend definitely refused it; no attempt exists.
    case refused(Refusal)
    /// The Backend has the attempt.
    case accepted(SendAttempt)
    /// The connected Companion took the send for transmission. `record` is the Backend's
    /// record of the report, once it has one.
    case sentLocally(LocalSendRecord?)
    /// The connected Companion refused it before transmitting; nothing was sent.
    case failedLocally
  }

  enum Refusal: Equatable {
    case overBudget(usedBytes: Int?, maxBytes: Int?)
    case notAllowed
    case rateLimited
    case conflict
    case signedOut
    /// The region scope is not offered for this send; no other scope is used instead.
    case scopeUnavailable
    /// The identity or the target is no longer the account's (for example revoked).
    case gone
    /// Not found when posted: the device's identity may have changed.
    case identityChanged
    case other
  }

  let conversationID: String
  let targetKind: Target.Kind
  let request: SendRequest
  let createdAt: Date
  var phase: Phase
  var path: Path = .backend
  /// In discovery mode, the instance the send was first posted to: it is never posted to
  /// another. Nil in manual mode, where there is one endpoint.
  var instance: String?

  var id: String {
    request.clientAttemptID
  }

  /// The Backend's attempt id, once accepted.
  var attemptID: String? {
    if case let .accepted(attempt) = phase { attempt.id } else { nil }
  }

  /// The Backend's record of a local send, once reported.
  var record: LocalSendRecord? {
    if case let .sentLocally(record?) = phase { record } else { nil }
  }

  var isLocal: Bool {
    if case .local = path { true } else { false }
  }

  /// Whether the Backend may still change the status, so it is worth reading again.
  var isOpen: Bool {
    switch phase {
    case .submitting: true
    case .notConfirmed: !isLocal
    case .refused, .sentLocally, .failedLocally: false
    case let .accepted(attempt): !attempt.status.isFinal
    }
  }

  /// Whether "check again" may be offered: an unconfirmed Backend send, or an accepted
  /// one still open. Checking an unconfirmed send posts the same request again. A local
  /// send is never offered it: repeating it would transmit again.
  var canCheckAgain: Bool {
    switch phase {
    case .notConfirmed: !isLocal
    case .accepted: isOpen
    case .submitting, .refused, .sentLocally, .failedLocally: false
    }
  }

  /// The sends to list after the history: those the history does not hold yet. A send
  /// the history holds (its message carries the attempt id) shows its status on that
  /// message instead, so a send is never listed twice.
  static func pending(_ items: [BackendOutgoing], history: [MECONReaderAPI.Message]) -> [BackendOutgoing] {
    let held = Set(history.compactMap(\.attemptID))
    let messages = Set(history.map(\.messageID))
    return items.filter { item in
      if let attemptID = item.attemptID { return !held.contains(attemptID) }
      // A reported local send is listed under the record's id, or, when the Backend had
      // already observed it, under the message it linked the record to.
      if let record = item.record {
        return !held.contains(record.id) && !(record.messageID.map(messages.contains) ?? false)
      }
      return true
    }
  }

  /// The send in `items` that `message` records, if any.
  static func send(for message: MECONReaderAPI.Message, in items: [BackendOutgoing]) -> BackendOutgoing? {
    items.first { item in
      if let attemptID = message.attemptID, attemptID == item.attemptID || attemptID == item.record?.id {
        return true
      }
      return item.record?.messageID == message.messageID
    }
  }

  static func refusal(for error: ReaderAPIError) -> Refusal {
    switch error {
    case let .overBudget(budget, used, _): .overBudget(usedBytes: used, maxBytes: budget?.maxBytes)
    case .forbidden, .unsupportedOperation: .notAllowed
    case let .invalidRequest(body) where body?.code == "scope_not_available": .scopeUnavailable
    case .notFound: .gone
    case .rateLimited: .rateLimited
    case .conflict: .conflict
    case .unauthenticated: .signedOut
    default: .other
    }
  }
}

/// Sends one text through the connected Companion; it is called once per send.
typealias LocalTransmit = @Sendable (String, LocalDestination) async -> LocalSendOutcome

/// What a send through the connected Companion ended in.
enum LocalSendOutcome: Equatable {
  /// The Companion took it for transmission.
  case sent
  /// Refused before it reached the radio; nothing was transmitted.
  case failed
  /// No answer that proves either way (for example the link dropped mid-send). It may
  /// have been transmitted, so it is never sent again by itself.
  case notConfirmed

  var logName: String {
    switch self {
    case .sent: "sent"
    case .failed: "failed"
    case .notConfirmed: "notConfirmed"
    }
  }

  /// Reads an error of the upstream send services. Only errors raised before the radio
  /// had the command, or the radio's own refusal, are failures; anything else may have
  /// been transmitted.
  static func classify(_ error: any Error) -> LocalSendOutcome {
    switch error {
    case let error as MessageServiceError:
      switch error {
      case .notConnected, .contactNotFound, .channelNotFound, .invalidRecipient, .messageTooLong,
           .channelDataUnsupported: .failed
      case let .sessionError(mesh): classify(mesh)
      case .sendFailed, .persistenceError: .notConfirmed
      }
    case let error as MeshCoreError:
      switch error {
      case .deviceError, .contactNotFound, .dataTooLarge, .invalidInput: .failed
      default: .notConfirmed
      }
    default: .notConfirmed
    }
  }

  /// The status a report to the Backend states. A failure is not reported: no message
  /// was sent, and the Backend records only sends the device made.
  var reportStatus: LocalSendReport.Status? {
    switch self {
    case .sent: .transmitted
    case .notConfirmed: .unknown
    case .failed: nil
    }
  }
}

/// The connected Companion's side of a local send: its tables as the mapping reads them,
/// and the one call to the upstream send services.
enum BackendLocalSend {
  /// The configured channel slots, with the hash the device derives from each key. A slot
  /// with no key is not a channel and is left out.
  static func deviceChannels(_ channels: [ChannelDTO]) -> [DeviceChannelSlot] {
    channels
      .filter { !$0.secret.isEmpty && !$0.secret.allSatisfy { $0 == 0 } }
      .map { DeviceChannelSlot(slot: $0.index, name: $0.name, hash: ChannelCrypto.channelHash(for: $0.secret)) }
  }

  /// Maps the conversation's target on the device's current tables; nil while its contact is
  /// not among those read so far.
  static func mapping(_ target: Target, snapshot: ReadSnapshot, contacts: [ContactDTO],
                      channels: [ChannelDTO]) -> LocalMapping? {
    LocalMapping.map(target, in: snapshot,
                     deviceContactKeys: contacts.map(\.publicKey), deviceChannels: deviceChannels(channels))
  }

  /// Reads the device's tables and maps the target; nil when they cannot be read, or while the
  /// target's contact is not among those read so far.
  static func mapping(_ target: Target, snapshot: ReadSnapshot, store: PersistenceStore,
                      radioID: UUID) async -> LocalMapping? {
    do {
      let contacts = try await store.fetchContacts(radioID: radioID)
      let channels = try await store.fetchChannels(radioID: radioID)
      return mapping(target, snapshot: snapshot, contacts: contacts, channels: channels)
    } catch {
      MeconLog.backend.warning("device tables not read for mapping \(MeconLog.describe(error))")
      return nil
    }
  }

  /// Offline: maps a kept conversation's target on the device's current tables, from the
  /// contacts and channels kept for the account; nil when the tables cannot be read.
  static func offlineMapping(_ conversation: CachedConversation, contents: OfflineCacheContents,
                             store: PersistenceStore, radioID: UUID) async -> LocalMapping? {
    do {
      let contacts = try await store.fetchContacts(radioID: radioID)
      let channels = try await store.fetchChannels(radioID: radioID)
      return LocalMapping.map(conversation, contacts: contents.contacts ?? [], channels: contents.channels ?? [],
                              deviceContactKeys: contacts.map(\.publicKey), deviceChannels: deviceChannels(channels))
    } catch {
      return nil
    }
  }

  /// What the Companion holds for the mapped contact or channel: its latest page of messages
  /// from the app's own radio store, as the radio conversation shows it.
  static func stored(at destination: LocalDestination, store: PersistenceStore, radioID: UUID) async -> [MessageDTO] {
    do {
      switch destination {
      case let .contact(publicKey):
        guard let contact = try await store.fetchContact(radioID: radioID, publicKey: publicKey) else { return [] }
        return try await store.fetchMessages(contactID: contact.id, limit: 50, offset: 0)
      case let .channel(slot):
        return try await store.fetchMessages(radioID: radioID, channelIndex: slot, limit: 50, offset: 0)
      }
    } catch {
      return []
    }
  }

  /// Offline: what the Companion received in the mapped contact or channel after `since`,
  /// oldest first. Read from the app's own radio store, as the radio conversation shows it.
  static func receivedOffline(at destination: LocalDestination, since: Date?, store: PersistenceStore,
                              radioID: UUID) async -> [MessageDTO] {
    await stored(at: destination, store: store, radioID: radioID)
      .filter { message in message.direction == .incoming && (since.map { message.createdAt > $0 } ?? true) }
      .sorted { $0.createdAt < $1.createdAt }
  }

  /// The report's link for the connection in use. The contract names Bluetooth and USB
  /// only, so a send over Wi-Fi is not reported.
  static func link(_ transport: TransportType?) -> LocalSendReport.LocalPath? {
    transport == .bluetooth ? .ble : nil
  }

  /// Sends once through the upstream services, as a send from the radio conversation
  /// would, and reads the result. Nothing here sends again.
  static func transmit(_ text: String, to destination: LocalDestination, messageService: MessageService,
                       store: PersistenceStore, radioID: UUID) async -> LocalSendOutcome {
    switch destination {
    case let .contact(publicKey):
      // The contact is read before anything reaches the radio; not finding it sends nothing.
      guard let contact = try? await store.fetchContact(radioID: radioID, publicKey: publicKey) else { return .failed }
      do {
        _ = try await messageService.sendDirectMessage(text: text, to: contact)
        return .sent
      } catch {
        MeconLog.backend.warning("local transmit failed \(MeconLog.describe(error))")
        return LocalSendOutcome.classify(error)
      }
    case let .channel(slot):
      do {
        _ = try await messageService.sendChannelMessage(text: text, channelIndex: slot, radioID: radioID)
        return .sent
      } catch {
        MeconLog.backend.warning("local transmit failed \(MeconLog.describe(error))")
        return LocalSendOutcome.classify(error)
      }
    }
  }
}
