import Foundation
import MECONReaderAPI

/// Keeps the configured Backend endpoint in `UserDefaults`. It is not a credential;
/// the session cookie lives in the Keychain, one item per endpoint host.
/// `UserDefaults` is thread-safe, hence the unchecked conformance.
final class UserDefaultsEndpointStore: ReaderEndpointStore, @unchecked Sendable {
  static let key = "meconBackend.endpoint"
  let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  func load() throws -> URL? {
    defaults.string(forKey: Self.key).flatMap(URL.init(string:))
  }

  func save(_ baseURL: URL?) throws {
    if let baseURL {
      defaults.set(baseURL.absoluteString, forKey: Self.key)
    } else {
      defaults.removeObject(forKey: Self.key)
    }
  }
}

/// The MECON Backend account shown in Settings: one endpoint and the session on it.
/// The app works without it; nothing here grants device or MECON privileges.
@Observable
@MainActor
final class MeconBackendModel {
  static let shared = MeconBackendModel()

  /// Keychain service for session cookies; the account is the endpoint host.
  nonisolated static let keychainService = "io.github.hoejriis.mecon.reader-session"

  private(set) var state: ReaderAccount.State = .noEndpoint
  private(set) var endpoint: URL?
  private(set) var errorText: String?
  private(set) var isBusy = false
  /// The signed-in account's read-only snapshot, kept in memory only.
  private(set) var snapshot: ReadSnapshot?
  /// Freshness of `snapshot`; nil when not signed in.
  private(set) var syncStatus: SyncStatus?

  private let account: ReaderAccount
  private let cache = ReadModelCache()
  private var signInTask: Task<Void, Never>?
  private var syncTask: Task<Void, Never>?
  private var syncScope: AccountScope?
  private var loaded = false
  /// Sends from Backend conversations, oldest first. Kept here, not in a view, so a send
  /// keeps its attempt identity while the user moves around the app.
  private(set) var outgoing: [BackendOutgoing] = []
  private var sendTasks: [String: Task<Void, Never>] = [:]
  /// How often an open send's status is read again, and how many times.
  var sendPollInterval: Duration = .seconds(3)
  var sendPollLimit = 40
  /// How many times a local-send report is posted after an answer that proves nothing.
  /// Repeating a report is safe: it records, it never transmits.
  var reportAttemptLimit = 3

  init(account: ReaderAccount? = nil) {
    self.account = account ?? ReaderAccount(
      endpointStore: UserDefaultsEndpointStore(),
      cookieStores: { host in
        KeychainSessionCookieStore(service: MeconBackendModel.keychainService, account: host)
      }
    )
  }

  /// Restores the stored endpoint and session once per launch.
  func loadIfNeeded() async {
    guard !loaded else { return }
    loaded = true
    await run { await self.account.restore() }
  }

  /// Saves an endpoint. Returns false, with `errorText` set, when it is not usable.
  @discardableResult
  func useEndpoint(_ text: String) async -> Bool {
    guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          (try? ReaderAPIClient.validate(baseURL: url)) != nil
    else {
      errorText = L10n.Settings.MeconBackend.Endpoint.invalid
      return false
    }
    await run { try await self.account.configure(baseURL: url) }
    return errorText == nil
  }

  func removeEndpoint() async {
    cancelSignIn()
    await run { try await self.account.removeEndpoint() }
  }

  func signIn(email: String) {
    cancelSignIn()
    errorText = nil
    let account = account
    signInTask = Task { [weak self] in
      let watcher = Task { [weak self] in
        // Mirror the account's state while it waits for the link.
        while !Task.isCancelled {
          let state = await account.state
          self?.state = state
          try? await Task.sleep(for: .milliseconds(300))
        }
      }
      defer { watcher.cancel() }
      do {
        try await account.signIn(email: email)
      } catch is CancellationError {
        // Stopped by the user; the account is back to signed out.
      } catch {
        self?.errorText = L10n.Settings.MeconBackend.error(error.localizedDescription)
      }
      await self?.sync()
    }
  }

  /// The typed code as the Backend expects it (spaces and dashes dropped, upper-cased),
  /// or nil when it is not 8 characters of the alphabet (no 0, O, 1, I or L).
  nonisolated static func normalizedCode(_ text: String) -> String? {
    ReaderAPIClient.normalizedConfirmationCode(text)
  }

  /// Sends the code the sign-in page showed. A wrong code leaves the attempts left in
  /// `state`; the fifth ends the sign-in. Nothing is sent for a code of the wrong form.
  func confirm(code text: String) async {
    errorText = nil
    guard let code = Self.normalizedCode(text) else {
      errorText = L10n.Settings.MeconBackend.Code.invalid
      return
    }
    isBusy = true
    defer { isBusy = false }
    do {
      try await account.confirm(code: code)
    } catch let error as ReaderAPIError {
      errorText = Self.confirmErrorText(error)
    } catch {
      errorText = L10n.Settings.MeconBackend.error(error.localizedDescription)
    }
    await sync()
  }

  static func confirmErrorText(_ error: ReaderAPIError) -> String? {
    switch error {
    case let .invalidRequest(body) where body?.code == "code_rejected":
      // With attempts left the page says how many; the last one ends the sign-in.
      guard let left = body?.attemptsLeft, left > 0 else { return nil }
      return L10n.Settings.MeconBackend.Code.attemptsLeft(left)
    case let .conflict(body) where body?.code == "not_approved":
      return L10n.Settings.MeconBackend.Code.notApproved
    case let .rateLimited(retryAfter, _):
      guard let retryAfter else { return L10n.Settings.MeconBackend.Code.throttledPlain }
      return L10n.Settings.MeconBackend.Code.throttled(Int(retryAfter.rounded(.up)))
    case .notFound:
      // The sign-in ended; `state` says why.
      return nil
    case .invalidArgument:
      return L10n.Settings.MeconBackend.Code.invalid
    default:
      return L10n.Settings.MeconBackend.error(error.localizedDescription)
    }
  }

  func cancelSignIn() {
    signInTask?.cancel()
    signInTask = nil
  }

  func signOut() async {
    cancelSignIn()
    await run { await self.account.signOut() }
  }

  /// Re-reads the session, e.g. when the page appears again.
  func refresh() async {
    await run { await self.account.refreshSession() }
  }

  private func run(_ body: @escaping @Sendable () async throws -> Void) async {
    isBusy = true
    errorText = nil
    defer { isBusy = false }
    do {
      try await body()
    } catch {
      errorText = L10n.Settings.MeconBackend.error(error.localizedDescription)
    }
    await sync()
  }

  /// The signed-in account's conversations for Chats; empty when not signed in, so a
  /// signed-out, revoked or switched account leaves nothing listed.
  var chats: [BackendChat] {
    snapshot.map(BackendChat.chats(from:)) ?? []
  }

  /// Marks a conversation read up to its newest loaded message, when it has unread
  /// messages. The event stream then brings the new count; a failure changes nothing.
  func markRead(conversationID: String) async {
    guard let snapshot,
          let conversation = snapshot.conversations.first(where: { $0.id == conversationID }),
          conversation.unreadCount > 0,
          let newest = snapshot.history(of: conversationID).first,
          let client = await account.client
    else { return }
    try? await client.markConversationRead(conversationID: conversationID, upTo: newest.messageID)
  }

  // MARK: Sending

  /// What the signed-in session offers; nil when not signed in.
  var capabilities: ReaderCapabilities? {
    if case let .signedIn(session) = state { ReaderCapabilities(session: session) } else { nil }
  }

  /// `GET /send-options` for a conversation's own identity and target. Nil when the
  /// Backend does not serve the chat send extensions or the conversation is gone.
  func sendOptions(conversationID: String, scopeID: String?) async throws -> SendOptions? {
    guard let conversation = snapshot?.conversations.first(where: { $0.id == conversationID }),
          capabilities?.isAvailable(.sendExtensions) == true,
          let client = await account.client
    else { return nil }
    return try await client.sendOptions(identityID: conversation.identityID, target: conversation.target,
                                        scopeID: scopeID)
  }

  /// The sends started in one conversation, oldest first.
  func outgoing(in conversationID: String) -> [BackendOutgoing] {
    outgoing.filter { $0.conversationID == conversationID }
  }

  /// The conversation, while the account still holds its identity. Nil once either is
  /// gone (for example the identity was revoked): nothing is sent then, and no other
  /// identity is used in its place.
  private func sendable(_ conversationID: String) -> MECONReaderAPI.Conversation? {
    guard let snapshot, let conversation = snapshot.conversations.first(where: { $0.id == conversationID }),
          snapshot.identities.contains(where: { $0.id == conversation.identityID })
    else { return nil }
    return conversation
  }

  private func newRequest(_ conversation: MECONReaderAPI.Conversation, text: String, scopeID: String?) -> SendRequest {
    SendRequest(
      clientDraftID: "drf_" + UUID().uuidString.lowercased(),
      clientAttemptID: "att_" + UUID().uuidString.lowercased(),
      identityID: conversation.identityID, target: conversation.target, text: text, scopeID: scopeID
    )
  }

  /// Sends `text` through the Backend as the conversation's own identity. Returns the
  /// send's id, or nil when there is nothing to send. It is posted once; it is never
  /// posted again unless the user asks with `checkAgain`.
  ///
  /// A `scopeID` must be one of `offeredScopes` (the scopes `GET /send-options` listed);
  /// otherwise the send is refused before anything is posted, and no other scope is used.
  @discardableResult
  func send(text: String, conversationID: String, scopeID: String?, offeredScopes: [RegionScope]? = nil) -> String? {
    guard !text.isEmpty, let conversation = sendable(conversationID) else { return nil }
    let request = newRequest(conversation, text: text, scopeID: scopeID)
    var item = BackendOutgoing(conversationID: conversationID, targetKind: conversation.target.kind,
                               request: request, createdAt: .now, phase: .submitting)
    if let scopeID, offeredScopes?.contains(where: { $0.id == scopeID }) != true {
      item.phase = .refused(.scopeUnavailable)
      outgoing.append(item)
      return request.clientAttemptID
    }
    outgoing.append(item)
    submit(request.clientAttemptID)
    return request.clientAttemptID
  }

  /// Sends through the connected Companion, which holds the conversation's identity, to
  /// the destination the target mapped to. `transmit` is called once; the send is never
  /// repeated by itself, and "check again" is never offered for it, because a repeat
  /// would transmit again.
  ///
  /// When the Backend serves the chat send extensions and the link is one the contract
  /// names (`link`), the send is reported to it as a record, so its history lists the
  /// message once. A report never transmits.
  @discardableResult
  func sendLocally(text: String, conversationID: String, destination: LocalDestination,
                   link: LocalSendReport.LocalPath?, transmit: @escaping LocalTransmit) -> String? {
    guard !text.isEmpty, let scope = syncScope, let conversation = sendable(conversationID) else { return nil }
    let request = newRequest(conversation, text: text, scopeID: nil)
    let id = request.clientAttemptID
    outgoing.append(BackendOutgoing(conversationID: conversationID, targetKind: conversation.target.kind,
                                    request: request, createdAt: .now, phase: .submitting,
                                    path: .local(destination)))
    // Not cancelled with the account: a radio send in progress is left to finish, and
    // only its result is dropped if the account has changed.
    Task { [weak self] in
      let outcome = await transmit(text, destination)
      let sentAt = Date.now
      guard let self else { return }
      switch outcome {
      case .sent: self.update(id, scope, .sentLocally(nil))
      case .failed: self.update(id, scope, .failedLocally)
      case .notConfirmed: self.update(id, scope, .notConfirmed)
      }
      if let link, let status = outcome.reportStatus {
        await self.report(id, status: status, link: link, sentAt: sentAt, scope: scope)
      }
    }
    return id
  }

  /// Posts the report of a local send, repeating it only after an answer that proves
  /// nothing. A definite refusal (for example the identity is no longer authorized)
  /// records nothing and is not repeated.
  private func report(_ id: String, status: LocalSendReport.Status, link: LocalSendReport.LocalPath,
                      sentAt: Date, scope: AccountScope) async {
    guard syncScope == scope, capabilities?.isAvailable(.sendExtensions) == true,
          let item = outgoing.first(where: { $0.id == id }), let client = await account.client
    else { return }
    let request = item.request
    let report = LocalSendReport(
      clientDraftID: request.clientDraftID, clientAttemptID: request.clientAttemptID,
      identityID: request.identityID, target: request.target, text: request.text,
      localPath: link, status: status, sentAt: sentAt
    )
    for attempt in 0..<reportAttemptLimit {
      if attempt > 0 { try? await Task.sleep(for: sendPollInterval) }
      guard syncScope == scope else { return }
      do {
        let record = try await client.reportLocalSend(report)
        if status == .transmitted { update(id, scope, .sentLocally(record)) }
        return
      } catch let error as ReaderAPIError where error.isDefiniteSendRefusal {
        return
      } catch {
        continue
      }
    }
  }

  /// An unconfirmed send posts the identical request again, which the Backend
  /// deduplicates; an accepted send still open reads its status again.
  func checkAgain(_ id: String) {
    guard let item = outgoing.first(where: { $0.id == id }), item.canCheckAgain else { return }
    if case .notConfirmed = item.phase { submit(id) } else { follow(id) }
  }

  private func submit(_ id: String) {
    guard let index = outgoing.firstIndex(where: { $0.id == id }) else { return }
    guard let scope = syncScope else {
      outgoing[index].phase = .refused(.signedOut)
      return
    }
    outgoing[index].phase = .submitting
    let request = outgoing[index].request
    sendTasks[id]?.cancel()
    sendTasks[id] = Task { [weak self] in
      guard let client = await self?.account.client else {
        self?.update(id, scope, .refused(.signedOut))
        return
      }
      do {
        let attempt = try await client.createSendAttempt(request)
        self?.update(id, scope, .accepted(attempt))
        await self?.poll(id, scope: scope, client: client)
      } catch let error as ReaderAPIError where error.isDefiniteSendRefusal {
        self?.update(id, scope, .refused(BackendOutgoing.refusal(for: error)))
      } catch {
        // A lost answer, a timeout or a 5xx: the attempt may exist.
        self?.update(id, scope, .notConfirmed)
      }
    }
  }

  private func follow(_ id: String) {
    guard let scope = syncScope else { return }
    sendTasks[id]?.cancel()
    sendTasks[id] = Task { [weak self] in
      guard let client = await self?.account.client else { return }
      await self?.poll(id, scope: scope, client: client, waitFirst: false)
    }
  }

  /// Reads an accepted send's status until it is final or the limit is reached.
  private func poll(_ id: String, scope: AccountScope, client: ReaderAPIClient, waitFirst: Bool = true) async {
    var wait = waitFirst
    for _ in 0..<sendPollLimit {
      guard syncScope == scope, let item = outgoing.first(where: { $0.id == id }),
            item.isOpen, let attemptID = item.attemptID
      else { return }
      if wait { try? await Task.sleep(for: sendPollInterval) }
      wait = true
      guard !Task.isCancelled else { return }
      if let attempt = try? await client.sendAttempt(id: attemptID) {
        update(id, scope, .accepted(attempt))
      }
    }
  }

  private func update(_ id: String, _ scope: AccountScope, _ phase: BackendOutgoing.Phase) {
    guard syncScope == scope, let index = outgoing.firstIndex(where: { $0.id == id }) else { return }
    outgoing[index].phase = phase
  }

  /// Starts the read-only sync again after it stopped on an error.
  func retrySync() async {
    await stopSync()
    await sync()
  }

  private func sync() async {
    state = await account.state
    endpoint = await account.baseURL
    if case let .signedIn(session) = state, let client = await account.client {
      let scope = AccountScope(host: client.host, userID: session.user.id)
      guard scope != syncScope else { return }
      await stopSync()
      startSync(client: client, scope: scope)
    } else {
      await stopSync()
    }
  }

  // MARK: Read-only sync

  private func startSync(client: ReaderAPIClient, scope: AccountScope) {
    syncScope = scope
    syncStatus = .connecting
    let sync = AccountSync(client: client, scope: scope, cache: cache)
    syncTask = Task { [weak self] in
      let runner = Task { await sync.run() }
      defer { runner.cancel() }
      for await update in sync.updates {
        guard let self, self.syncScope == scope else { return }
        switch update {
        case let .snapshot(snapshot): self.snapshot = snapshot
        case let .status(status): self.syncStatus = status
        }
      }
      guard let self, self.syncScope == scope, case let .ended(reason)? = self.syncStatus else { return }
      // A failed sync keeps its last snapshot on screen, marked stopped, with Retry.
      if case .failed = reason { return }
      // The session ended or changed hands: forget what was shown and let the account
      // read its session again, which moves to signed out or to the new user.
      self.snapshot = nil
      self.syncTask = nil
      Task { await self.refresh() }
    }
  }

  private func stopSync() async {
    syncTask?.cancel()
    syncTask = nil
    if let scope = syncScope { await cache.discard(scope) }
    syncScope = nil
    snapshot = nil
    syncStatus = nil
    // Another account's sends are never shown; an open one simply stops being followed.
    for task in sendTasks.values {
      task.cancel()
    }
    sendTasks = [:]
    outgoing = []
  }
}
