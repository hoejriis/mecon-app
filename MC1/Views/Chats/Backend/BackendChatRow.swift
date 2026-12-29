import SwiftUI

/// A MECON Backend conversation in the Chats list. The cloud mark and the identity line
/// say where it comes from: the Backend account, as which of the user's identities.
struct BackendChatRow: View {
  private typealias Strings = L10n.Chats.Chats.Backend
  let chat: BackendChat
  var referenceDate: Date?

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: chat.targetKind == .channel ? "number" : "person.fill")
        .font(.title3)
        .foregroundStyle(.white)
        .frame(width: 44, height: 44)
        .background(Color.accentColor.gradient, in: .circle)
        .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 4) {
          Text(chat.displayTitle)
            .font(.headline)
            .lineLimit(1)

          Spacer()

          Image(systemName: "cloud")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityLabel(Strings.source)

          ConversationTimestamp(date: chat.lastActivity, referenceDate: referenceDate)
        }

        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(chat.previewText)
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .lineLimit(1)
            if let identity = chat.identityName {
              Text(Strings.identity(identity))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }
          }

          Spacer()

          UnreadBadges(unreadCount: chat.unreadCount, unreadCountCapped: chat.unreadCountCapped)
        }
      }
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .combine)
    .meconIdentifier(.chatsRow)
  }
}
