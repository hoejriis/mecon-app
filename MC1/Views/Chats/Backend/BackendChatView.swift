import MC1Services
import MECONReaderAPI
import SwiftUI

/// The history of one MECON Backend conversation, newest message at the bottom, with a
/// composer when the conversation's identity may send.
///
/// It reads the conversation live from the account's snapshot, so the event stream's
/// updates show at once. Opening it, and a new message arriving while it is open, mark the
/// conversation read on the Backend. When the conversation is gone (signed out, revoked,
/// another user), Chats closes it; until then it shows nothing stale.
struct BackendChatView: View {
  private typealias Strings = L10n.Chats.Chats.Backend
  @Environment(\.appTheme) private var theme
  @Environment(\.appState) private var appState
  let model: MeconBackendModel
  let conversationID: String

  private static let bottomID = "backend-history-bottom"
  /// How close to the bottom still counts as reading the newest messages.
  private static let bottomThreshold: CGFloat = 40

  /// Whether the newest message is in view. A new message scrolls into view only then,
  /// so reading older messages is never interrupted.
  @State private var isAtBottom = true
  @State private var historyFailed = false
  @State private var historyAttempt = 0

  /// What the connected Companion holds for this conversation's contact or channel, and the
  /// mapping that found it. Read only when the Companion is assigned to the conversation's
  /// identity; the reconciler still decides what enters the timeline.
  @State private var local: [MessageDTO] = []
  @State private var mapping: LocalMapping?

  private var conversation: MECONReaderAPI.Conversation? {
    model.snapshot?.conversations.first { $0.id == conversationID }
  }

  /// Oldest first, so the newest is at the bottom.
  private var messages: [MECONReaderAPI.Message] {
    (model.snapshot?.history(of: conversationID) ?? []).reversed()
  }

  private var isHistoryLoaded: Bool {
    model.snapshot?.isHistoryLoaded(conversationID) == true
  }

  /// The Backend's history and the Companion's own copies as one timeline, oldest first.
  private var timeline: ReconciledTimeline? {
    model.timeline(conversationID: conversationID, companionKey: appState.connectedDevice?.publicKey,
                   mapping: mapping, local: local)
  }

  private var entries: [TimelineEntry] {
    timeline?.entries ?? []
  }

  private var messagesByID: [String: MECONReaderAPI.Message] {
    Dictionary(messages.map { ($0.messageID, $0) }, uniquingKeysWith: { _, last in last })
  }

  /// Read again when the Companion, its tables, its conversations, the account or how far its
  /// contacts are read change.
  private var localKey: String {
    [
      appState.connectedDevice?.publicKey.hexString ?? "", appState.connectedDevice?.radioID.uuidString ?? "",
      String(appState.servicesVersion), String(appState.conversationsVersion), conversationID,
      String(model.snapshot?.history(of: conversationID).count ?? 0), model.snapshot.map { "\($0.contactsState)" } ?? ""
    ].joined(separator: "\u{0}")
  }

  /// Reads the Companion's messages for the conversation's destination. Nothing is read
  /// unless the Companion is assigned to the identity, so an unassigned Companion's
  /// messages never reach a MECON conversation.
  private func loadLocal() async {
    guard let snapshot = model.snapshot, let conversation,
          let device = appState.connectedDevice, let store = appState.services?.dataStore,
          model.companionIsAssigned(conversationID: conversationID, companionKey: device.publicKey)
    else {
      local = []
      mapping = nil
      return
    }
    #if DEBUG && targetEnvironment(simulator)
      await ScreenshotBackend.seedCompanion(into: store)
    #endif
    let mapped = await BackendLocalSend.mapping(conversation.target, snapshot: snapshot, store: store, radioID: device.radioID)
    var messages: [MessageDTO] = []
    if let destination = mapped?.destination {
      messages = await BackendLocalSend.stored(at: destination, store: store, radioID: device.radioID)
    }
    guard !Task.isCancelled else { return }
    mapping = mapped
    local = messages
  }

  /// Sends from this conversation, by the Backend's attempt or record id once it has one.
  private var outgoing: [BackendOutgoing] {
    model.outgoing(in: conversationID)
  }

  /// Sends the history does not hold yet, listed after it.
  private var pending: [BackendOutgoing] {
    BackendOutgoing.pending(outgoing, history: messages)
  }

  private func send(for message: MECONReaderAPI.Message) -> BackendOutgoing? {
    BackendOutgoing.send(for: message, in: outgoing)
  }

  private var identityName: String? {
    guard let conversation else { return nil }
    return model.snapshot?.identities.first { $0.id == conversation.identityID }?.displayName
  }

  var body: some View {
    // Offline, the conversation is read from the unlocked offline cache instead.
    if model.isOffline {
      OfflineBackendChatView(model: model, conversationID: conversationID)
    } else {
      online
    }
  }

  private var online: some View {
    Group {
      if let conversation {
        history(conversation)
      } else {
        ContentUnavailableView(Strings.unavailable, systemImage: "cloud.slash")
          .meconIdentifier(.chatUnavailable)
      }
    }
    .themedCanvas(theme)
    .navigationTitle(conversation.map { BackendChat.displayTitle(forTitle: $0.title) } ?? "")
    .navigationBarTitleDisplayMode(.inline)
    .task(id: messages.last?.messageID) {
      await model.markRead(conversationID: conversationID)
    }
    .task(id: localKey) { await loadLocal() }
    .loadsBackendHistory(model: model, conversationID: conversationID, failed: $historyFailed, attempt: historyAttempt)
  }

  private func history(_ conversation: MECONReaderAPI.Conversation) -> some View {
    ScrollViewReader { proxy in
      ScrollView {
        // At most one history page (50 messages), so a plain stack: every row exists.
        VStack(alignment: .leading, spacing: 10) {
          if model.snapshot?.moreHistory.contains(conversationID) == true {
            Text(Strings.olderHistory)
              .font(.footnote)
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity)
              .meconIdentifier(.chatOlderHistory)
          }
          if !isHistoryLoaded {
            BackendHistoryStatus(failed: historyFailed) { historyAttempt += 1 }
          }
          // Until the history is read these are the Companion's copies alone, under the status above.
          ForEach(entries) { entry in
            if let message = entry.backendMessageID.flatMap({ messagesByID[$0] }) {
              BackendMessageRow(message: message, send: send(for: message), checkAgain: model.checkAgain,
                                alsoOnCompanion: entry.hasCompanionCopy)
            } else {
              BackendLocalRow(entry: entry)
            }
          }
          ForEach(pending) { item in
            BackendPendingRow(item: item, checkAgain: model.checkAgain)
          }
          Color.clear.frame(height: 1).id(Self.bottomID)
        }
        .padding()
      }
      .defaultScrollAnchor(.bottom, for: .initialOffset)
      .onScrollGeometryChange(for: Bool.self) { geometry in
        // The footer and banner are content insets; a view under them still counts as seen.
        geometry.visibleRect.maxY + geometry.contentInsets.bottom
          >= geometry.contentSize.height - Self.bottomThreshold
      } action: { _, atBottom in
        isAtBottom = atBottom
      }
      .onAppear { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
      .onChange(of: entries.last?.id) { _, _ in
        guard isAtBottom else { return }
        withAnimation { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
      }
      .onChange(of: pending.last?.id) { _, id in
        // The user's own send always scrolls into view.
        guard id != nil else { return }
        withAnimation { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
      }
      .safeAreaInset(edge: .top) { statusBanner }
      .safeAreaInset(edge: .bottom) { footer(conversation) }
    }
  }

  @ViewBuilder
  private var statusBanner: some View {
    switch model.syncStatus {
    case .reconnecting, .reloading:
      banner(Strings.Status.reconnecting, systemImage: "arrow.triangle.2.circlepath")
    case .ended:
      banner(Strings.Status.stopped, systemImage: "exclamationmark.triangle")
    case .connecting, .loading, .live, .none:
      EmptyView()
    }
  }

  private func banner(_ text: String, systemImage: String) -> some View {
    Label(text, systemImage: systemImage)
      .font(.footnote)
      .frame(maxWidth: .infinity)
      .padding(8)
      .background(.bar)
      .meconIdentifier(.chatSync)
  }

  private func footer(_ conversation: MECONReaderAPI.Conversation) -> some View {
    VStack(spacing: 4) {
      if let identityName {
        Text(Strings.identity(identityName))
          .font(.footnote)
          .foregroundStyle(.secondary)
          .meconIdentifier(.chatIdentity)
      }
      BackendComposer(model: model, conversation: conversation)
    }
    .frame(maxWidth: .infinity)
    .padding(8)
    .background(.bar)
  }
}

/// One Backend message: sender, text, time, and the path it was seen on.
private struct BackendMessageRow: View {
  private typealias Strings = L10n.Chats.Chats.Backend
  let message: MECONReaderAPI.Message
  /// The user's own send this message records, if it was sent from this app.
  var send: BackendOutgoing?
  var checkAgain: @MainActor (String) -> Void = { _ in }
  /// The connected Companion holds a copy of this message too: the reconciler joined it.
  var alsoOnCompanion = false

  private var isOutbound: Bool {
    message.direction == .outbound
  }

  private var sender: String {
    isOutbound ? Strings.you : (message.senderLabel ?? "")
  }

  private var path: (text: String, systemImage: String) {
    switch message.sourcePath {
    case .backend: (Strings.Path.backend, "cloud")
    case .ble: (Strings.Path.bluetooth, "antenna.radiowaves.left.and.right")
    case .unknown: (Strings.Path.unknown, "questionmark.circle")
    }
  }

  var body: some View {
    VStack(alignment: isOutbound ? .trailing : .leading, spacing: 2) {
      if !sender.isEmpty {
        Text(sender)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
      }
      Text(message.content.text)
        .textSelection(.enabled)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
          isOutbound ? AnyShapeStyle(Color.accentColor.opacity(0.2)) : AnyShapeStyle(.fill.tertiary),
          in: .rect(cornerRadius: 16)
        )
      HStack(spacing: 4) {
        Text(message.observedAt.date.formatted(date: .abbreviated, time: .shortened))
        Image(systemName: path.systemImage)
          .accessibilityLabel(path.text)
        if alsoOnCompanion {
          Image(systemName: "antenna.radiowaves.left.and.right")
            .accessibilityLabel(Strings.Path.companion)
        }
      }
      .font(.caption2)
      .foregroundStyle(.secondary)
      if let send {
        BackendSendStatus(item: send, checkAgain: checkAgain)
      }
    }
    .frame(maxWidth: .infinity, alignment: isOutbound ? .trailing : .leading)
    // One element to read, unless it holds a "check again" button.
    .accessibilityElement(children: send == nil ? .combine : .contain)
    .meconIdentifier(.chatMessage, item: message.messageID)
  }
}

/// A message only the connected Companion has, from the time the account was linked: it
/// is shown with the Companion's own evidence of how it arrived.
private struct BackendLocalRow: View {
  private typealias Strings = L10n.Chats.Chats.Backend
  let entry: TimelineEntry

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      if let sender = entry.senderLabel, !sender.isEmpty {
        Text(sender)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
      }
      Text(entry.text)
        .textSelection(.enabled)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.fill.tertiary, in: .rect(cornerRadius: 16))
      HStack(spacing: 4) {
        Text(entry.at.formatted(date: .abbreviated, time: .shortened))
        Image(systemName: "antenna.radiowaves.left.and.right")
          .accessibilityLabel(Strings.Path.companion)
      }
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
    .meconIdentifier(.chatLocalMessage)
  }
}

/// A send the history does not hold yet: its text and its state.
private struct BackendPendingRow: View {
  let item: BackendOutgoing
  let checkAgain: @MainActor (String) -> Void

  var body: some View {
    VStack(alignment: .trailing, spacing: 2) {
      Text(item.request.text)
        .textSelection(.enabled)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.1), in: .rect(cornerRadius: 16))
      BackendSendStatus(item: item, checkAgain: checkAgain)
    }
    .frame(maxWidth: .infinity, alignment: .trailing)
    .accessibilityElement(children: .contain)
    .meconIdentifier(.chatPending, item: item.id)
  }
}

/// One send's state, with "check again" where it may help. Checking an unconfirmed send
/// posts the same request again; nothing is ever resent by itself.
private struct BackendSendStatus: View {
  let item: BackendOutgoing
  let checkAgain: @MainActor (String) -> Void

  var body: some View {
    HStack(spacing: 6) {
      if case .submitting = item.phase {
        ProgressView().controlSize(.mini)
      }
      Text(item.statusText)
        .meconIdentifier(.chatSendStatus, item: item.id)
      if item.canCheckAgain {
        Button(L10n.Chats.Chats.Backend.Send.checkAgain) { checkAgain(item.id) }
          .buttonStyle(.borderless)
          .meconIdentifier(.chatCheckAgain, item: item.id)
      }
    }
    .font(.caption2)
    .foregroundStyle(.secondary)
  }
}

extension TimelineEntry {
  /// Whether the connected Companion holds a copy, so the message shows that path as well.
  var hasCompanionCopy: Bool {
    evidence.contains { if case .companion = $0.source { true } else { false } }
  }
}
