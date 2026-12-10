import Foundation
import MC1Services

enum ChatRoute: Hashable {
  case direct(ContactDTO)
  case channel(ChannelDTO)
  case room(RemoteNodeSessionDTO)
  /// A read-only conversation of the signed-in MECON Backend account.
  case backend(BackendChat)

  enum Kind: UInt8, Hashable {
    case direct
    case channel
    case room
    case backend
  }

  var kind: Kind {
    switch self {
    case .direct:
      .direct
    case .channel:
      .channel
    case .room:
      .room
    case .backend:
      .backend
    }
  }

  var conversationID: UUID {
    switch self {
    case let .direct(contact):
      contact.id
    case let .channel(channel):
      channel.id
    case let .room(session):
      session.id
    case let .backend(chat):
      chat.id
    }
  }

  static func == (lhs: ChatRoute, rhs: ChatRoute) -> Bool {
    lhs.kind == rhs.kind && lhs.conversationID == rhs.conversationID
  }

  func hash(into hasher: inout Hasher) {
    hasher.combine(kind)
    hasher.combine(conversationID)
  }

  init(conversation: Conversation) {
    switch conversation {
    case let .direct(contact):
      self = .direct(contact)
    case let .channel(channel):
      self = .channel(channel)
    case let .room(session):
      self = .room(session)
    }
  }

  /// The conversation payload to prefetch for this route, or `nil` for rooms and
  /// Backend conversations, which use separate views with their own load paths.
  var chatConversationType: ChatConversationType? {
    switch self {
    case let .direct(contact):
      .dm(contact)
    case let .channel(channel):
      .channel(channel)
    case .room, .backend:
      nil
    }
  }

  var roomIsConnected: Bool? {
    guard case let .room(session) = self else { return nil }
    return session.isConnected
  }

  /// The radio conversation of this route; nil for a Backend conversation, which is
  /// not a radio conversation.
  func toConversation() -> Conversation? {
    switch self {
    case let .direct(contact):
      .direct(contact)
    case let .channel(channel):
      .channel(channel)
    case let .room(session):
      .room(session)
    case .backend:
      nil
    }
  }

  func refreshedPayload(
    from conversations: [Conversation],
    retainingDirectContactIDs: Set<UUID>?
  ) -> ChatRoute? {
    // The radio list does not hold Backend conversations; `refreshedBackendPayload` does.
    if case .backend = self { return self }
    if let match = conversations.first(where: { conversation in
      let route = ChatRoute(conversation: conversation)
      return route.kind == kind && route.conversationID == conversationID
    }) {
      return ChatRoute(conversation: match)
    }
    guard case let .direct(contact) = self else { return nil }
    // A nil set means the contact fetch did not complete. An empty set means
    // it completed with no contacts, which closes a messageless direct.
    guard let retainingDirectContactIDs else { return self }
    return retainingDirectContactIDs.contains(contact.id) ? self : nil
  }

  /// A Backend route against the account's current conversations: the refreshed payload,
  /// or nil when the conversation is gone (signed out, revoked, another user). Other
  /// routes are returned unchanged.
  func refreshedBackendPayload(from chats: [BackendChat]) -> ChatRoute? {
    guard case let .backend(chat) = self else { return self }
    return chats.first { $0.id == chat.id }.map(ChatRoute.backend)
  }
}
