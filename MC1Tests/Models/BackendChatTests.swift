import Foundation
@testable import MC1
import MC1Services
import MECONReaderAPI
import Testing

extension BackendChat {
  static func sample(
    conversationID: String = "conv_synthetic_1",
    scope: AccountScope = AccountScope(host: "reader.example.invalid", userID: "usr_synthetic_alice"),
    title: String = "Synthetic chat",
    kind: Target.Kind = .contact,
    unread: Int = 0,
    lastActivity: Date = Date(timeIntervalSince1970: 1_893_456_000)
  ) -> BackendChat {
    BackendChat(
      id: stableID(scope: scope, conversationID: conversationID), conversationID: conversationID, scope: scope,
      title: title, targetKind: kind, identityName: "Alice (synthetic)", unreadCount: unread,
      lastActivity: lastActivity, preview: "Synthetic hello"
    )
  }
}

@Suite("Backend conversations in Chats")
@MainActor
struct BackendChatTests {
  private let alice = AccountScope(host: "reader.example.invalid", userID: "usr_synthetic_alice")

  @Test
  func `the id is stable per host, user and conversation`() {
    let id = BackendChat.stableID(scope: alice, conversationID: "conv_1")
    #expect(id == BackendChat.stableID(scope: alice, conversationID: "conv_1"))
    #expect(id == BackendChat.stableID(scope: AccountScope(host: "READER.example.invalid", userID: "usr_synthetic_alice"), conversationID: "conv_1"))
    #expect(id != BackendChat.stableID(scope: alice, conversationID: "conv_2"))
    #expect(id != BackendChat.stableID(scope: AccountScope(host: "other.example.invalid", userID: "usr_synthetic_alice"), conversationID: "conv_1"))
    #expect(id != BackendChat.stableID(scope: AccountScope(host: "reader.example.invalid", userID: "usr_synthetic_carol"), conversationID: "conv_1"))
    // No separator ambiguity: "a" + "bc" is not "ab" + "c".
    #expect(BackendChat.stableID(scope: AccountScope(host: "h", userID: "a"), conversationID: "bc")
      != BackendChat.stableID(scope: AccountScope(host: "h", userID: "ab"), conversationID: "c"))
    #expect(id.uuidString.dropFirst(14).first == "5", "a version 5 layout")
  }

  @Test
  func `a Backend Public row is titled apart from the radio Public row`() {
    let backend = BackendChat.sample(conversationID: "pub", title: "Public", kind: .channel)
    let radioTitle = "Public"
    #expect(backend.title == radioTitle)
    #expect(backend.displayTitle != radioTitle)
    #expect(backend.displayTitle.contains("Public"))
    #expect(backend.displayTitle.contains("Backend"))
    #expect(BackendChat.displayTitle(forTitle: "Public") == backend.displayTitle)
  }

  @Test
  func `filters follow the radio list's rules`() {
    let direct = BackendChat.sample(conversationID: "d", title: "Bob (synthetic)", kind: .contact, unread: 1)
    let channel = BackendChat.sample(conversationID: "c", title: "Ops (synthetic)", kind: .channel)
    let chats = [direct, channel]
    #expect(chats.filtered(by: .all, searchText: "") == chats)
    #expect(chats.filtered(by: .unread, searchText: "") == [direct])
    #expect(chats.filtered(by: .directMessages, searchText: "") == [direct])
    #expect(chats.filtered(by: .channels, searchText: "") == [channel])
    #expect(chats.filtered(by: .rooms, searchText: "").isEmpty)
    // A search is scoped by the filter and matches the trimmed text against the title.
    #expect(chats.filtered(by: .all, searchText: "ops") == [channel])
    #expect(chats.filtered(by: .unread, searchText: "ops") == [channel])
    #expect(chats.filtered(by: .channels, searchText: " ops ") == [channel])
    #expect(chats.filtered(by: .directMessages, searchText: "ops").isEmpty)
    #expect(chats.filtered(by: .rooms, searchText: "ops").isEmpty)
    #expect(chats.filtered(by: .all, searchText: "synthetic") == chats)
    #expect(chats.filtered(by: .all, searchText: "   ").isEmpty)
    #expect(chats.filtered(by: .all, searchText: "zzz").isEmpty)
  }

  @Test
  func `a backend route is never matched to a radio conversation`() {
    let route = ChatRoute.backend(.sample())
    #expect(route.kind == .backend)
    #expect(route.chatConversationType == nil)
    #expect(route.toConversation() == nil)
    #expect(route.refreshedPayload(from: [], retainingDirectContactIDs: []) == route)
  }

  @Test
  func `an open backend conversation closes when the account no longer has it`() {
    let navigation = NavigationCoordinator()
    let chat = BackendChat.sample(unread: 3)
    navigation.setChatsRoute(.backend(chat))

    let updated = BackendChat.sample(unread: 0)
    navigation.refreshBackendSelection(from: [updated])
    guard case let .backend(current)? = navigation.chatsSelectedRoute else {
      Issue.record("the route was closed although the conversation is still there")
      return
    }
    #expect(current.unreadCount == 0, "the payload is refreshed")

    // Signed out, revoked or another user: nothing of the old account stays open.
    navigation.refreshBackendSelection(from: [])
    #expect(navigation.chatsSelectedRoute == nil)

    // Another user's conversation of the same id is not the same conversation.
    navigation.setChatsRoute(.backend(chat))
    let carol = AccountScope(host: "reader.example.invalid", userID: "usr_synthetic_carol")
    navigation.refreshBackendSelection(from: [.sample(scope: carol)])
    #expect(navigation.chatsSelectedRoute == nil)
  }

  @Test
  func `a radio route is untouched by the Backend refresh`() {
    let navigation = NavigationCoordinator()
    let channel = ChannelDTO(
      id: UUID(), radioID: UUID(), index: 1, name: "General", secret: Data(), isEnabled: true,
      lastMessageDate: nil, unreadCount: 0, unreadMentionCount: 0, notificationLevel: .all
    )
    navigation.setChatsRoute(.channel(channel))
    navigation.refreshBackendSelection(from: [])
    #expect(navigation.chatsSelectedRoute == .channel(channel))
  }
}
