import MC1Services
import MECONReaderAPI
import SwiftUI

/// The composer of a MECON Backend conversation. It sends only as the conversation's own
/// identity, and only after showing the path the send takes. A connected Companion that
/// holds the identity sends, to the one contact or channel slot the target maps to; with
/// no unique match it refuses, and the Backend is not used instead. Otherwise it sends
/// through the Backend: with the chat send extensions it shows the byte budget and the
/// region scope, never widens the scope without asking, and never uses another scope
/// when the chosen one is not offered.
struct BackendComposer: View {
  private typealias Strings = L10n.Chats.Chats.Backend.Send
  @Environment(\.appState) private var appState
  let model: MeconBackendModel
  let conversation: MECONReaderAPI.Conversation

  /// The draft, kept by the model so it outlives this view and an endpoint switch.
  private var text: String {
    model.draft(for: conversation.id)
  }

  private var draft: Binding<String> {
    Binding(get: { model.draft(for: conversation.id) }, set: { model.setDraft($0, for: conversation.id) })
  }

  @State private var scopeID: String?
  @State private var options: SendOptions?
  @State private var optionsFailed = false
  @State private var widerScope: RegionScope?
  /// The chosen scope is not offered for this send (`scope_not_available`).
  @State private var scopeRefused = false
  /// The target mapped on the connected Companion; nil while it is read or when no
  /// Companion holding the identity is connected.
  @State private var localMapping: LocalMapping?
  @State private var isSendingLocally = false

  private var identity: Identity? {
    model.snapshot?.identities.first { $0.id == conversation.identityID }
  }

  private var route: BackendSendRoute {
    let capabilities = model.capabilities
    return BackendSendRoute.decide(
      identity: identity,
      canSend: capabilities?.isAvailable(.send) == true,
      hasExtensions: capabilities?.isAvailable(.sendExtensions) == true,
      options: options,
      companionPublicKey: appState.connectedDevice?.publicKey,
      localMapping: localMapping
    )
  }

  /// Whether the connected Companion holds the conversation's identity.
  private var companionHoldsIdentity: Bool {
    guard let identity, let key = appState.connectedDevice?.publicKey else { return false }
    return BackendSendRoute.holds(key, identity)
  }

  /// Whether the Companion would send, but the conversation's contact is missing because it could not be read.
  private var contactNotRead: Bool {
    companionHoldsIdentity && identity?.paths?.direct != .notPermitted && localMapping == nil
      && model.snapshot?.couldNotRead(conversation.target) == true
  }

  /// Map again when the Companion, its tables, the target or the Backend's lists change.
  private var localKey: String {
    [
      companionHoldsIdentity ? "held" : "", appState.connectedDevice?.radioID.uuidString ?? "",
      String(appState.servicesVersion), conversation.target.kind.rawValue, conversation.target.id,
      model.snapshot?.loadedAt.timeIntervalSince1970.description ?? "",
      model.snapshot.map { "\($0.contactsState)" } ?? "",
    ].joined(separator: "\u{0}")
  }

  /// Reload the options when the identity, the target or the chosen scope changes.
  private var optionsKey: String {
    [conversation.identityID, conversation.target.kind.rawValue, conversation.target.id, scopeID ?? ""]
      .joined(separator: "\u{0}")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      switch route {
      case let .backend(options):
        if scopeRefused {
          scopeRefusedNote
        } else {
          composer(options)
        }
      case let .direct(destination):
        localComposer(destination)
      case .pending where contactNotRead:
        contactsFailedNote
      case .pending:
        note(optionsFailed ? Strings.optionsError : Strings.Route.pending, systemImage: "hourglass")
          .meconIdentifier(.composerPending)
      case let .unavailable(reason):
        note(Self.text(for: reason), systemImage: "lock")
          .meconIdentifier(.composerUnavailable)
      }
    }
    .task(id: optionsKey) { await loadOptions() }
    .task(id: localKey) { await loadLocalMapping() }
    .confirmationDialog(Strings.Wider.title, isPresented: isAskingWider, titleVisibility: .visible,
                        presenting: widerScope) { scope in
      Button(Strings.Wider.confirm(scope.label)) { scopeID = scope.id }
        .meconIdentifier(.composerWiderConfirm)
    } message: { scope in
      Text(Strings.Wider.message(scope.label))
    }
  }

  private var isAskingWider: Binding<Bool> {
    Binding(get: { widerScope != nil }, set: { if !$0 { widerScope = nil } })
  }

  private func composer(_ options: SendOptions?) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Label(Strings.Route.backend, systemImage: "cloud")
          .meconIdentifier(.composerRoute)
        Spacer()
        if let options, options.scopes.count > 1 {
          scopeMenu(options)
        } else if let scope = options?.scopes.first(where: { $0.id == options?.scopeID }) ?? options?.defaultScope {
          Text(Strings.scope(scope.label))
            .meconIdentifier(.composerScope)
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)

      HStack(alignment: .bottom, spacing: 8) {
        shareMenu
          .meconIdentifier(.composerShare)
        TextField(Strings.placeholder, text: draft, axis: .vertical)
          .lineLimit(1...5)
          .textFieldStyle(.roundedBorder)
          .meconIdentifier(.composerText)
        Button(Strings.button, systemImage: "arrow.up.circle.fill") { send(options) }
          .labelStyle(.iconOnly)
          .font(.title2)
          .disabled(!canSend(options))
          .meconIdentifier(.composerSend)
      }

      bytes(options)
        .font(.caption2)
        .monospacedDigit()
        .meconIdentifier(.composerBytes)
    }
  }

  @ViewBuilder
  private func bytes(_ options: SendOptions?) -> some View {
    if let budget = options?.budget {
      let left = budget.remaining(for: text)
      Text(Strings.bytesLeft(left))
        .foregroundStyle(left < 0 ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
    } else {
      Text(Strings.bytesUsed(text.utf8.count))
        .foregroundStyle(.secondary)
    }
  }

  /// The contact is missing because the contacts could not all be read: the user can have them read again.
  private var contactsFailedNote: some View {
    VStack(spacing: 6) {
      note(L10n.Settings.MeconBackend.Contacts.failed, systemImage: "exclamationmark.triangle")
        .meconIdentifier(.composerContactsFailed)
      Button(L10n.Settings.MeconBackend.Sync.retry) { Task { await model.loadContacts() } }
        .font(.footnote)
        .meconIdentifier(.composerContactsRetry)
    }
  }

  private var scopeRefusedNote: some View {
    VStack(spacing: 6) {
      note(Strings.scopeUnavailable, systemImage: "location.slash")
        .meconIdentifier(.composerScopeRefused)
      // Only the user goes back to the default; nothing picks another scope by itself.
      Button(Strings.scopeDefault) { scopeID = nil }
        .font(.footnote)
        .meconIdentifier(.composerScopeDefault)
    }
  }

  private func localComposer(_ destination: LocalDestination) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(Strings.Route.local, systemImage: "antenna.radiowaves.left.and.right")
        .font(.caption)
        .foregroundStyle(.secondary)
        .meconIdentifier(.composerLocalRoute)

      HStack(alignment: .bottom, spacing: 8) {
        shareMenu
          .meconIdentifier(.composerLocalShare)
        TextField(Strings.placeholder, text: draft, axis: .vertical)
          .lineLimit(1...5)
          .textFieldStyle(.roundedBorder)
          .meconIdentifier(.composerLocalText)
        Button(Strings.button, systemImage: "arrow.up.circle.fill") { sendLocally(destination) }
          .labelStyle(.iconOnly)
          .font(.title2)
          .disabled(text.isEmpty || isSendingLocally)
          .meconIdentifier(.composerLocalSend)
      }

      Text(Strings.bytesUsed(text.utf8.count))
        .font(.caption2)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .meconIdentifier(.composerLocalBytes)
    }
  }

  /// The stock share menu, offering only the phone's location: it is inserted into the draft as plain text and
  /// sent like any other text, on whichever route the composer uses.
  private var shareMenu: some View {
    ChatShareMenu(
      onInsert: { shared in model.setDraft(ChatShareMenu.inserting(shared, into: text), for: conversation.id) },
      onPaint: {},
      actions: .backendConversation
    )
  }

  private func scopeMenu(_ options: SendOptions) -> some View {
    let current = options.scopes.first { $0.id == options.scopeID } ?? options.defaultScope
    return Menu(Strings.scope(current?.label ?? "")) {
      ForEach(options.scopes.sorted { $0.breadth < $1.breadth }, id: \.id) { scope in
        Button(scope.label) {
          // Narrower or the default: at once. Wider: only after the user confirms.
          if scope.widerThanDefault { widerScope = scope } else { scopeID = scope.id }
        }
        .meconIdentifier(.composerScopeOption, item: scope.id)
      }
    }
    .meconIdentifier(.composerScopeMenu)
  }

  private func canSend(_ options: SendOptions?) -> Bool {
    guard !text.isEmpty else { return false }
    guard let budget = options?.budget else { return true }
    return budget.fits(text)
  }

  private func send(_ options: SendOptions?) {
    guard canSend(options) else { return }
    // The scope the options were read for, never another one; the model refuses a
    // scope the options do not list.
    // Nothing sent (for example no signed-in endpoint just now): the draft stays.
    guard model.send(text: text, conversationID: conversation.id, scopeID: options?.scopeID,
                     offeredScopes: options?.scopes) != nil
    else { return }
    model.setDraft("", for: conversation.id)
  }

  /// Sends through the connected Companion after matching the target again against the
  /// device's tables as they are now. A changed match sends nothing and shows why.
  private func sendLocally(_ destination: LocalDestination) {
    let text = text
    guard !text.isEmpty, !isSendingLocally, let snapshot = model.snapshot, let services = appState.services,
          let radioID = appState.connectedDevice?.radioID
    else { return }
    let messageService = services.messageService
    let store = services.dataStore
    let link = BackendLocalSend.link(appState.connectionManager.currentTransportType)
    let target = conversation.target
    isSendingLocally = true
    Task {
      defer { isSendingLocally = false }
      let fresh = await BackendLocalSend.mapping(target, snapshot: snapshot, store: store, radioID: radioID)
      guard fresh == .mapped(destination) else {
        localMapping = fresh
        return
      }
      let sent = model.sendLocally(text: text, conversationID: conversation.id, destination: destination,
                                   link: link) { text, destination in
        await BackendLocalSend.transmit(text, to: destination, messageService: messageService,
                                        store: store, radioID: radioID)
      }
      if sent != nil { model.setDraft("", for: conversation.id) }
    }
  }

  private func loadLocalMapping() async {
    guard companionHoldsIdentity, let snapshot = model.snapshot, let store = appState.services?.dataStore,
          let radioID = appState.connectedDevice?.radioID
    else {
      localMapping = nil
      return
    }
    let mapping = await BackendLocalSend.mapping(conversation.target, snapshot: snapshot, store: store,
                                                 radioID: radioID)
    guard !Task.isCancelled else { return }
    localMapping = mapping
    // The rest of the contacts is still being read: that is waiting, not a failure.
    optionsFailed = mapping == nil && snapshot.contactsState != .loading
  }

  private func loadOptions() async {
    optionsFailed = false
    scopeRefused = false
    do {
      options = try await model.sendOptions(conversationID: conversation.id, scopeID: scopeID)
    } catch is CancellationError {
      return
    } catch let error as ReaderAPIError where BackendOutgoing.refusal(for: error) == .scopeUnavailable {
      // The chosen scope is not offered: say so, and never fall back to another one.
      options = nil
      scopeRefused = true
    } catch {
      options = nil
      optionsFailed = true
    }
  }

  private func note(_ text: String, systemImage: String) -> some View {
    Label(text, systemImage: systemImage)
      .font(.footnote)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity)
  }

  static func text(for reason: BackendSendRoute.Reason) -> String {
    switch reason {
    case .noIdentity: Strings.Unavailable.noIdentity
    case .notOffered: Strings.Unavailable.notOffered
    case .noDevice: Strings.Unavailable.noDevice
    case let .localUnmapped(refusal): Strings.Local.refused(text(for: refusal))
    case .receiveOnly: Strings.Unavailable.receiveOnly
    case .deviceAbsent: Strings.Unavailable.deviceAbsent
    case let .backendUnavailable(code?): Strings.Unavailable.backendReason(code)
    case .backendUnavailable(nil): Strings.Unavailable.backend
    }
  }

  static func text(for refusal: LocalMappingRefusal) -> String {
    switch refusal {
    case .targetUnknown: Strings.Local.Reason.targetUnknown
    case .prefixTooShort: Strings.Local.Reason.prefixTooShort
    case .contactNotOnDevice: Strings.Local.Reason.contactNotOnDevice
    case let .contactAmbiguous(count): Strings.Local.Reason.contactAmbiguous(count)
    case .channelHashUnknown: Strings.Local.Reason.channelHashUnknown
    case .channelNotOnDevice: Strings.Local.Reason.channelNotOnDevice
    case let .channelAmbiguous(count): Strings.Local.Reason.channelAmbiguous(count)
    case .channelNameMismatch: Strings.Local.Reason.channelNameMismatch
    }
  }
}

/// How one send's state reads.
extension BackendOutgoing {
  private typealias Strings = L10n.Chats.Chats.Backend.Send

  var statusText: String {
    switch phase {
    case .submitting: return Strings.Status.submitting
    case .notConfirmed: return isLocal ? Strings.Status.notConfirmedLocally : Strings.Status.notConfirmed
    case .sentLocally: return Strings.Status.sentLocally
    case .failedLocally: return Strings.Status.failedLocally
    case let .refused(refusal): return Self.text(for: refusal)
    case let .accepted(attempt):
      switch attempt.status.shown(for: targetKind) {
      case .queued: return Strings.Status.queued
      case .dutyHeld: return Strings.Status.held
      case .transmitted: return Strings.Status.transmitted
      case .acked: return Strings.Status.acked
      case .timedOut: return Strings.Status.timedOut
      case .failed:
        guard let code = attempt.statusEvidence.reasonCode else { return Strings.Status.failed }
        return "\(Strings.Status.failed) (\(code))"
      case .unknown: return Strings.Status.unknown
      }
    }
  }

  static func text(for refusal: Refusal) -> String {
    switch refusal {
    case let .overBudget(used?, max?): Strings.Refused.tooLongBytes(used, max)
    case .overBudget: Strings.Refused.tooLong
    case .notAllowed: Strings.Refused.notAllowed
    case .rateLimited: Strings.Refused.rateLimited
    case .conflict: Strings.Refused.conflict
    case .signedOut: Strings.Refused.signedOut
    case .scopeUnavailable: Strings.Refused.scopeUnavailable
    case .gone: Strings.Refused.gone
    case .identityChanged: Strings.Refused.identityChanged
    case .other: Strings.Refused.other
    }
  }
}
