import MECONReaderAPI
import SwiftUI

/// Read-only history of one Backend conversation, oldest message first.
struct MeconConversationView: View {
  @Environment(\.appTheme) private var theme
  let model: MeconBackendModel
  let conversationID: String
  @State private var historyFailed = false
  @State private var historyAttempt = 0

  private var conversation: MECONReaderAPI.Conversation? {
    model.snapshot?.conversations.first { $0.id == conversationID }
  }

  private var messages: [MECONReaderAPI.Message] {
    (model.snapshot?.history(of: conversationID) ?? []).reversed()
  }

  var body: some View {
    List {
      Section {
        if model.snapshot?.isHistoryLoaded(conversationID) != true {
          BackendHistoryStatus(failed: historyFailed) { historyAttempt += 1 }
        }
        ForEach(messages, id: \.messageID) { message in
          VStack(alignment: .leading, spacing: 2) {
            HStack {
              Text(Self.sender(of: message))
                .font(.caption.weight(.semibold))
                .meconIdentifier(.conversationSender)
              Spacer()
              Text(message.observedAt.date.formatted(date: .omitted, time: .shortened))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Text(message.content.text)
              .textSelection(.enabled)
              .meconIdentifier(.conversationMessage)
          }
        }
      } footer: {
        if model.snapshot?.moreHistory.contains(conversationID) == true {
          Text(L10n.Settings.MeconBackend.History.more)
            .meconIdentifier(.conversationMoreHistory)
        }
      }
      .themedRowBackground(theme)
    }
    .themedCanvas(theme)
    .navigationTitle(conversation?.title ?? "")
    .navigationBarTitleDisplayMode(.inline)
    .loadsBackendHistory(model: model, conversationID: conversationID, failed: $historyFailed, attempt: historyAttempt)
  }

  private static func sender(of message: MECONReaderAPI.Message) -> String {
    if message.direction == .outbound { return L10n.Settings.MeconBackend.Message.you }
    return message.senderLabel ?? ""
  }
}

/// Shown in place of a history that is not read yet.
struct BackendHistoryStatus: View {
  private typealias Strings = L10n.Chats.Chats.Backend.History
  let failed: Bool
  let retry: () -> Void

  var body: some View {
    VStack(spacing: 8) {
      if failed {
        Text(Strings.failed)
          .meconIdentifier(.historyFailed)
        Button(Strings.retry, action: retry)
          .meconIdentifier(.historyRetry)
      } else {
        ProgressView()
        Text(Strings.loading)
          .meconIdentifier(.historyLoading)
      }
    }
    .font(.footnote)
    .foregroundStyle(.secondary)
    .frame(maxWidth: .infinity)
  }
}

/// Reads a conversation's history while it is open: again after the account's lists were
/// read anew, when the stream comes back, and when the user asks.
private struct BackendHistoryLoading: ViewModifier {
  struct Key: Equatable {
    let loaded: Bool
    let live: Bool
    /// The account's lists hold the conversation.
    let listed: Bool
    /// No lists are on the way.
    let settled: Bool
    let attempt: Int
  }

  let model: MeconBackendModel
  let conversationID: String
  @Binding var failed: Bool
  let attempt: Int

  private var key: Key {
    let live = if case .live = model.syncStatus { true } else { false }
    let settled = switch model.syncStatus {
    case .live, .ended: true
    case nil: model.hasRestored
    case .connecting, .loading, .reconnecting, .reloading: false
    }
    return Key(
      loaded: model.snapshot?.isHistoryLoaded(conversationID) == true, live: live,
      listed: model.snapshot?.conversations.contains { $0.id == conversationID } == true,
      settled: settled, attempt: attempt
    )
  }

  func body(content: Content) -> some View {
    content.task(id: key) {
      failed = false
      guard !key.loaded else { return }
      // While the lists are on the way (a cold start from a push) it stays "loading".
      guard key.listed else {
        failed = key.settled
        return
      }
      let loaded = await model.loadHistory(conversationID: conversationID)
      guard !Task.isCancelled else { return }
      failed = !loaded
    }
  }
}

extension View {
  func loadsBackendHistory(model: MeconBackendModel, conversationID: String, failed: Binding<Bool>, attempt: Int) -> some View {
    modifier(BackendHistoryLoading(model: model, conversationID: conversationID, failed: failed, attempt: attempt))
  }
}
