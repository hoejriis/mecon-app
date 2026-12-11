import Foundation

/// How fresh the read model is, for the app to show.
public enum SyncStatus: Sendable, Equatable {
  /// Reading the snapshot or opening the stream.
  case connecting
  /// The stream is open; changes arrive as they happen.
  case live(since: Date)
  /// The stream was lost; the snapshot is kept and a reconnect follows.
  case reconnecting(attempt: Int, lastSyncedAt: Date?)
  /// The stream cannot continue faithfully (expired cursor, `resync_required`,
  /// `authorization_changed`); the snapshot is being read again.
  case reloading
  /// Synchronization stopped. The account's snapshot has been discarded unless the
  /// reason is `failed`.
  case ended(SyncEnd)
}

public enum SyncEnd: Sendable, Equatable {
  /// The session is no longer valid (401). Sign in again.
  case signedOut
  /// The Backend revoked the session: the `session_revoked` event, or a 401 whose code is
  /// `session_revoked` or `credential_revoked`. Sign in again.
  case revoked
  /// The session now belongs to another user; this account's data was discarded.
  case accountChanged
  /// A non-retryable error; the last snapshot is kept, marked stale.
  case failed(ReaderAPIError)
}

public enum SyncUpdate: Sendable, Equatable {
  case status(SyncStatus)
  case snapshot(ReadSnapshot)
}

/// Keeps one account's `ReadSnapshot` current from `GET /events`.
///
/// Envelopes carry no content, only which resource changed, so every event refetches
/// that resource's current state: replayed events are dropped by `event_id`, and events
/// out of order are harmless because the refetch reads what the Backend holds now.
/// Read-only: it never sends, and it never takes an observation as proof of delivery.
public actor AccountSync {
  /// Event ids remembered for dropping replays.
  public static let rememberedEventIDs = 1024
  /// Messages kept per conversation; older ones are dropped and `moreHistory` is set.
  public static let maximumMessagesPerConversation = 500
  /// Pages read back after an event to find a message already held.
  public static let maximumGapPages = 10

  public let scope: AccountScope
  public nonisolated let updates: AsyncStream<SyncUpdate>

  private let client: ReaderAPIClient
  private let loader: ReadModelLoader
  private let cache: ReadModelCache
  private let streamConfiguration: EventStreamConfiguration?
  private let now: @Sendable () -> Date
  private let continuation: AsyncStream<SyncUpdate>.Continuation

  private var seen: [String] = []
  private var seenSet = Set<String>()
  private var reloadPending = false
  private var lastSyncedAt: Date?
  public private(set) var status: SyncStatus = .connecting
  /// The id of the last event applied, for resuming after a relaunch.
  public private(set) var cursor: String?

  public init(
    client: ReaderAPIClient, scope: AccountScope, cache: ReadModelCache, resumeFrom cursor: String? = nil,
    messagesPerConversation: Int = 50, streamConfiguration: EventStreamConfiguration? = nil,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.client = client
    self.scope = scope
    self.cache = cache
    self.cursor = cursor
    self.streamConfiguration = streamConfiguration
    self.now = now
    loader = ReadModelLoader(client: client, messagesPerConversation: messagesPerConversation, now: now)
    (updates, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
  }

  public var snapshot: ReadSnapshot? {
    get async { await cache.snapshot(for: scope) }
  }

  /// Reads the snapshot if none is held, then follows the event stream until the
  /// session ends, the account changes, an error stops it, or the task is cancelled.
  public func run() async {
    defer { continuation.finish() }
    continuation.yield(.status(status))
    if await cache.snapshot(for: scope) == nil || cursor == nil {
      guard await reload() else { return }
    }
    var resume = cursor
    while !Task.isCancelled {
      do {
        for try await update in client.events(resumeFrom: resume, configuration: streamConfiguration) {
          switch update {
          case .connected:
            if reloadPending { guard await reload() else { return } }
            lastSyncedAt = now()
            set(.live(since: now()))
          case let .reconnecting(attempt, _, _):
            set(.reconnecting(attempt: attempt, lastSyncedAt: lastSyncedAt))
          case let .envelope(envelope):
            guard await apply(envelope) else { return }
          }
        }
        // The stream ends normally only after `session_revoked`, which `apply` handled.
        return
      } catch ReaderAPIError.gone {
        // Cursor expired: read the snapshot again and reconnect without a cursor.
        set(.reloading)
        guard await reload() else { return }
        resume = nil
        cursor = nil
      } catch is CancellationError {
        return
      } catch {
        await stop(on: error)
        return
      }
    }
  }

  // MARK: Events

  /// Applies one envelope; false when synchronization must stop.
  func apply(_ envelope: EventEnvelope) async -> Bool {
    // Checked before de-duplication: the Backend gives `session_revoked` the stream's
    // current cursor as its id, which is the id of the last event already applied.
    if envelope.kind == .sessionRevoked {
      await end(.revoked, discard: true)
      return false
    }
    guard remember(envelope.eventID) else { return true }
    cursor = envelope.eventID
    do {
      if reloadPending { guard await reload() else { return false } }
      switch envelope.kind {
      case .message, .conversation:
        guard let id = envelope.resourceID else { return true }
        try await refreshConversation(id)
      case .deviceStatus:
        try await refreshDevices()
      case .authorizationChanged, .resyncRequired:
        set(.reloading)
        guard await reload() else { return false }
        set(.live(since: now()))
      case .sessionRevoked, .attemptStatus, .unknown:
        return true
      }
      lastSyncedAt = now()
      return true
    } catch {
      if case ReaderAPIError.unauthenticated = error {
        await end(OfflineCache.isConfirmedRevocation(error) ? .revoked : .signedOut, discard: true)
        return false
      }
      // Keep the snapshot and read it again before the next change is applied.
      reloadPending = true
      return true
    }
  }

  /// False for an event id already applied. Remembers a bounded number of ids.
  private func remember(_ id: String) -> Bool {
    guard seenSet.insert(id).inserted else { return false }
    seen.append(id)
    if seen.count > Self.rememberedEventIDs {
      seenSet.remove(seen.removeFirst())
    }
    return true
  }

  private func refreshConversation(_ id: String) async throws {
    guard var snapshot = await cache.snapshot(for: scope) else { return }
    let conversation: Conversation
    do {
      conversation = try await client.conversation(id: id)
    } catch let error as ReaderAPIError where error.meansNoAccess {
      // Gone or no longer readable by this user: drop it with its history.
      snapshot.conversations.removeAll { $0.id == id }
      snapshot.messages[id] = nil
      snapshot.moreHistory.remove(id)
      try await publish(snapshot)
      return
    }
    guard conversation.id == id else { throw ReaderAPIError.decoding("conversation id mismatch") }

    let held = snapshot.messages[id] ?? []
    let heldIDs = Set(held.map(\.messageID))
    var fetched: [Message] = []
    var cursor: String?
    var reachedHeld = false
    var lastPageHadMore = false
    for _ in 0..<Self.maximumGapPages {
      let page = try await client.messages(conversationID: id, cursor: cursor, limit: loader.messagesPerConversation)
      fetched += page.items.filter { $0.conversationID == id }
      lastPageHadMore = page.nextCursor != nil
      if held.isEmpty || page.items.contains(where: { heldIDs.contains($0.messageID) }) { reachedHeld = true }
      guard !reachedHeld, let next = page.nextCursor else { break }
      cursor = next
    }
    // Older history exists when the held messages had more behind them, when nothing was
    // held and the Backend has more pages, or when a gap could not be closed. An unclosed
    // gap leaves no hole: only what was just read is kept.
    let more: Bool
    let base: [Message]
    if !reachedHeld, lastPageHadMore {
      (more, base) = (true, [])
    } else if held.isEmpty {
      (more, base) = (lastPageHadMore, [])
    } else {
      (more, base) = (snapshot.moreHistory.contains(id), held)
    }
    var merged = mergeNewestFirst(fetched, base)
    var trimmed = false
    if merged.count > Self.maximumMessagesPerConversation {
      merged.removeLast(merged.count - Self.maximumMessagesPerConversation)
      trimmed = true
    }

    if let index = snapshot.conversations.firstIndex(where: { $0.id == id }) {
      snapshot.conversations[index] = conversation
    } else {
      snapshot.conversations.append(conversation)
    }
    snapshot.messages[id] = merged
    if more || trimmed { snapshot.moreHistory.insert(id) } else { snapshot.moreHistory.remove(id) }
    try await publish(snapshot)
  }

  private func refreshDevices() async throws {
    guard var snapshot = await cache.snapshot(for: scope), snapshot.capabilities.isAvailable(.devices) else { return }
    var devices: [Device] = []
    var cursor: String?
    for _ in 0..<ReadModelLoader.maximumPages {
      let page = try await client.devices(cursor: cursor, limit: 200)
      devices += page.items
      guard let next = page.nextCursor else { break }
      cursor = next
    }
    var seen = Set<String>()
    snapshot.devices = devices.filter { seen.insert($0.id).inserted }
    try await publish(snapshot)
  }

  private func publish(_ snapshot: ReadSnapshot) async throws {
    try await cache.store(snapshot, for: scope)
    continuation.yield(.snapshot(snapshot))
  }

  // MARK: Reload and stop

  /// Reads the whole snapshot again. False when synchronization must stop.
  private func reload() async -> Bool {
    do {
      let snapshot = try await loader.load()
      guard snapshot.scope == scope else {
        await end(.accountChanged, discard: true)
        return false
      }
      try await publish(snapshot)
      reloadPending = false
      lastSyncedAt = now()
      return true
    } catch {
      await stop(on: error)
      return false
    }
  }

  private func stop(on error: Error) async {
    switch error {
    case ReadModelError.accountChanged: await end(.accountChanged, discard: true)
    case ReaderAPIError.unauthenticated where OfflineCache.isConfirmedRevocation(error): await end(.revoked, discard: true)
    case ReaderAPIError.unauthenticated: await end(.signedOut, discard: true)
    case let api as ReaderAPIError: await end(.failed(api), discard: false)
    default: await end(.failed(.transport(String(describing: error))), discard: false)
    }
  }

  private func end(_ reason: SyncEnd, discard: Bool) async {
    if discard {
      await cache.discard(scope)
      cursor = nil
    }
    set(.ended(reason))
  }

  private func set(_ status: SyncStatus) {
    guard self.status != status else { return }
    self.status = status
    continuation.yield(.status(status))
  }
}

/// Union by `message_id` (the fresh copy wins), newest first by `observed_at`.
func mergeNewestFirst(_ fresh: [Message], _ held: [Message]) -> [Message] {
  var byID: [String: Message] = [:]
  var order: [String] = []
  for message in fresh + held where byID[message.messageID] == nil {
    byID[message.messageID] = message
    order.append(message.messageID)
  }
  let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
  return order.compactMap { byID[$0] }.sorted {
    if $0.observedAt.date != $1.observedAt.date { return $0.observedAt.date > $1.observedAt.date }
    return position[$0.messageID]! < position[$1.messageID]!
  }
}

extension ReaderAPIError {
  /// 404 or 403: the resource is gone or this user may no longer read it.
  var meansNoAccess: Bool {
    switch self {
    case .notFound, .forbidden: true
    default: false
    }
  }
}
