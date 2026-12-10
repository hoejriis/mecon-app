import MECONReaderAPI
import SwiftUI

/// The history of one MECON Backend conversation: newest message at the bottom, read-only.
///
/// It reads the conversation live from the account's snapshot, so the event stream's
/// updates show at once. Opening it, and a new message arriving while it is open, mark the
/// conversation read on the Backend. When the conversation is gone (signed out, revoked,
/// another user), Chats closes it; until then it shows nothing stale.
struct BackendChatView: View {
  private typealias Strings = L10n.Chats.Chats.Backend
  @Environment(\.appTheme) private var theme
  let model: MeconBackendModel
  let conversationID: String

  private static let bottomID = "backend-history-bottom"
  /// How close to the bottom still counts as reading the newest messages.
  private static let bottomThreshold: CGFloat = 40

  /// Whether the newest message is in view. A new message scrolls into view only then,
  /// so reading older messages is never interrupted.
  @State private var isAtBottom = true

  private var conversation: MECONReaderAPI.Conversation? {
    model.snapshot?.conversations.first { $0.id == conversationID }
  }

  /// Oldest first, so the newest is at the bottom.
  private var messages: [MECONReaderAPI.Message] {
    (model.snapshot?.history(of: conversationID) ?? []).reversed()
  }

  private var identityName: String? {
    guard let conversation else { return nil }
    return model.snapshot?.identities.first { $0.id == conversation.identityID }?.displayName
  }

  var body: some View {
    Group {
      if let conversation {
        history(conversation)
      } else {
        ContentUnavailableView(Strings.unavailable, systemImage: "cloud.slash")
      }
    }
    .themedCanvas(theme)
    .navigationTitle(conversation?.title ?? "")
    .navigationBarTitleDisplayMode(.inline)
    .task(id: messages.last?.messageID) {
      await model.markRead(conversationID: conversationID)
    }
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
          }
          ForEach(messages, id: \.messageID) { message in
            BackendMessageRow(message: message)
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
      .onChange(of: messages.last?.messageID) { _, _ in
        guard isAtBottom else { return }
        withAnimation { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
      }
      .safeAreaInset(edge: .top) { statusBanner }
      .safeAreaInset(edge: .bottom) { footer }
    }
  }

  @ViewBuilder
  private var statusBanner: some View {
    switch model.syncStatus {
    case .reconnecting, .reloading:
      banner(Strings.Status.reconnecting, systemImage: "arrow.triangle.2.circlepath")
    case .ended:
      banner(Strings.Status.stopped, systemImage: "exclamationmark.triangle")
    case .connecting, .live, .none:
      EmptyView()
    }
  }

  private func banner(_ text: String, systemImage: String) -> some View {
    Label(text, systemImage: systemImage)
      .font(.footnote)
      .frame(maxWidth: .infinity)
      .padding(8)
      .background(.bar)
  }

  private var footer: some View {
    VStack(spacing: 2) {
      if let identityName {
        Text(Strings.identity(identityName))
      }
      Text(Strings.readOnly)
    }
    .font(.footnote)
    .foregroundStyle(.secondary)
    .frame(maxWidth: .infinity)
    .padding(8)
    .background(.bar)
  }
}

/// One Backend message: sender, text, time, and the path it was seen on.
private struct BackendMessageRow: View {
  private typealias Strings = L10n.Chats.Chats.Backend
  let message: MECONReaderAPI.Message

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
      }
      .font(.caption2)
      .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: isOutbound ? .trailing : .leading)
    .accessibilityElement(children: .combine)
  }
}
