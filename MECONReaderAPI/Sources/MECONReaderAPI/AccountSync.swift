import Foundation

/// How fresh the read model is, for the app to show.
public enum SyncStatus: Sendable, Equatable {
  /// Opening the event stream.
  case connecting
  /// Reading the account's lists, before there is a snapshot to show.
  case loading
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
///
/// The load is staged: the account's lists are published first, then the stream opens. Of the
/// contacts, which can be many pages, a first load waits for the first page only.
/// A conversation's messages are read when asked for (`loadHistory(of:)`); the most
/// recent few are also read in the background once the stream is live.
/// Read-only: it never sends, and it never takes an observation as proof of delivery.
public actor AccountSync {
  /// Event ids remembered for dropping replays.
  public static let rememberedEventIDs = 1024
  /// Messages kept per conversation; older ones are dropped and `moreHistory` is set.
  public static let maximumMessagesPerConversation = 500
  /// Pages read back after an event to find a message already held.
  public static let maximumGapPages = 10
  /// Conversations whose history is read in the background, by default.
  public static let prefetchedConversations = 10
  /// Background history reads in flight at once.
  public static let maximumConcurrentPrefetches = 3
  /// The shortest time between two reloads asked for with `requestReload()`.
  public static let minimumRequestedReloadInterval: TimeInterval = 30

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
  /// The pending reload was asked for with `requestReload()`: a failure that may pass leaves
  /// it owed instead of ending synchronization.
  private var pendingReloadIsRequested = false
  /// The last full read asked for; the next one waits for it, so that an older read is
  /// never stored over a newer one.
  private var lastReload: Task<Bool, Never>?
  private var reloadsUnderWay = 0
  /// The reload asked for with `requestReload()` that is under way.
  private var requestedReload: Task<Void, Never>?
  private var lastRequestedReload: Date?
  private var streamConnected = false
  /// An event's change is being read.
  private var applying = false
  private var lastSyncedAt: Date?
  private let prefetchLimit: Int
  /// Grows with every full read, so a history read that started before it is not filed.
  private var generation = 0
  private var publishedRevision = 0
  private var following: Task<Void, Never>?
  private var prefetching: Task<Void, Never>?
  private var historyLoads: [String: Task<Bool, Never>] = [:]
  private var contactsLoad: Task<Bool, Never>?
  /// Where the contacts go on after the first page of the full read numbered `generation`.
  private var moreContacts: (cursor: String, generation: Int)?
  private var finished = false
  public private(set) var status: SyncStatus = .connecting
  /// The id of the last event applied, for resuming after a relaunch.
  public private(set) var cursor: String?

  /// The cursor a new sync may resume from: nil when the change of an event up to
  /// `cursor` was never read, so that the lists are read again instead of skipping it.
  public var resumeCursor: String? {
    applying || reloadPending ? nil : cursor
  }

  public init(
    client: ReaderAPIClient, scope: AccountScope, cache: ReadModelCache, resumeFrom cursor: String? = nil,
    messagesPerConversation: Int = 50, prefetch: Int = AccountSync.prefetchedConversations,
    streamConfiguration: EventStreamConfiguration? = nil,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.client = client
    self.scope = scope
    self.cache = cache
    self.cursor = cursor
    prefetchLimit = max(prefetch, 0)
    self.streamConfiguration = streamConfiguration
    self.now = now
    loader = ReadModelLoader(client: client, messagesPerConversation: messagesPerConversation, now: now)
    (updates, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
  }

  public var snapshot: ReadSnapshot? {
    get async { await cache.snapshot(for: scope) }
  }

  /// Reads the account's lists if none are held, then follows the event stream until the
  /// session ends, the account changes, an error stops it, or the task is cancelled.
  public func run() async {
    continuation.yield(.status(status))
    // A task of its own, so that a history read that ends the account also ends the stream.
    let task = Task { await follow() }
    following = task
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    finished = true
    requestedReload?.cancel()
    // It stores what it reads, so it ends before `run` does.
    await requestedReload?.value
    prefetching?.cancel()
    contactsLoad?.cancel()
    for load in historyLoads.values {
      load.cancel()
    }
    continuation.finish()
  }

  private func follow() async {
    if await cache.snapshot(for: scope) == nil || cursor == nil {
      set(.loading)
      guard await reload() else { return }
      set(.connecting)
    }
    var resume = cursor
    while !Task.isCancelled {
      // When the connect under way, or the connected stream, began. After a loss it restarts at
      // `.reconnecting`, before the backoff wait, so a reconnect's duration includes that wait.
      var streamStep = ContinuousClock.now
      do {
        for try await update in client.events(resumeFrom: resume, configuration: streamConfiguration) {
          switch update {
          case .connected:
            ReaderAPIPhaseLog.report(.stream, since: streamStep)
            streamStep = ContinuousClock.now
            streamConnected = true
            await awaitRequestedReload()
            guard !hasEnded, await readOwedReload() else { return reportStreamClosed(since: streamStep) }
            lastSyncedAt = now()
            set(.live(since: now()))
            startPrefetch()
            await startContacts()
          case let .reconnecting(attempt, _, reason):
            ReaderAPIPhaseLog.report(.stream, since: streamStep, outcome: .failed(reason))
            streamStep = ContinuousClock.now
            streamConnected = false
            set(.reconnecting(attempt: attempt, lastSyncedAt: lastSyncedAt))
          case let .envelope(envelope):
            guard await apply(envelope) else { return reportStreamClosed(since: streamStep) }
          }
        }
        // The stream ends normally only after `session_revoked`, which `apply` handled, or when this task is cancelled.
        ReaderAPIPhaseLog.report(.stream, since: streamStep, outcome: .cancelled)
        return
      } catch let ReaderAPIError.gone(body) {
        ReaderAPIPhaseLog.report(.stream, since: streamStep, outcome: .failed(.gone(body)))
        // Cursor expired: read the snapshot again and reconnect without a cursor.
        streamConnected = false
        set(.reloading)
        guard await reload() else { return }
        resume = nil
        cursor = nil
      } catch is CancellationError {
        ReaderAPIPhaseLog.report(.stream, since: streamStep, outcome: .cancelled)
        return
      } catch {
        ReaderAPIPhaseLog.report(.stream, since: streamStep, outcome: .failed(error as? ReaderAPIError))
        await stop(on: error)
        return
      }
    }
  }

  /// Reports the end of a stream that this side closed, with what ended synchronization; cancelled when nothing did.
  private func reportStreamClosed(since start: ContinuousClock.Instant) {
    let outcome: ReaderAPIPhase.Outcome = switch status {
    case .ended(.revoked), .ended(.signedOut): .failed(.unauthenticated(nil))
    case .ended(.accountChanged): .failed(nil)
    case let .ended(.failed(error)): .failed(error)
    case .connecting, .loading, .live, .reconnecting, .reloading: .cancelled
    }
    ReaderAPIPhaseLog.report(.stream, since: start, outcome: outcome)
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
    applying = true
    defer { applying = false }
    do {
      // A requested reload under way ends first: the change is applied on what it read.
      await awaitRequestedReload()
      if hasEnded { return false }
      if reloadPending {
        guard await owedReload() else { return false }
        startPrefetch()
      }
      switch envelope.kind {
      case .message, .conversation:
        guard let id = envelope.resourceID else { return true }
        try await refreshConversation(id, newMessage: envelope.kind == .message)
      case .deviceStatus:
        try await refreshDevices()
      case .authorizationChanged, .resyncRequired:
        set(.reloading)
        // Still owed if this read is cut off.
        reloadPending = true
        pendingReloadIsRequested = false
        guard await reload() else { return false }
        set(.live(since: now()))
        startPrefetch()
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
      pendingReloadIsRequested = false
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

  // MARK: Requested reload

  /// Asks for the whole snapshot to be read again, as after `authorization_changed`: for a
  /// caller that learns by other means that what is held is out of date. Returns at once.
  ///
  /// Nothing is started while a reload is pending or running, nor within
  /// `minimumRequestedReloadInterval` of the last requested one, nor before `run` or after
  /// synchronization ended.
  public func requestReload() {
    guard following != nil, !finished, !hasEnded, requestedReload == nil, reloadsUnderWay == 0 else { return }
    let asked = now()
    if let last = lastRequestedReload, asked.timeIntervalSince(last) < Self.minimumRequestedReloadInterval { return }
    lastRequestedReload = asked
    startRequestedReload()
  }

  /// Reads the whole snapshot again after a change the caller made, such as an accepted
  /// device. Returns once the read has ended, whether or not it succeeded; one that fails for
  /// a while stays owed, as with `requestReload()`.
  ///
  /// Never dropped for a read already under way, which may have been answered before the
  /// change: this one follows it.
  public func reloadAfterChange() async {
    guard !finished, !hasEnded else { return }
    guard following != nil else {
      // `run` reads it once the stream is connected, if not before.
      if !reloadPending { pendingReloadIsRequested = true }
      reloadPending = true
      return
    }
    await requestedReload?.value
    _ = await lastReload?.value
    guard !finished, !hasEnded else { return }
    // One requested meanwhile began after the change.
    if requestedReload == nil { startRequestedReload() }
    await requestedReload?.value
  }

  private func startRequestedReload() {
    let before = status
    set(.reloading)
    if !reloadPending { pendingReloadIsRequested = true }
    reloadPending = true
    requestedReload = Task {
      // A failure that may pass leaves the stream running and the reload still owed.
      let read = await reload(keepingOnRetryableError: true)
      requestedReload = nil
      guard !finished, !hasEnded else { return }
      // Unless the stream reported something else meanwhile.
      if status == .reloading {
        set(streamConnected ? .live(since: now()) : before)
      }
      if read, !reloadPending { startPrefetch() }
    }
  }

  /// Waits for a requested reload under way; cancelling the waiting task cancels it, so
  /// that nothing it reads is stored after synchronization stopped.
  private func awaitRequestedReload() async {
    guard let running = requestedReload else { return }
    await withTaskCancellationHandler {
      await running.value
    } onCancel: {
      running.cancel()
    }
  }

  /// The reload still owed: one asked for with `requestReload()` keeps synchronization
  /// running on a failure that may pass, as the requested read itself does.
  private func owedReload() async -> Bool {
    await reload(keepingOnRetryableError: pendingReloadIsRequested)
  }

  /// The same when there is one; true when nothing is owed.
  private func readOwedReload() async -> Bool {
    reloadPending ? await owedReload() : true
  }

  /// For a write that names an identity and failed: not found may mean that the identity
  /// changed with no event saying so, so a reload is requested. The write is not repeated.
  public func requestReload(after error: ReaderAPIError) {
    if case .notFound = error { requestReload() }
  }

  // MARK: Contacts

  /// Reads the rest of the contacts when the held snapshot does not have them all; asked again while a read
  /// is under way, it waits for that one. True once they are held.
  @discardableResult
  public func loadContacts() async -> Bool {
    await contactsTask(inBackground: false).value
  }

  /// The same in the background: after a first load, and again at every connect until they are held.
  private func startContacts() async {
    guard await cache.snapshot(for: scope)?.contactsState != .loaded else { return }
    _ = contactsTask(inBackground: true)
  }

  private func contactsTask(inBackground: Bool) -> Task<Bool, Never> {
    if let contactsLoad { return contactsLoad }
    let task = Task {
      let read = await readContacts(inBackground: inBackground)
      contactsLoad = nil
      return read
    }
    contactsLoad = task
    return task
  }

  private func readContacts(inBackground: Bool) async -> Bool {
    while !finished, !hasEnded, !Task.isCancelled {
      let start = await cache.revision
      guard let held = await cache.snapshot(for: scope), !Task.isCancelled else { return false }
      switch held.contactsState {
      case .loaded: return true
      case .failed: await setContactsState(.loading)
      case .loading: break
      }
      let started = generation
      do {
        // On from the first page held; after a failure or a restart, all of them again.
        let rest = moreContacts.flatMap { $0.generation == started ? $0.cursor : nil }
        moreContacts = nil
        let contacts = try await loader.contacts(from: rest).read
        try await loader.confirm(userID: scope.userID, as: .contactsConfirm)
        guard !hasEnded, !Task.isCancelled else { return false }
        // The lists were read again meanwhile, perhaps because access changed.
        guard started == generation else { continue }
        let stored = await commit(contactsReadSince: start) { snapshot in
          // Read again after a write meanwhile: that read is the newer one.
          guard snapshot.contactsState != .loaded else { return }
          snapshot.contacts = rest == nil ? contacts : dedupe(snapshot.contacts + contacts, by: \.id)
          snapshot.contactsState = .loaded
        }
        // The caller changed a contact meanwhile: a page may have been read before that.
        guard stored else { continue }
        return true
      } catch ReadModelError.accountChanged {
        await end(.accountChanged, discard: true)
        return false
      } catch {
        // Stopped: still owed to the next sync of this account.
        guard !hasEnded, !Task.isCancelled else { return false }
        if OfflineCache.isConfirmedRevocation(error) {
          await end(.revoked, discard: true)
          return false
        }
        // The lists were read again meanwhile: what failed was not a read of theirs.
        guard started == generation else { continue }
        if case ReaderAPIError.unauthenticated = error {
          if !inBackground {
            await end(.signedOut, discard: true)
            return false
          }
          // As in a background history read, a plain 401 is left to the stream.
        }
        await setContactsState(.failed)
        return false
      }
    }
    return false
  }

  private func setContactsState(_ state: ListReadState) async {
    await commit { snapshot in
      if snapshot.contactsState != .loaded { snapshot.contactsState = state }
    }
  }

  // MARK: History

  /// Reads the latest page of a conversation whose history is not held yet; asked again
  /// while a read is under way, it waits for that one. True once the history is held.
  @discardableResult
  public func loadHistory(of conversationID: String) async -> Bool {
    await loadHistory(of: conversationID, inBackground: false)
  }

  private func loadHistory(of conversationID: String, inBackground: Bool) async -> Bool {
    if let running = historyLoads[conversationID] { return await running.value }
    let task = Task { await readHistory(conversationID, inBackground: inBackground) }
    historyLoads[conversationID] = task
    let loaded = await task.value
    historyLoads[conversationID] = nil
    return loaded
  }

  private func readHistory(_ id: String, inBackground: Bool) async -> Bool {
    // Once `run` has returned nothing more is published, so nothing is read either.
    while !finished, !hasEnded, !Task.isCancelled {
      guard let held = await cache.snapshot(for: scope), held.conversations.contains(where: { $0.id == id })
      else { return false }
      if held.isHistoryLoaded(id) {
        // Published again: whoever asked may be showing a snapshot without it.
        await commit { _ in }
        return true
      }
      let started = generation
      do {
        let history = try await loader.history(of: id)
        try await loader.confirm(userID: scope.userID, as: .historyConfirm)
        guard !hasEnded, !Task.isCancelled else { return false }
        // The lists were read again meanwhile: what was just read may predate them.
        guard started == generation else { continue }
        await commit { snapshot in
          // An event may have filed a newer page meanwhile.
          guard snapshot.messages[id] == nil, snapshot.conversations.contains(where: { $0.id == id }) else { return }
          snapshot.messages[id] = history.messages
          if history.more { snapshot.moreHistory.insert(id) }
        }
        return await cache.snapshot(for: scope)?.isHistoryLoaded(id) == true
      } catch let error as ReaderAPIError where error.meansNoAccess {
        await drop(id)
        return false
      } catch ReadModelError.accountChanged {
        await end(.accountChanged, discard: true)
        return false
      } catch {
        if case ReaderAPIError.unauthenticated = error {
          if OfflineCache.isConfirmedRevocation(error) {
            await end(.revoked, discard: true)
          } else if !inBackground {
            await end(.signedOut, discard: true)
          }
          // A plain 401 on a read nobody asked for is left to the stream, which may still
          // bring `session_revoked`: ending as signed out would keep what that purges.
        }
        return false
      }
    }
    return false
  }

  /// Reads the histories of the most recently active conversations, a few at a time.
  private func startPrefetch() {
    guard prefetchLimit > 0 else { return }
    let previous = prefetching
    previous?.cancel()
    prefetching = Task {
      // Its reads under way count against the limit, so they end first.
      await previous?.value
      await prefetch()
    }
  }

  private func prefetch() async {
    guard let held = await cache.snapshot(for: scope), !Task.isCancelled else { return }
    var ids = held.conversations.sorted { $0.lastActivityAt.date > $1.lastActivityAt.date }
      .prefix(prefetchLimit).map(\.id).filter { !held.isHistoryLoaded($0) }.makeIterator()
    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<Self.maximumConcurrentPrefetches {
        guard let id = ids.next() else { break }
        group.addTask { await self.loadHistory(of: id, inBackground: true) }
      }
      while await group.next() != nil {
        guard !Task.isCancelled, let id = ids.next() else { continue }
        group.addTask { await self.loadHistory(of: id, inBackground: true) }
      }
    }
  }

  // MARK: Refetch

  /// Gone or no longer readable by this user: drop it with its history.
  private func drop(_ id: String) async {
    await commit { snapshot in
      snapshot.conversations.removeAll { $0.id == id }
      snapshot.messages[id] = nil
      snapshot.moreHistory.remove(id)
    }
  }

  /// Reads the conversation again. Its messages are read too when its history is held or
  /// being read, or when the event announced a message: an unloaded history then gets the
  /// whole latest page, never the new message alone.
  private func refreshConversation(_ id: String, newMessage: Bool) async throws {
    guard await cache.snapshot(for: scope) != nil else { return }
    try await ReaderAPIPhaseLog.measure(.conversationRefresh) { try await readConversation(id, newMessage: newMessage) }
  }

  private func readConversation(_ id: String, newMessage: Bool) async throws {
    let started = generation
    let conversation: Conversation
    do {
      conversation = try await client.conversation(id: id)
    } catch let error as ReaderAPIError where error.meansNoAccess {
      await drop(id)
      return
    }
    guard conversation.id == id else { throw ReaderAPIError.decoding("conversation id mismatch") }

    // Looked at only now: a history read may have started or ended during the refetch.
    guard let now = await cache.snapshot(for: scope) else { return }
    let held = now.messages[id] ?? []
    let heldIDs = Set(held.map(\.messageID))
    var fetched: [Message]?
    var lastPageHadMore = false
    // A read under way may have been answered before this change.
    if newMessage || now.isHistoryLoaded(id) || historyLoads[id] != nil {
      var items: [Message] = []
      var cursor: String?
      for _ in 0..<Self.maximumGapPages {
        let page = try await client.messages(conversationID: id, cursor: cursor, limit: loader.messagesPerConversation)
        items += page.items.filter { $0.conversationID == id }
        lastPageHadMore = page.nextCursor != nil
        let reached = held.isEmpty || page.items.contains { heldIDs.contains($0.messageID) }
        guard !reached, let next = page.nextCursor else { break }
        cursor = next
      }
      fetched = items
    }
    guard !hasEnded, started == generation else { return }

    await commit { [fetched, lastPageHadMore] snapshot in
      if let index = snapshot.conversations.firstIndex(where: { $0.id == id }) {
        snapshot.conversations[index] = conversation
      } else {
        snapshot.conversations.append(conversation)
      }
      guard let fetched else { return }
      // Merged with what is held now, which a history read may have filled meanwhile.
      let current = snapshot.messages[id] ?? []
      let currentIDs = Set(current.map(\.messageID))
      let reachedHeld = current.isEmpty || fetched.contains { currentIDs.contains($0.messageID) }
      // Older history exists when the held messages had more behind them, when nothing was
      // held and the Backend has more pages, or when a gap could not be closed. An unclosed
      // gap leaves no hole: only what was just read is kept.
      let more: Bool
      let base: [Message]
      if !reachedHeld, lastPageHadMore {
        (more, base) = (true, [])
      } else if current.isEmpty {
        (more, base) = (lastPageHadMore, [])
      } else {
        (more, base) = (snapshot.moreHistory.contains(id), current)
      }
      var merged = mergeNewestFirst(fetched, base)
      var trimmed = false
      if merged.count > Self.maximumMessagesPerConversation {
        merged.removeLast(merged.count - Self.maximumMessagesPerConversation)
        trimmed = true
      }
      snapshot.messages[id] = merged
      if more || trimmed { snapshot.moreHistory.insert(id) } else { snapshot.moreHistory.remove(id) }
    }
  }

  private func refreshDevices() async throws {
    guard await cache.snapshot(for: scope)?.capabilities.isAvailable(.devices) == true else { return }
    let unique = try await ReaderAPIPhaseLog.measure(.devicesRefresh, count: \.count) {
      var devices: [Device] = []
      var cursor: String?
      for _ in 0..<ReadModelLoader.maximumPages {
        let page = try await client.devices(cursor: cursor, limit: 200)
        devices += page.items
        guard let next = page.nextCursor else { break }
        cursor = next
      }
      return dedupe(devices, by: \.id)
    }
    await commit { $0.devices = unique }
  }

  /// Applies a change to the held snapshot and publishes the result, unless a later one
  /// was published already.
  private func commit(_ change: @Sendable (inout ReadSnapshot) -> Void) async {
    guard !hasEnded, let result = await cache.update(for: scope, change) else { return }
    publish(result)
  }

  /// The same for contacts whose read began at `start`; false when they were not stored.
  private func commit(contactsReadSince start: Int, _ change: @Sendable (inout ReadSnapshot) -> Void) async -> Bool {
    guard !hasEnded, let result = await cache.update(for: scope, contactsReadSince: start, change) else { return false }
    publish(result)
    return true
  }

  private func publish(_ result: (snapshot: ReadSnapshot, revision: Int)) {
    guard result.revision > publishedRevision else { return }
    publishedRevision = result.revision
    continuation.yield(.snapshot(result.snapshot))
  }

  // MARK: Reload and stop

  /// Reads the whole snapshot again, after any read already under way. False when
  /// synchronization must stop.
  private func reload(keepingOnRetryableError: Bool = false) async -> Bool {
    let previous = lastReload
    reloadsUnderWay += 1
    let task = Task {
      _ = await previous?.value
      return await readAll(keepingOnRetryableError: keepingOnRetryableError)
    }
    lastReload = task
    let read = await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    reloadsUnderWay -= 1
    return read
  }

  private func readAll(keepingOnRetryableError: Bool) async -> Bool {
    guard !hasEnded else { return false }
    do {
      // Until the contacts were read once, nothing waits for more than their first page. After
      // that a full read replaces everything at once, so no contact disappears meanwhile.
      var start = await cache.revision
      let held = await cache.snapshot(for: scope)
      var (snapshot, more) = try await loader.loadLists(allContacts: held?.contactsState == .loaded)
      guard !hasEnded, !Task.isCancelled else { return false }
      guard snapshot.scope == scope else {
        await end(.accountChanged, discard: true)
        return false
      }
      while true {
        generation += 1
        moreContacts = more.map { ($0, generation) }
        if let stored = await cache.replace(with: snapshot, contactsReadSince: start) {
          publish(stored)
          break
        }
        // All contacts came to be held, or the caller changed one, while these were read: read them
        // all again before anything is replaced. The page dropped leaves no cursor to read on from.
        moreContacts = nil
        start = await cache.revision
        snapshot.contacts = try await loader.contacts().read
        snapshot.contactsState = .loaded
        more = nil
        try await loader.confirm(userID: scope.userID, as: .contactsConfirm)
        guard !hasEnded, !Task.isCancelled else { return false }
      }
      await startContacts()
      reloadPending = false
      pendingReloadIsRequested = false
      lastSyncedAt = now()
      return true
    } catch {
      if keepingOnRetryableError, (error as? ReaderAPIError)?.isRetryable == true { return true }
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
    } else if !Task.isCancelled, await cache.snapshot(for: scope)?.contactsState == .loading {
      // Nothing reads the rest of the contacts any more, so the kept list must not say that it is
      // loading. Stopped by the app is not failed: the next sync reads them.
      contactsLoad?.cancel()
      await setContactsState(.failed)
    }
    set(.ended(reason))
    following?.cancel()
  }

  private var hasEnded: Bool {
    if case .ended = status { true } else { false }
  }

  /// `ended` is final.
  private func set(_ status: SyncStatus) {
    guard !hasEnded, self.status != status else { return }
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
