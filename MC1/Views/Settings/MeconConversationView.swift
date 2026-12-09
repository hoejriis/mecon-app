import MECONReaderAPI
import SwiftUI

/// Read-only history of one Backend conversation, oldest message first.
struct MeconConversationView: View {
  @Environment(\.appTheme) private var theme
  let model: MeconBackendModel
  let conversationID: String

  private var conversation: MECONReaderAPI.Conversation? {
    model.snapshot?.conversations.first { $0.id == conversationID }
  }

  private var messages: [MECONReaderAPI.Message] {
    (model.snapshot?.history(of: conversationID) ?? []).reversed()
  }

  var body: some View {
    List {
      Section {
        ForEach(messages, id: \.messageID) { message in
          VStack(alignment: .leading, spacing: 2) {
            HStack {
              Text(Self.sender(of: message))
                .font(.caption.weight(.semibold))
              Spacer()
              Text(message.observedAt.date.formatted(date: .omitted, time: .shortened))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Text(message.content.text)
              .textSelection(.enabled)
          }
        }
      } footer: {
        if model.snapshot?.moreHistory.contains(conversationID) == true {
          Text(L10n.Settings.MeconBackend.History.more)
        }
      }
      .themedRowBackground(theme)
    }
    .themedCanvas(theme)
    .navigationTitle(conversation?.title ?? "")
    .navigationBarTitleDisplayMode(.inline)
  }

  private static func sender(of message: MECONReaderAPI.Message) -> String {
    if message.direction == .outbound { return L10n.Settings.MeconBackend.Message.you }
    return message.senderLabel ?? ""
  }
}
