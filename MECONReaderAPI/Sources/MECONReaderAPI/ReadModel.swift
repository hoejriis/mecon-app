import Foundation

/// Whose data a read model holds: one user on one Backend host. Nothing loaded for one
/// scope is ever returned for another.
public struct AccountScope: Sendable, Hashable, CustomStringConvertible {
  public var host: String
  public var userID: String

  public init(host: String, userID: String) {
    self.host = host.lowercased()
    self.userID = userID
  }

  public var description: String {
    "\(userID)@\(host)"
  }
}

/// How the read model sorts an identity: primary or alternate when send-authorized,
/// otherwise receive-only or device-absent. Read-only: it decides nothing about sending.
public enum IdentityRole: Sendable, Equatable {
  /// The caller's primary identity (send-authorized).
  case primary
  /// Another send-authorized identity.
  case alternate
  /// The Backend reports the identity but grants no send on it.
  case receiveOnly
  /// Sending would be allowed, but no assigned device holds the identity.
  case deviceAbsent
}

/// How far a list of many pages has come. What is missing from it is known only when it is
/// `loaded`.
public enum ListReadState: Sendable, Equatable {
  /// The first page is held, the rest is being read.
  case loading
  case loaded
  /// The last read failed; it is tried again when the stream next connects, or when asked.
  case failed
}

/// A read-only picture of one account at one moment: the session, its devices,
/// identities, conversations, contacts and channels, and the history of the conversations
/// read so far.
public struct ReadSnapshot: Sendable, Equatable {
  public var scope: AccountScope
  public var user: Session.User
  public var capabilities: ReaderCapabilities
  public var devices: [Device]
  public var identities: [Identity]
  public var conversations: [Conversation]
  public var contacts: [Contact]
  /// The contacts can be many pages, so a first load publishes the lists with the first page.
  public var contactsState: ListReadState = .loaded
  public var channels: [Channel]
  /// Messages per conversation id, newest first (as the Backend lists them). A conversation
  /// with no entry has not had its history read: that is not an empty history.
  public var messages: [String: [Message]]
  /// Conversations with more history than was loaded.
  public var moreHistory: Set<String>
  /// Lists the Backend does not serve yet (M2 drafts answer 404); shown as empty.
  public var unservedLists: Set<String>
  public var loadedAt: Date

  public func role(of identity: Identity) -> IdentityRole {
    switch identity.sendAuthorization {
    case .receiveOnly: return .receiveOnly
    case .deviceAbsent: return .deviceAbsent
    case .authorized: break
    case nil: if !identity.canSend { return .receiveOnly }
    }
    return identity.id == primaryIdentity?.id ? .primary : .alternate
  }

  /// The identity the Backend marks primary; on an older Backend without the marker, the
  /// lowest-id sendable identity (the rule the contract states for the marker).
  public var primaryIdentity: Identity? {
    if let marked = identities.first(where: { $0.primary == true }) { return marked }
    guard !identities.contains(where: { $0.primary != nil }) else { return nil }
    return identities.filter { $0.canSend && ($0.sendAuthorization ?? .authorized) == .authorized }
      .min { $0.id < $1.id }
  }

  public func identities(onDevice deviceID: String) -> [Identity] {
    identities.filter { $0.deviceID == deviceID }
  }

  /// Whether `target` is a contact missing here after a read of the contacts that failed: the
  /// Backend may list it, and reading them again may bring it.
  public func couldNotRead(_ target: Target) -> Bool {
    target.kind == .contact && contactsState == .failed && !contacts.contains { $0.id == target.id }
  }

  /// Conversations of one identity, most recent activity first.
  public func conversations(of identityID: String) -> [Conversation] {
    conversations.filter { $0.identityID == identityID }
      .sorted { $0.lastActivityAt.date > $1.lastActivityAt.date }
  }

  public func history(of conversationID: String) -> [Message] {
    messages[conversationID] ?? []
  }

  /// False until the conversation's latest page was read.
  public func isHistoryLoaded(_ conversationID: String) -> Bool {
    messages[conversationID] != nil
  }
}

/// Builds a `ReadSnapshot` from one client. Read-only: it sends nothing but GETs.
public struct ReadModelLoader: Sendable {
  /// Pages followed per list before the loader stops, so a Backend that never ends a
  /// cursor chain cannot keep it reading forever.
  public static let maximumPages = 50

  public let client: ReaderAPIClient
  public var messagesPerConversation: Int
  public var now: @Sendable () -> Date

  public init(client: ReaderAPIClient, messagesPerConversation: Int = 50, now: @escaping @Sendable () -> Date = Date.init) {
    self.client = client
    self.messagesPerConversation = min(max(messagesPerConversation, 1), 200)
    self.now = now
  }

  /// Reads the account's lists. No messages are read here: there is one request per
  /// conversation, so each history is read when it is wanted (`history(of:)`).
  public func load() async throws -> ReadSnapshot {
    try await loadLists(allContacts: true).snapshot
  }

  /// The same; without `allContacts` only their first page, and where the rest of them starts.
  func loadLists(allContacts: Bool) async throws -> (snapshot: ReadSnapshot, moreContacts: String?) {
    let session = try await ReaderAPIPhaseLog.measure(.session) { try await client.session() }
    let capabilities = ReaderCapabilities(session: session)
    let scope = AccountScope(host: client.host, userID: session.user.id)
    var unserved = Set<String>()

    var devices: [Device] = []
    if capabilities.isAvailable(.devices) {
      devices = try await ReaderAPIPhaseLog.measure(.devices, count: \.count) {
        try await all { try await client.devices(cursor: $0, limit: 200) }
      }
    }

    var identities: [Identity] = []
    var conversations: [Conversation] = []
    var contacts: [Contact] = []
    var moreContacts: String?
    var channels: [Channel] = []

    if capabilities.isAvailable(.messaging) {
      identities = try await ReaderAPIPhaseLog.measure(.identities, count: \.count) { try await all { _ in try await client.identities() } }
      conversations = try await ReaderAPIPhaseLog.measure(.conversations, count: \.count) {
        try await all { try await client.conversations(cursor: $0, limit: 200) }
      }
      contacts = try await draft("contacts", &unserved) {
        let (read, more) = try await self.contacts(pages: allContacts ? Self.maximumPages : 1)
        if !allContacts { moreContacts = more }
        return read
      }
      channels = try await ReaderAPIPhaseLog.measure(.channels, count: \.count) {
        try await draft("channels", &unserved) { try await all { _ in try await client.channels() } }
      }
    }

    try await confirm(userID: session.user.id, as: .confirm)

    let snapshot = ReadSnapshot(
      scope: scope, user: session.user, capabilities: capabilities, devices: devices,
      identities: identities, conversations: conversations, contacts: contacts, contactsState: moreContacts == nil ? .loaded : .loading,
      channels: channels, messages: [:], moreHistory: [], unservedLists: unserved, loadedAt: now()
    )
    return (snapshot, moreContacts)
  }

  /// Up to `pages` pages of contacts from `cursor` on, and the cursor of the page after them.
  /// One page after another: a page's cursor comes only with the page before it.
  func contacts(from cursor: String? = nil, pages: Int = Self.maximumPages) async throws -> (read: [Contact], more: String?) {
    try await ReaderAPIPhaseLog.measure(.contacts, count: \.read.count) {
      try await follow(from: cursor, pages: pages) { try await client.contacts(cursor: $0, limit: 200) }
    }
  }

  /// The latest page of one conversation, and whether older messages exist.
  public func history(of conversationID: String) async throws -> (messages: [Message], more: Bool) {
    try await ReaderAPIPhaseLog.measure(.history, count: \.messages.count) {
      let page = try await client.messages(conversationID: conversationID, limit: messagesPerConversation)
      // A message filed under another conversation is dropped, never shown here.
      let messages = dedupe(page.items.filter { $0.conversationID == conversationID }, by: \.messageID)
      return (messages: messages, more: page.nextCursor != nil)
    }
  }

  /// The session must still be the same user after the reads: a sign-in as someone
  /// else in between would otherwise file their data under this scope.
  func confirm(userID: String, as step: ReaderAPIPhase.Name) async throws {
    try await ReaderAPIPhaseLog.measure(step) {
      let after = try await client.session()
      guard after.user.id == userID else { throw ReadModelError.accountChanged }
    }
  }

  /// Follows `next_cursor` until it ends (or `maximumPages`), dropping repeated ids.
  private func all<Item: Identifiable>(_ fetch: (String?) async throws -> Page<Item>) async throws -> [Item] where Item.ID == String {
    try await follow(from: nil, pages: Self.maximumPages, fetch).read
  }

  /// The same from `cursor` on, for at most `pages` pages; also the cursor left when it stopped
  /// there.
  private func follow<Item: Identifiable>(
    from start: String?, pages: Int, _ fetch: (String?) async throws -> Page<Item>
  ) async throws -> (read: [Item], more: String?) where Item.ID == String {
    var items: [Item] = []
    var cursor = start
    var more: String?
    var seenCursors = Set<String>()
    if let start { seenCursors.insert(start) }
    for _ in 0..<pages {
      let page = try await fetch(cursor)
      items += page.items
      more = nil
      guard let next = page.nextCursor, seenCursors.insert(next).inserted else { break }
      cursor = next
      more = next
    }
    return (dedupe(items, by: \.id), more)
  }

  private func draft<T>(_ name: String, _ unserved: inout Set<String>, _ body: () async throws -> [T]) async throws -> [T] {
    do {
      return try await body()
    } catch ReaderAPIError.notFound {
      unserved.insert(name)
      return []
    }
  }
}

func dedupe<T>(_ items: [T], by key: KeyPath<T, String>) -> [T] {
  var seen = Set<String>()
  return items.filter { seen.insert($0[keyPath: key]).inserted }
}

public enum ReadModelError: Error, Sendable, Equatable {
  /// The session changed user while the snapshot was read; nothing was kept.
  case accountChanged
  /// A snapshot was offered for a scope other than the one asked for.
  case scopeMismatch
}

/// Holds the latest snapshot per account and hands one out only for its own scope.
/// Signing out or a session ending discards that account's snapshot.
public actor ReadModelCache {
  private var snapshots: [AccountScope: ReadSnapshot] = [:]
  /// Grows with every change. Taken before the contacts are asked for, it tells whether the
  /// caller changed them since.
  public private(set) var revision = 0
  /// The revision of the last change the caller made to an account's contacts.
  private var contactsChanged: [AccountScope: Int] = [:]

  public init() {}

  public func store(_ snapshot: ReadSnapshot, for scope: AccountScope) throws {
    guard snapshot.scope == scope else { throw ReadModelError.scopeMismatch }
    snapshots[scope] = snapshot
  }

  public func snapshot(for scope: AccountScope) -> ReadSnapshot? {
    snapshots[scope]
  }

  /// Changes the held snapshot in one step, so two readers that finish at once cannot
  /// overwrite each other's result. Nil, with nothing stored, when none is held. The
  /// revision grows with every change.
  @discardableResult
  public func update(
    for scope: AccountScope, _ change: @Sendable (inout ReadSnapshot) -> Void
  ) -> (snapshot: ReadSnapshot, revision: Int)? {
    guard var snapshot = snapshots[scope] else { return nil }
    change(&snapshot)
    guard snapshot.scope == scope else { return nil }
    snapshots[scope] = snapshot
    revision += 1
    return (snapshot, revision)
  }

  /// The same for a change the caller made to the contacts at the Backend: an edit, or an applied
  /// write. A page read before it still holds what was there before, so contacts whose read began
  /// earlier are not stored any more.
  @discardableResult
  public func contactsChanged(
    for scope: AccountScope, _ change: @Sendable (inout ReadSnapshot) -> Void = { _ in }
  ) -> (snapshot: ReadSnapshot, revision: Int)? {
    revision += 1
    contactsChanged[scope] = revision
    return update(for: scope, change)
  }

  /// The same for contacts whose read began at revision `start`. Nil, with nothing stored, also
  /// when the caller changed the contacts since.
  @discardableResult
  public func update(
    for scope: AccountScope, contactsReadSince start: Int, _ change: @Sendable (inout ReadSnapshot) -> Void
  ) -> (snapshot: ReadSnapshot, revision: Int)? {
    isCurrent(start, scope) ? update(for: scope, change) : nil
  }

  /// Puts `snapshot` in place of the one held. Nil, with nothing stored, when the caller changed
  /// the contacts since their read began at `start`, or when `snapshot` has only a part of them and
  /// the one held has them all.
  func replace(with snapshot: ReadSnapshot, contactsReadSince start: Int) -> (snapshot: ReadSnapshot, revision: Int)? {
    let shrinks = snapshot.contactsState != .loaded && snapshots[snapshot.scope]?.contactsState == .loaded
    guard !shrinks, isCurrent(start, snapshot.scope) else { return nil }
    snapshots[snapshot.scope] = snapshot
    revision += 1
    return (snapshot, revision)
  }

  private func isCurrent(_ start: Int, _ scope: AccountScope) -> Bool {
    (contactsChanged[scope] ?? 0) <= start
  }

  public func discard(_ scope: AccountScope) {
    snapshots[scope] = nil
  }

  /// Drops every account on a host (endpoint removed).
  public func discard(host: String) {
    let host = host.lowercased()
    snapshots = snapshots.filter { $0.key.host != host }
  }

  public func discardAll() {
    snapshots.removeAll()
  }

  public var scopes: Set<AccountScope> {
    Set(snapshots.keys)
  }
}

extension Device: Identifiable {}
extension Identity: Identifiable {}
extension Conversation: Identifiable {}
extension Contact: Identifiable {}
extension Channel: Identifiable {}
