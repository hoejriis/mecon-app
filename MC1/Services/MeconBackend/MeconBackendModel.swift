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
///
/// Two modes. **Manual** (the default): one endpoint the user typed, as before.
/// **Discovery**: a Deployment enrolled through endpoint discovery; the account follows the
/// endpoint the discovery client chose (`followDiscovery`) and never picks one itself. A
/// switch within the Deployment keeps drafts and the identity of every send, never posts an
/// uncertain send again (on the new endpoint or anywhere), and reads the snapshot again on
/// the new endpoint with that endpoint's own event cursor.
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

  /// The account in use: the manual one, or the one of the discovered endpoint.
  private var account: ReaderAccount
  private let manualAccount: ReaderAccount
  private let makeDiscoveredAccount: (DiscoveredEndpoint, URL) -> ReaderAccount
  /// Set in discovery mode: the Deployment and the endpoint the account follows (nil while
  /// the discovery client has none).
  private(set) var discovery: (deploymentID: String, endpoint: DiscoveredEndpoint?)?
  /// The user signed in through the Deployment's endpoints; another user's session on a
  /// new endpoint is another account, and nothing is carried over to it.
  private var discoveryUserID: String?
  /// Hands a sign-in made at the discovered endpoint to the discovery client (endpoint id,
  /// session id, end in whole seconds), which keeps and moves the session from then on;
  /// returns the endpoint it chose after. Set by `DeploymentJoin` while it runs.
  var discoverySessionRecorder: ((String, String, Int) async -> DiscoveredEndpoint?)?
  /// Unsent text per conversation, kept here so it outlives the composer and an endpoint
  /// switch. Dropped with the account.
  private(set) var drafts: [String: String] = [:]
  /// The event-stream cursor last reached per account scope (one scope per endpoint host).
  /// A return to an endpoint resumes from its own cursor; a cursor is never used elsewhere.
  private var resumeCursors: [AccountScope: String] = [:]
  private var currentSync: AccountSync?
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

  /// - Parameters:
  ///   - discoveredAccount: builds the account for a discovered endpoint, with the session
  ///     the discovery client holds there. The default keeps that session in memory only:
  ///     the discovery store, not this model, persists it.
  init(account: ReaderAccount? = nil, discoveredAccount: ((DiscoveredEndpoint, URL) -> ReaderAccount)? = nil) {
    let manual = account ?? ReaderAccount(
      endpointStore: UserDefaultsEndpointStore(),
      cookieStores: { host in
        KeychainSessionCookieStore(service: MeconBackendModel.keychainService, account: host)
      }
    )
    manualAccount = manual
    self.account = manual
    makeDiscoveredAccount = discoveredAccount ?? { endpoint, url in
      let cookies = InMemorySessionCookieStore(initial: endpoint.sessionId.map { SessionCookie(value: $0) })
      return ReaderAccount(endpointStore: InMemoryEndpointStore(initial: url), cookieStores: { _ in cookies })
    }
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
    await leaveDiscovery()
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
    await leaveDiscovery()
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
      await self?.recordDiscoverySignIn()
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
    await recordDiscoverySignIn()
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
    guard let snapshot else { return [] }
    return BackendChat.chats(from: snapshot, scope: chatScope(of: snapshot))
  }

  /// Manual mode: the snapshot's own scope. Discovery: the Deployment and user, so a chat
  /// keeps its id across a switch; with the instance too when the endpoint's ids are its
  /// instance's own.
  private func chatScope(of snapshot: ReadSnapshot) -> AccountScope? {
    guard let discovery else { return nil }
    var host = discovery.deploymentID
    if let endpoint = discovery.endpoint, endpoint.idScope != "deployment" { host += "/" + endpoint.instanceId }
    return AccountScope(host: host, userID: snapshot.scope.userID)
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
    // In discovery mode with no signed-in endpoint (between endpoints, or waiting for a
    // sign-in) nothing is sent and the draft stays.
    if discovery != nil, syncScope == nil { return nil }
    let request = newRequest(conversation, text: text, scopeID: scopeID)
    var item = BackendOutgoing(conversationID: conversationID, targetKind: conversation.target.kind,
                               request: request, createdAt: .now, phase: .submitting,
                               instance: discovery?.endpoint?.instanceId)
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
  ///
  /// In discovery mode a send is bound to the instance it was first posted to: it is
  /// checked only while the account is on an endpoint of that instance, and never posted
  /// to another (another instance cannot deduplicate it).
  func checkAgain(_ id: String) {
    guard let item = outgoing.first(where: { $0.id == id }), item.canCheckAgain, isOnInstance(of: item) else { return }
    if case .notConfirmed = item.phase { submit(id) } else { follow(id) }
  }

  /// Whether the account is on the instance the send is bound to (always, in manual mode).
  func isOnInstance(of item: BackendOutgoing) -> Bool {
    item.instance == discovery?.endpoint?.instanceId
  }

  // MARK: Drafts

  func draft(for conversationID: String) -> String {
    drafts[conversationID] ?? ""
  }

  func setDraft(_ text: String, for conversationID: String) {
    drafts[conversationID] = text.isEmpty ? nil : text
  }

  private func submit(_ id: String) {
    guard let index = outgoing.firstIndex(where: { $0.id == id }) else { return }
    guard let scope = syncScope else {
      outgoing[index].phase = .refused(.signedOut)
      return
    }
    outgoing[index].phase = .submitting
    let request = outgoing[index].request
    // The account of the endpoint in use now: the send goes there or nowhere, even if the
    // account switches endpoint before the request leaves.
    let account = account
    sendTasks[id]?.cancel()
    sendTasks[id] = Task { [weak self] in
      guard let client = await account.client else {
        self?.update(id, scope, .refused(.signedOut))
        return
      }
      // A switch since `submit` made this send "not confirmed"; it is not posted anywhere.
      guard !Task.isCancelled, self?.syncScope == scope,
            self?.outgoing.first(where: { $0.id == id })?.phase == .submitting
      else { return }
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
    let account = account
    sendTasks[id]?.cancel()
    sendTasks[id] = Task { [weak self] in
      guard let client = await account.client else { return }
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

  /// - Parameter switching: an endpoint switch within the enrolled Deployment. Then the
  ///   same user's drafts, sends and snapshot are kept; another user's session drops them.
  private func sync(switching: Bool = false) async {
    state = await account.state
    endpoint = await account.baseURL
    if case let .signedIn(session) = state, let client = await account.client {
      let scope = AccountScope(host: client.host, userID: session.user.id)
      guard scope != syncScope else { return }
      if switching, discoveryUserID == nil || discoveryUserID == session.user.id {
        await pauseSync()
      } else {
        await stopSync()
      }
      if discovery != nil { discoveryUserID = session.user.id }
      // A return to an endpoint shows what was read there, and its stream resumes from its
      // own cursor, bringing what changed meanwhile.
      if resumeCursors[scope] != nil, let cached = await cache.snapshot(for: scope) { snapshot = cached }
      startSync(client: client, scope: scope)
      resumeFollowing()
    } else if switching {
      // No session at the new endpoint yet: nothing is sent, and nothing is dropped.
      await pauseSync()
    } else {
      await stopSync()
    }
  }

  // MARK: Discovery

  /// Follows the endpoint the discovery client chose for an enrolled Deployment. Call it
  /// whenever the choice or its session changes; nil while there is none.
  ///
  /// Entering discovery from manual mode, or another Deployment, starts a new account. A
  /// switch within the Deployment:
  /// - turns every send still waiting for its answer into "not confirmed": it may have
  ///   reached the endpoint left. It is never posted again by itself, and "check again"
  ///   posts it only to an endpoint of the instance it was sent to;
  /// - keeps drafts and every send's attempt identity;
  /// - keeps the snapshot on screen while the new endpoint's is read, unless the two
  ///   instances' ids cannot be matched (then it is dropped at once);
  /// - resumes the new endpoint's event stream from its own cursor, never another's.
  func followDiscovery(deploymentID: String, endpoint next: DiscoveredEndpoint?) async {
    if let current = discovery, current.deploymentID == deploymentID, current.endpoint == next { return }
    // Only the session's end moved (a renewal): nothing to switch.
    if let current = discovery, current.deploymentID == deploymentID, var held = current.endpoint, let next {
      held.sessionExpires = next.sessionExpires
      if held == next {
        discovery = (deploymentID, next)
        return
      }
    }
    guard let next, next.deploymentId == deploymentID, let url = next.readerBaseURL else {
      await switchDiscovery(deploymentID: deploymentID, to: nil, url: nil)
      return
    }
    await switchDiscovery(deploymentID: deploymentID, to: next, url: url)
  }

  private func switchDiscovery(deploymentID: String, to next: DiscoveredEndpoint?, url: URL?) async {
    let within = discovery?.deploymentID == deploymentID
    let previous = discovery?.endpoint
    if !within {
      cancelSignIn()
      await stopSync()
      discoveryUserID = nil
      resumeCursors = [:]
    } else {
      interruptSends()
    }
    discovery = (deploymentID, next)
    if let previous, let next, !previous.sharesIDs(with: next) {
      // Ids read from the instance left mean nothing on this one.
      snapshot = nil
    }
    guard let next, let url else {
      if within { await pauseSync() }
      state = .signedOut
      endpoint = nil
      return
    }
    // A new account for the endpoint, holding the session the discovery client has there.
    account = makeDiscoveredAccount(next, url)
    isBusy = true
    defer { isBusy = false }
    await account.restore()
    await sync(switching: within)
  }

  /// After a sign-in at the discovered endpoint: the new session goes to the discovery
  /// client, so it is kept with the enrolment and used when the client chooses again. The
  /// endpoint followed then carries it, so no switch is made for it.
  func recordDiscoverySignIn() async {
    guard let current = discovery, let held = current.endpoint, let recorder = discoverySessionRecorder,
          case let .signedIn(session) = state, let cookie = await account.sessionCookie(), cookie.value != held.sessionId
    else { return }
    let expires = Int((cookie.expiresAt ?? session.expiresAt.date).timeIntervalSince1970)
    guard let chosen = await recorder(held.endpointId, cookie.value, expires),
          discovery?.deploymentID == current.deploymentID, discovery?.endpoint?.endpointId == held.endpointId
    else { return }
    if chosen.endpointId == held.endpointId, chosen.sessionId == cookie.value {
      discovery = (current.deploymentID, chosen)
    } else {
      await followDiscovery(deploymentID: current.deploymentID, endpoint: chosen)
    }
  }

  /// Leaves discovery mode for the manual account, as it was before.
  func leaveDiscovery() async {
    guard discovery != nil else { return }
    await stopSync()
    discovery = nil
    discoveryUserID = nil
    resumeCursors = [:]
    account = manualAccount
    await run { await self.account.restore() }
  }

  /// At a switch: a send whose answer has not come may have reached the endpoint left, so
  /// it becomes "not confirmed" and is never posted again by itself. Status reads stop and
  /// start again on an endpoint of the send's own instance.
  private func interruptSends() {
    for task in sendTasks.values {
      task.cancel()
    }
    sendTasks = [:]
    for index in outgoing.indices where !outgoing[index].isLocal && outgoing[index].phase == .submitting {
      outgoing[index].phase = .notConfirmed
    }
  }

  /// After a switch: reads again the status of accepted sends of the instance now in use.
  private func resumeFollowing() {
    for item in outgoing where !item.isLocal && item.attemptID != nil && item.isOpen && isOnInstance(of: item) {
      follow(item.id)
    }
  }

  // MARK: Read-only sync

  private func startSync(client: ReaderAPIClient, scope: AccountScope) {
    syncScope = scope
    syncStatus = .connecting
    let sync = AccountSync(client: client, scope: scope, cache: cache, resumeFrom: resumeCursors[scope])
    currentSync = sync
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
    currentSync = nil
    // Every endpoint's cached snapshot of this account goes, not only the current one's.
    await cache.discardAll()
    resumeCursors = [:]
    syncScope = nil
    snapshot = nil
    syncStatus = nil
    // Another account's sends are never shown; an open one simply stops being followed.
    for task in sendTasks.values {
      task.cancel()
    }
    sendTasks = [:]
    outgoing = []
    drafts = [:]
  }

  /// Stops following the endpoint left, at a switch within the Deployment, keeping what the
  /// same user still needs: the snapshot on screen, drafts, sends, and the endpoint's cached
  /// snapshot and cursor for a return to it.
  private func pauseSync() async {
    syncTask?.cancel()
    syncTask = nil
    if let scope = syncScope, let sync = currentSync, let cursor = await sync.cursor {
      resumeCursors[scope] = cursor
    }
    currentSync = nil
    syncScope = nil
    syncStatus = snapshot == nil ? nil : .reloading
  }
}
