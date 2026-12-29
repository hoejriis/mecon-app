import MC1Services
import MECONReaderAPI
import SwiftUI

/// The MECON Backend section's offline shell in Chats. Before trusted unlock it names no
/// account and shows nothing kept; Unlock asks for Face ID, Touch ID or the device passcode.
struct BackendOfflineShellRow: View {
  private typealias Strings = L10n.Chats.Chats.Backend.Offline
  let model: MeconBackendModel

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      switch model.offlineRead {
      case .locked, .unlocking:
        stateText(Strings.locked, model.offlineRead == .unlocking ? .shellUnlocking : nil)
      case .refused:
        stateText(Strings.refused)
      case let .unlocked(contents):
        if contents.conversations.isEmpty { stateText(Strings.empty) }
      }
      HStack(spacing: 16) {
        if !model.offlineRead.isUnlocked {
          Button(Strings.unlock, systemImage: "lock.open") {
            Task { await model.unlockOffline(reason: Strings.unlockReason) }
          }
          .disabled(model.offlineRead == .unlocking)
          .meconIdentifier(.offlineShellUnlock)
        }
        Button(Strings.retry, systemImage: "arrow.clockwise") {
          Task { await model.reconnectIfOffline() }
        }
        .meconIdentifier(.offlineShellRetry)
      }
      .buttonStyle(.borderless)
    }
    .font(.footnote)
    .foregroundStyle(.secondary)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func stateText(_ text: String, _ state: MeconState? = nil) -> some View {
    Text(text)
      .meconIdentifier(.offlineShellState)
      .meconValue(state)
  }
}

/// A Backend conversation read from the offline cache: the kept history, what the connected
/// Companion received since (when the lease permits receiving), the offline send attempts with
/// their state, and the offline composer. Shown only after trusted unlock.
struct OfflineBackendChatView: View {
  private typealias Strings = L10n.Chats.Chats.Backend
  @Environment(\.appState) private var appState
  @Environment(\.appTheme) private var theme
  let model: MeconBackendModel
  let conversationID: String

  @State private var received: [MessageDTO] = []

  private var conversation: CachedConversation? {
    model.offlineConversation(conversationID)
  }

  private var history: [CachedMessage] {
    model.offlineHistory(conversationID)
  }

  /// Read again when the Companion, its tables or its conversations change.
  private var receiveKey: String {
    [
      appState.connectedDevice?.publicKey.hexString ?? "", appState.connectedDevice?.radioID.uuidString ?? "",
      String(appState.servicesVersion), String(appState.conversationsVersion), conversationID
    ].joined(separator: "\u{0}")
  }

  var body: some View {
    Group {
      if let conversation {
        content(conversation)
      } else {
        ContentUnavailableView(Strings.Offline.refused, systemImage: "lock")
          .meconIdentifier(.offlineChatRefused)
      }
    }
    .themedCanvas(theme)
    .navigationTitle(conversation.map { BackendChat.displayTitle(forTitle: $0.title) } ?? "")
    .navigationBarTitleDisplayMode(.inline)
    .task(id: receiveKey) { await loadReceived() }
  }

  private func content(_ conversation: CachedConversation) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 10) {
        ForEach(history, id: \.messageID) { message in
          bubble(message.text, outbound: message.direction == .outbound,
                 sender: message.direction == .outbound ? Strings.you : (message.senderLabel ?? ""),
                 detail: message.observedAt.formatted(date: .abbreviated, time: .shortened))
            .meconIdentifier(.offlineChatMessage)
        }
        ForEach(received, id: \.id) { message in
          bubble(message.text, outbound: false, sender: message.senderNodeName ?? "",
                 detail: Strings.Offline.received)
            .meconIdentifier(.offlineChatReceived)
        }
        ForEach(model.offlineAttempts(conversationID)) { item in
          bubble(item.attempt.text ?? "", outbound: true, sender: Strings.you, detail: Self.text(for: item.state))
            .meconIdentifier(.offlineChatAttempt)
        }
      }
      .padding()
    }
    .defaultScrollAnchor(.bottom)
    .safeAreaInset(edge: .top) {
      Label(Strings.Offline.banner, systemImage: "icloud.slash")
        .font(.footnote)
        .frame(maxWidth: .infinity)
        .padding(8)
        .background(.bar)
        .meconIdentifier(.offlineChatBanner)
    }
    .safeAreaInset(edge: .bottom) {
      VStack(spacing: 4) {
        if let name = model.offlineIdentityName(conversationID) {
          Text(Strings.identity(name))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .meconIdentifier(.offlineChatIdentity)
        }
        OfflineBackendComposer(model: model, conversation: conversation)
      }
      .frame(maxWidth: .infinity)
      .padding(8)
      .background(.bar)
    }
  }

  private func bubble(_ text: String, outbound: Bool, sender: String, detail: String) -> some View {
    VStack(alignment: outbound ? .trailing : .leading, spacing: 2) {
      if !sender.isEmpty {
        Text(sender)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
      }
      Text(text)
        .textSelection(.enabled)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
          outbound ? AnyShapeStyle(Color.accentColor.opacity(0.2)) : AnyShapeStyle(.fill.tertiary),
          in: .rect(cornerRadius: 16)
        )
      Text(detail)
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: outbound ? .trailing : .leading)
    .accessibilityElement(children: .combine)
  }

  /// What the Companion received in the conversation's contact or channel since the newest
  /// kept message, when the lease permits receiving through it now.
  private func loadReceived() async {
    guard let conversation, let contents = model.offlineRead.contents, let device = appState.connectedDevice,
          let store = appState.services?.dataStore
    else {
      received = []
      return
    }
    let decision = await model.offlineDecision(.receive, conversationID: conversationID,
                                               companionPublicKey: device.publicKey)
    guard decision.isPermitted,
          case let .mapped(destination)? = await BackendLocalSend.offlineMapping(conversation, contents: contents, store: store,
                                                                                 radioID: device.radioID)
    else {
      received = []
      return
    }
    let since = history.last?.observedAt
    let messages = await BackendLocalSend.receivedOffline(at: destination, since: since, store: store, radioID: device.radioID)
    guard !Task.isCancelled else { return }
    received = messages
  }

  static func text(for state: OfflineAttemptState) -> String {
    switch state {
    case .sending: Strings.Offline.Attempt.sending
    case .sent: Strings.Offline.Attempt.sent
    case .failed: Strings.Offline.Attempt.failed
    case .notConfirmed: Strings.Offline.Attempt.notConfirmed
    }
  }
}

/// The offline composer. It sends only through a directly connected Companion that holds the
/// conversation's identity, under a lease that permits it now; the model checks both again at
/// send time. Otherwise the text is kept as a draft, with the reason shown, for the user to send
/// once the Backend answers again. Nothing goes through the Backend offline.
struct OfflineBackendComposer: View {
  private typealias Strings = L10n.Chats.Chats.Backend
  @Environment(\.appState) private var appState
  let model: MeconBackendModel
  let conversation: CachedConversation

  @State private var decision: OfflineDecision?
  @State private var mapping: LocalMapping?
  @State private var isSending = false

  private var text: String {
    model.draft(for: conversation.id)
  }

  private var draft: Binding<String> {
    Binding(get: { model.draft(for: conversation.id) }, set: { model.setDraft($0, for: conversation.id) })
  }

  /// Decide again when the Companion, its tables or the kept contents change.
  private var decisionKey: String {
    [
      appState.connectedDevice?.publicKey.hexString ?? "", appState.connectedDevice?.radioID.uuidString ?? "",
      String(appState.servicesVersion), String(model.offlineAttempts(conversation.id).count), conversation.id
    ].joined(separator: "\u{0}")
  }

  private var destination: LocalDestination? {
    guard decision?.isPermitted == true, case let .mapped(destination)? = mapping else { return nil }
    return destination
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      if destination != nil {
        Label(Strings.Offline.route, systemImage: "antenna.radiowaves.left.and.right")
          .font(.caption)
          .foregroundStyle(.secondary)
          .meconIdentifier(.offlineComposerRoute)
      } else {
        Label(note, systemImage: "lock")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .meconIdentifier(.offlineComposerNote)
      }
      HStack(alignment: .bottom, spacing: 8) {
        TextField(Strings.Send.placeholder, text: draft, axis: .vertical)
          .lineLimit(1...5)
          .textFieldStyle(.roundedBorder)
          .meconIdentifier(.offlineComposerText)
        if let destination {
          Button(Strings.Send.button, systemImage: "arrow.up.circle.fill") { send(destination) }
            .labelStyle(.iconOnly)
            .font(.title2)
            .disabled(text.isEmpty || isSending)
            .meconIdentifier(.offlineComposerSend)
        }
      }
    }
    .task(id: decisionKey) { await decide() }
  }

  private var note: String {
    switch decision {
    case nil:
      Strings.Offline.checking
    case let .blocked(block)?:
      Strings.Offline.draftOnly(Self.text(for: block))
    case .permitted?:
      switch mapping {
      case let .refused(refusal)?: Strings.Offline.draftOnly(BackendComposer.text(for: refusal))
      case .mapped?, nil: Strings.Offline.checking
      }
    }
  }

  private func decide() async {
    let key = appState.connectedDevice?.publicKey
    let decided = await model.offlineDecision(.send, conversationID: conversation.id, companionPublicKey: key)
    guard !Task.isCancelled else { return }
    decision = decided
    guard decided.isPermitted, let contents = model.offlineRead.contents, let store = appState.services?.dataStore,
          let radioID = appState.connectedDevice?.radioID
    else {
      mapping = nil
      return
    }
    let mapped = await BackendLocalSend.offlineMapping(conversation, contents: contents, store: store, radioID: radioID)
    guard !Task.isCancelled else { return }
    mapping = mapped
  }

  /// Maps the target again on the device's tables as they are now; a changed match sends
  /// nothing. The model checks the lease and the Companion again before the radio is asked.
  private func send(_ destination: LocalDestination) {
    let text = text
    guard !text.isEmpty, !isSending, let contents = model.offlineRead.contents, let services = appState.services,
          let device = appState.connectedDevice
    else { return }
    let messageService = services.messageService
    let store = services.dataStore
    let radioID = device.radioID
    let key = device.publicKey
    isSending = true
    Task {
      defer { isSending = false }
      let fresh = await BackendLocalSend.offlineMapping(conversation, contents: contents, store: store, radioID: radioID)
      guard fresh == .mapped(destination) else {
        mapping = fresh
        return
      }
      let result = await model.sendOffline(text: text, conversationID: conversation.id, destination: destination,
                                           companionPublicKey: key) { text, destination in
        await BackendLocalSend.transmit(text, to: destination, messageService: messageService, store: store, radioID: radioID)
      }
      if case let .blocked(block)? = result { decision = .blocked(block) }
    }
  }

  static func text(for block: OfflineSendBlock) -> String {
    typealias Reason = L10n.Chats.Chats.Backend.Offline.Reason
    switch block {
    case .locked: return Reason.locked
    case .conversationUnknown, .identityUnknown: return Reason.notKept
    case .identityWithoutDevice: return Reason.noDevice
    case .directNotPermitted: return Reason.directNotPermitted
    case .noLease: return Reason.noLease
    case .noCompanion: return Reason.noCompanion
    case .identityKeyTooShort: return Reason.keyTooShort
    case .companionNotIdentity: return Reason.otherCompanion
    case let .lease(refusal):
      switch refusal {
      case .invalidLease(.expired): return Reason.expired
      case .invalidLease(.clockRolledBack): return Reason.clock
      case .invalidLease: return Reason.invalid
      case .identityNotCovered, .operationNotGranted, .deviceNotCovered, .channelNotCovered, .channelRequired:
        return Reason.notCovered
      }
    }
  }
}
