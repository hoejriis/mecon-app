import CryptoKit
import Foundation
import MECONReaderAPI

/// A conversation the signed-in MECON Backend account reads, listed in Chats beside the
/// radio's own conversations. Read-only.
///
/// It is never merged with a radio conversation: the contract offers no canonical id that
/// proves a Backend conversation and a radio conversation are the same, and a shared
/// display name proves nothing. So each source keeps its own row, marked with its source.
struct BackendChat: Hashable, Sendable {
  /// Stable per endpoint host, user and conversation, so a selection survives a refresh
  /// and never matches another account's conversation of the same id.
  let id: UUID
  let conversationID: String
  let scope: AccountScope
  let title: String
  let targetKind: Target.Kind
  /// The identity the conversation belongs to, as the Backend names it.
  let identityName: String?
  let unreadCount: Int
  /// The Backend capped `unreadCount`: the true count is higher, so it reads as "N+".
  var unreadCountCapped = false
  let lastActivity: Date
  /// The newest message's text, when the first history page holds one.
  let preview: String?
  /// False while the history is not read: no preview then does not mean no messages.
  var isHistoryLoaded = true

  /// The row's second line.
  var previewText: String {
    if let preview { return preview }
    return isHistoryLoaded ? L10n.Chats.Chats.Row.noMessages : L10n.Chats.Chats.Backend.Row.loading
  }

  var isUnread: Bool {
    unreadCount > 0
  }

  /// The title with its source named, so a Backend conversation never reads the same as a
  /// radio conversation of the same name (both may be called "Public") in the list or in
  /// the conversation's own title.
  var displayTitle: String {
    Self.displayTitle(forTitle: title)
  }

  nonisolated static func displayTitle(forTitle title: String) -> String {
    L10n.Chats.Chats.Backend.titled(title)
  }

  /// Every conversation of the snapshot, newest activity first.
  ///
  /// - Parameter scope: the scope the ids are named under; the snapshot's own (endpoint
  ///   host and user) by default. Discovery names them by Deployment, so an open chat stays
  ///   open when the account moves to another endpoint of the Deployment.
  static func chats(from snapshot: ReadSnapshot, scope: AccountScope? = nil) -> [BackendChat] {
    let scope = scope ?? snapshot.scope
    let names = Dictionary(snapshot.identities.map { ($0.id, $0.displayName) }) { first, _ in first }
    return snapshot.conversations.map { conversation in
      BackendChat(
        id: stableID(scope: scope, conversationID: conversation.id),
        conversationID: conversation.id,
        scope: scope,
        title: conversation.title,
        targetKind: conversation.target.kind,
        identityName: names[conversation.identityID],
        unreadCount: conversation.unreadCount,
        unreadCountCapped: conversation.unreadCountCapped,
        lastActivity: conversation.lastActivityAt.date,
        preview: snapshot.history(of: conversation.id).first?.content.text,
        isHistoryLoaded: snapshot.isHistoryLoaded(conversation.id)
      )
    }
    .sorted { $0.lastActivity == $1.lastActivity ? $0.conversationID < $1.conversationID : $0.lastActivity > $1.lastActivity }
  }

  /// The conversations kept in the offline cache, newest activity first, named under `scope`
  /// like the online ones so an open chat keeps its id. No unread counts are kept.
  static func chats(fromCache contents: OfflineCacheContents, scope: AccountScope) -> [BackendChat] {
    let names = Dictionary((contents.identities ?? []).map { ($0.id, $0.displayName) }) { first, _ in first }
    return contents.conversations.map { conversation in
      BackendChat(
        id: stableID(scope: scope, conversationID: conversation.id),
        conversationID: conversation.id,
        scope: scope,
        title: conversation.title,
        targetKind: conversation.targetKind,
        identityName: names[conversation.identityID],
        unreadCount: 0,
        lastActivity: conversation.lastActivityAt,
        preview: contents.history.last { $0.conversationID == conversation.id }?.text
      )
    }
    .sorted { $0.lastActivity == $1.lastActivity ? $0.conversationID < $1.conversationID : $0.lastActivity > $1.lastActivity }
  }

  /// A name-based UUID (version 5 layout) over the account scope and conversation id.
  static func stableID(scope: AccountScope, conversationID: String) -> UUID {
    let key = "\(scope.host)\u{0}\(scope.userID)\u{0}\(conversationID)"
    var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0F) | 0x50
    bytes[8] = (bytes[8] & 0x3F) | 0x80
    return UUID(uuid: (
      bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
      bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    ))
  }
}

extension [BackendChat] {
  /// The same rules as the radio list: a search is scoped by the selected filter (all and
  /// unread search everything) and matches the trimmed text against the title, and a blank
  /// search matches nothing; rooms are a radio concept, so the rooms filter lists no Backend
  /// conversation.
  func filtered(by filter: ChatFilter, searchText: String) -> [BackendChat] {
    if !searchText.isEmpty {
      let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return [] }
      let scoped: [BackendChat] = switch filter {
      case .all, .unread: self
      case .directMessages: self.filter { $0.targetKind == .contact }
      case .channels: self.filter { $0.targetKind == .channel }
      case .rooms: []
      }
      return scoped.filter { $0.title.localizedStandardContains(trimmed) }
    }
    switch filter {
    case .all: return self
    case .unread: return self.filter(\.isUnread)
    case .directMessages: return self.filter { $0.targetKind == .contact }
    case .channels: return self.filter { $0.targetKind == .channel }
    case .rooms: return []
    }
  }
}
