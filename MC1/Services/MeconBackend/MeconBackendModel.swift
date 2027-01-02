import Foundation
import struct MC1Services.MessageDTO
import MECONReaderAPI
import Network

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

/// One offline send attempt as shown: never offered to send again.
struct OfflineAttemptRow: Identifiable, Equatable {
  let attempt: CachedAttempt
  let state: OfflineAttemptState

  var id: String {
    attempt.clientAttemptID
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
  static let shared: MeconBackendModel = {
    #if DEBUG && targetEnvironment(simulator)
      // The demo screenshots show a signed-in account on a synthetic Backend, kept in memory.
      if ProcessInfo.processInfo.isScreenshotMode { return ScreenshotBackend.makeModel() }
      let arguments = ProcessInfo.processInfo.arguments
      if let launch = LaunchBackend.parse(arguments: arguments) { return launch.makeModel() }
      if arguments.contains("--mecon-backend") {
        assertionFailure("--mecon-backend needs an https loopback URL and a readable --mecon-backend-ca certificate")
      }
    #endif
    return MeconBackendModel(offlineCache: try? OfflineCache.live(keychainService: offlineKeychainService),
                             nativePush: .live())
  }()

  /// Keychain service for session cookies; the account is the endpoint host.
  nonisolated static let keychainService = "io.github.hoejriis.mecon.reader-session"
  /// Keychain service for the offline cache's per-account keys; the account is the store's name.
  nonisolated static let offlineKeychainService = "io.github.hoejriis.mecon.offline-cache"

  private(set) var state: ReaderAccount.State = .noEndpoint {
    didSet {
      if MeconDiagnostics.describe(oldValue) != MeconDiagnostics.describe(state) {
        MeconLog.backend.info("state \(MeconDiagnostics.describe(oldValue)) -> \(MeconDiagnostics.describe(state))")
      }
    }
  }

  private(set) var endpoint: URL?
  private(set) var errorText: String?
  private(set) var isBusy = false
  /// The signed-in account's read-only snapshot, kept in memory only.
  private(set) var snapshot: ReadSnapshot?
  /// Freshness of `snapshot`; nil when not signed in.
  private(set) var syncStatus: SyncStatus? {
    didSet {
      if Self.logName(oldValue) != Self.logName(syncStatus) {
        MeconLog.backend.info("sync status \(Self.logName(oldValue)) -> \(Self.logName(syncStatus))")
      }
    }
  }

  /// What last stopped synchronization, with the host it happened on; dropped at sign-out and
  /// when the Backend changes.
  private var syncError: (host: String, summary: BackendErrorSummary)?
  /// What last stopped synchronization at the current Backend, for the diagnostics export.
  var lastSyncError: BackendErrorSummary? {
    guard let syncError, syncError.host == endpoint?.host?.lowercased() else { return nil }
    return syncError.summary
  }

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
  /// The sync step under way or waiting last; the next one waits for it.
  private var syncStep: Task<Void, Never>?
  /// Discovery changes asked for whose step has not ended: `discovery` may still change.
  private var discoverySteps = 0
  /// Tests hold a sync here, between its session read and its start.
  var syncWillStart: @MainActor () async -> Void = {}
  /// How a pause reads where to resume from; tests hold it.
  var readResumeCursor: @MainActor (AccountSync) async -> String? = { await $0.resumeCursor }
  private var loaded = false
  /// The stored endpoint and session have been restored (or found absent) for this launch.
  private(set) var hasRestored = false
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
  /// Contact and channel writes, oldest first. Kept here, not in a view, so a write keeps
  /// its `Idempotency-Key` while the user moves around the app. Dropped with the account.
  private(set) var writes: [BackendWrite] = []
  private var writeTasks: [String: Task<Void, Never>] = [:]
  /// How often an accepted write's status is read again, and how many times.
  var writePollInterval: Duration = .seconds(3)
  var writePollLimit = 40
  /// The channels the account may join, as last read; nil until read.
  private(set) var catalogue: BackendCatalogue?
  /// The latest label or favourite change per contact id.
  private(set) var contactEdits: [String: BackendContactEdit] = [:]
  /// The latest invite created per channel id.
  private(set) var invites: [String: BackendChannelInvite] = [:]
  /// The device assignment offers last read, with the user's answers.
  private(set) var offers: [BackendOffer] = []
  /// The last read of the offers failed.
  private(set) var offersFailed = false
  private var offerTasks: [String: Task<Void, Never>] = [:]
  /// The encrypted offline cache (one store per user and Deployment or host). Nil keeps
  /// nothing on disk, as in tests that do not ask for it.
  private let offlineCache: OfflineCache?
  /// The upload credential of the signed-in account for coverage; set by the app state, nil in tests that do not ask for it.
  var coverageCredentials: CoverageCredentialCoordinator?
  /// Registers this install's push token for the signed-in session, and removes it at sign-out.
  let nativePush: NativePushRegistrar
  /// How long a refresh asked for by a push waits for a change once the stream is live again.
  var pushSettleDelay: Duration = .seconds(3)
  /// When each account was linked on this device; local messages before it are not imported.
  private let integrations: BackendIntegrationStore
  /// The account the integration time is kept under; nil when not signed in.
  private var integrationScope: OfflineCacheScope?
  /// The store the signed-in account records into; nil when not signed in.
  private(set) var offlineScope: OfflineCacheScope?
  /// What the last lease refresh came to; nil until one ran for the signed-in account.
  private(set) var leaseRefresh: LeaseRefreshOutcome?
  /// Offline-cache work runs one after another, in the order it was asked for, so a purge is
  /// never overtaken by a write asked for before it.
  private var offlineWork: Task<Void, Never>?
  /// Offline mode: no trusted Backend endpoint answers (`OfflineDetector`, from the session
  /// read, the event stream and endpoint discovery). Standalone use is never offline.
  private(set) var isOffline = false {
    didSet { if oldValue != isOffline { MeconLog.backend.info("offline=\(isOffline)") } }
  }

  /// The account read while offline: the signed-in one, or the one last signed in on this
  /// Deployment or endpoint. Nil when there is none: then nothing is shown offline.
  private(set) var offlineAccount: OfflineCacheScope?
  /// The offline cache as the user unlocked it; locked again when back online.
  private(set) var offlineRead: OfflineRead = .locked
  /// Offline sends in progress, shown until their outcome is recorded.
  private(set) var offlineSending: [CachedAttempt] = []
  /// Whether the last session read reached no endpoint.
  private var sessionUnreachable = false
  /// Draft edits not yet written to the offline cache, and the account they belong to.
  private var unsavedDrafts: [String: String] = [:]
  private var unsavedDraftScope: OfflineCacheScope?
  private var draftSaveTask: Task<Void, Never>?
  /// How long typing pauses before a draft is written to the offline cache.
  var draftSaveDelay: Duration = .seconds(1)

  /// - Parameters:
  ///   - discoveredAccount: builds the account for a discovered endpoint, with the session
  ///     the discovery client holds there. The default keeps that session in memory only:
  ///     the discovery store, not this model, persists it.
  ///   - offlineCache: where the signed-in account's history and lease are kept encrypted.
  ///   - integrations: where the time each account was linked is kept.
  ///   - nativePush: the default never asks the system for a push token.
  init(account: ReaderAccount? = nil, discoveredAccount: ((DiscoveredEndpoint, URL) -> ReaderAccount)? = nil,
       offlineCache: OfflineCache? = nil, integrations: BackendIntegrationStore = BackendIntegrationStore(),
       nativePush: NativePushRegistrar? = nil) {
    MeconLog.observeReaderAPI()
    self.nativePush = nativePush ?? NativePushRegistrar()
    self.offlineCache = offlineCache
    self.integrations = integrations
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

  /// A sync status without its timestamps, so that only a change of state is a new line.
  private static func logName(_ status: SyncStatus?) -> String {
    switch status {
    case nil: "none"
    case .connecting: "connecting"
    case .loading: "loading"
    case .live: "live"
    case let .reconnecting(attempt, _): "reconnecting attempt=\(attempt)"
    case .reloading: "reloading"
    case let .ended(.failed(error)): "ended failed \(error.logDescription)"
    case let .ended(end): "ended \(BackendErrorSummary(end: end).kind)"
    }
  }

  /// Restores the stored endpoint and session once per launch.
  func loadIfNeeded() async {
    guard !loaded else { return }
    loaded = true
    // A revocation seen in an earlier run whose purge was lost or failed.
    enqueueOffline { [weak self] cache in
      for account in await cache.runPendingPurges() {
        await self?.forgetIntegration(account)
      }
    }
    await settleOfflineCache()
    await run { await self.account.restore() }
    hasRestored = true
  }

  /// Saves an endpoint. Returns false, with `errorText` set, when it is not usable.
  @discardableResult
  func useEndpoint(_ text: String) async -> Bool {
    await leaveDiscovery()
    guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          (try? ReaderAPIClient.validate(baseURL: url)) != nil
    else {
      errorText = L10n.Settings.MeconBackend.Endpoint.invalid
      MeconLog.backend.warning("endpoint refused: not a usable URL")
      return false
    }
    // Another Backend: the session at this one stays alive (no logout is sent), so the push
    // token is removed from it first, or it would keep waking this device for that account.
    if url.host != endpoint?.host {
      syncError = nil
      await nativePush.release()
    }
    MeconLog.backend.info("endpoint set host=\(MeconLog.id(url.host))")
    await run { try await self.account.configure(baseURL: url) }
    return errorText == nil
  }

  func removeEndpoint() async {
    MeconLog.backend.info("endpoint removal requested")
    await leaveDiscovery()
    cancelSignIn()
    syncError = nil
    // The endpoint's offline cache goes with it.
    forgetOfflineCache(namespace: endpoint?.host.map(OfflineCacheScope.hostNamespace))
    await coverageCredentials?.signOut()
    // Removing the endpoint sends no logout, so the push token is removed here.
    await nativePush.deregister()
    await run { try await self.account.removeEndpoint() }
  }

  func signIn(email: String) {
    cancelSignIn()
    errorText = nil
    let account = account
    MeconLog.backend.info("sign-in requested deployment=\(MeconLog.id(discovery?.deploymentID))")
    let started = ContinuousClock.now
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
        MeconLog.backend.info("sign-in cancelled")
      } catch {
        MeconLog.backend.error("sign-in failed \(MeconLog.describe(error))")
        self?.errorText = L10n.Settings.MeconBackend.error(error.localizedDescription)
      }
      let ended = await account.state
      MeconLog.backend.info("sign-in step ended state=\(MeconDiagnostics.describe(ended)) "
        + "duration_ms=\(MeconLog.milliseconds(since: started))")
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
      MeconLog.backend.info("sign-in code accepted")
    } catch let error as ReaderAPIError {
      MeconLog.backend.warning("sign-in code not accepted \(error.logDescription)")
      errorText = Self.confirmErrorText(error)
    } catch {
      MeconLog.backend.error("sign-in code not sent \(MeconLog.describe(error))")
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
    MeconLog.backend.info("sign-out requested")
    cancelSignIn()
    syncError = nil
    // Signing out ends the link: a later sign-in is a new link, with a new cut-off.
    if let integrationScope { integrations.forget(integrationScope) }
    forgetOfflineCache(namespace: offlineAccount?.namespace ?? offlineNamespace)
    // The Backend does not revoke the coverage credential when a session ends: revoke it while the session still stands.
    await coverageCredentials?.signOut()
    // Removed while the session still stands, before the logout.
    await nativePush.deregister()
    await run { await self.account.signOut() }
    // Again: the sync could still end (a revocation, a 401) while the awaits above ran.
    syncError = nil
  }

  /// Re-reads the session, e.g. when the page appears again, and renews the offline lease
  /// when it is due.
  func refresh() async {
    await run { await self.account.refreshSession() }
    await renewLeaseIfSignedIn()
  }

  /// Reads again after a push that named a conversation. A push carries no content, and
  /// there is no reload of one conversation: the event stream is opened again from its
  /// cursor, which brings what changed (or, with no cursor yet, the snapshot is read again).
  /// In the foreground a live stream already brings it and is left alone.
  func refreshForPush(conversationID: String, inForeground: Bool) async -> PushRefreshOutcome {
    MeconLog.backend.info("push refresh started conversation=\(MeconLog.id(conversationID)) foreground=\(inForeground)")
    let started = ContinuousClock.now
    let outcome = await readForPush(conversationID: conversationID, inForeground: inForeground)
    MeconLog.backend.info("push refresh outcome=\(outcome.logName) conversation=\(MeconLog.id(conversationID)) "
      + "duration_ms=\(MeconLog.milliseconds(since: started))")
    return outcome
  }

  private func readForPush(conversationID: String, inForeground: Bool) async -> PushRefreshOutcome {
    await loadIfNeeded()
    // Another caller's restore may still be running.
    while !hasRestored {
      guard await pause(.milliseconds(100)) else { return .failed }
    }
    guard case .signedIn = state else { return .nothing }
    let before = snapshot?.history(of: conversationID).first?.messageID
    let isLive = if case .live = syncStatus { true } else { false }
    if inForeground, isLive { return .nothing }
    await refresh()
    guard case .signedIn = state else { return .nothing }
    if sessionUnreachable { return .failed }
    // A read only just started (a launch for this push) is not restarted.
    if syncScope != nil, syncStatus != .connecting, syncStatus != .loading {
      await restartSync()
    }
    var liveSince: ContinuousClock.Instant?
    while true {
      // A reload brings the lists alone: the pushed conversation's history is read here.
      if case .live = syncStatus, let snapshot, !snapshot.isHistoryLoaded(conversationID),
         snapshot.conversations.contains(where: { $0.id == conversationID }) {
        guard await loadHistory(conversationID: conversationID) else { return .failed }
      }
      // A history not read yet says nothing about a change.
      if let snapshot, snapshot.isHistoryLoaded(conversationID),
         snapshot.history(of: conversationID).first?.messageID != before {
        return .refreshed
      }
      switch syncStatus {
      case .live:
        let since = liveSince ?? .now
        liveSince = since
        if since.duration(to: .now) >= pushSettleDelay { return .refreshed }
      case .ended, nil:
        return .failed
      case .connecting, .loading, .reconnecting, .reloading:
        liveSince = nil
      }
      guard await pause(.milliseconds(100)) else { return .failed }
    }
  }

  /// False when the task was cancelled.
  private func pause(_ duration: Duration) async -> Bool {
    await (try? Task.sleep(for: duration)) != nil
  }

  private func run(_ body: @escaping @Sendable () async throws -> Void) async {
    isBusy = true
    errorText = nil
    defer { isBusy = false }
    await recordRevocations(of: account, deploymentID: discovery?.deploymentID)
    do {
      try await body()
    } catch {
      MeconLog.backend.error("account operation failed \(MeconLog.describe(error))")
      errorText = L10n.Settings.MeconBackend.error(error.localizedDescription)
    }
    await sync()
  }

  /// The signed-in account's conversations for Chats; empty when not signed in, so a
  /// signed-out, revoked or switched account leaves nothing listed.
  var chats: [BackendChat] {
    // Offline, only what the user unlocked is listed; locked, nothing account-specific.
    if isOffline { return offlineChats }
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

  /// Reads a conversation's latest messages when they are not held yet. False when they
  /// could not be read; the snapshot then still has no history for it.
  @discardableResult
  func loadHistory(conversationID: String) async -> Bool {
    let started = ContinuousClock.now
    let loaded = await currentSync?.loadHistory(of: conversationID) ?? false
    MeconLog.backend.info("history \(loaded ? "held" : "not read") conversation=\(MeconLog.id(conversationID)) "
      + "duration_ms=\(MeconLog.milliseconds(since: started))")
    return loaded
  }

  /// Reads the contacts again after they could not all be read.
  func loadContacts() async {
    await currentSync?.loadContacts()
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
    do {
      try await client.markConversationRead(conversationID: conversationID, upTo: newest.messageID)
      MeconLog.backend.info("marked read conversation=\(MeconLog.id(conversationID))")
    } catch {
      MeconLog.backend.warning("mark read failed conversation=\(MeconLog.id(conversationID)) \(MeconLog.describe(error))")
    }
  }

  // MARK: Reconciled conversations

  /// When the signed-in account was linked on this device; nil when not signed in.
  var integratedAt: Date? {
    integrationScope.flatMap(integrations.integratedAt)
  }

  /// The conversation as one timeline of the Backend's history and what the connected
  /// Companion received, when it is assigned to the conversation's identity, maps the
  /// target, and received it after the account was linked. Nil when the conversation is
  /// not in the snapshot. `local` is what the Companion holds for the mapped destination.
  func timeline(conversationID: String, companionKey: Data?, mapping: LocalMapping?,
                local: [MessageDTO]) -> ReconciledTimeline? {
    guard let snapshot, let conversation = snapshot.conversations.first(where: { $0.id == conversationID }) else { return nil }
    let identity = snapshot.identities.first { $0.id == conversation.identityID }
    let authority = BackendReconciliation.authority(companionKey: companionKey, identity: identity, account: snapshot.scope)
    return BackendReconciliation.timeline(
      conversation: conversation, account: snapshot.scope, integratedAt: integratedAt,
      history: snapshot.history(of: conversationID), authority: authority, mapping: mapping, local: local
    )
  }

  /// Whether the Companion's messages may be read for this conversation at all: it is
  /// assigned to the conversation's identity. An unassigned Companion's store is not read.
  func companionIsAssigned(conversationID: String, companionKey: Data?) -> Bool {
    guard let snapshot, let conversation = snapshot.conversations.first(where: { $0.id == conversationID }) else { return false }
    let identity = snapshot.identities.first { $0.id == conversation.identityID }
    return BackendReconciliation.authority(companionKey: companionKey, identity: identity, account: snapshot.scope) != .unassigned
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
    do {
      return try await client.sendOptions(identityID: conversation.identityID, target: conversation.target,
                                          scopeID: scopeID)
    } catch let error as ReaderAPIError {
      await reloadForStaleIdentity(syncScope, after: error)
      throw error
    }
  }

  /// A request naming an identity failed. When the Backend did not find what it named, the
  /// sync is asked to read the snapshot again (it limits how often). Nothing is sent again.
  private func reloadForStaleIdentity(_ scope: AccountScope?, after error: ReaderAPIError) async {
    guard let scope, syncScope == scope else { return }
    await currentSync?.requestReload(after: error)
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
    guard !text.isEmpty, let conversation = sendable(conversationID) else {
      MeconLog.backend.warning("send not made: no text, conversation or identity "
        + "conversation=\(MeconLog.id(conversationID))")
      return nil
    }
    // In discovery mode with no signed-in endpoint (between endpoints, or waiting for a
    // sign-in) nothing is sent and the draft stays.
    if discovery != nil, syncScope == nil {
      MeconLog.backend.warning("send not made: no signed-in endpoint conversation=\(MeconLog.id(conversationID))")
      return nil
    }
    let request = newRequest(conversation, text: text, scopeID: scopeID)
    var item = BackendOutgoing(conversationID: conversationID, targetKind: conversation.target.kind,
                               request: request, createdAt: .now, phase: .submitting,
                               instance: discovery?.endpoint?.instanceId)
    MeconLog.backend.info("send requested path=backend conversation=\(MeconLog.id(conversationID)) "
      + "attempt=\(MeconLog.id(request.clientAttemptID))")
    if let scopeID, offeredScopes?.contains(where: { $0.id == scopeID }) != true {
      MeconLog.backend.warning("send refused: region scope not offered attempt=\(MeconLog.id(request.clientAttemptID))")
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
    MeconLog.backend.info("send requested path=local conversation=\(MeconLog.id(conversationID)) attempt=\(MeconLog.id(id))")
    outgoing.append(BackendOutgoing(conversationID: conversationID, targetKind: conversation.target.kind,
                                    request: request, createdAt: .now, phase: .submitting,
                                    path: .local(destination)))
    // Not cancelled with the account: a radio send in progress is left to finish, and
    // only its result is dropped if the account has changed.
    Task { [weak self] in
      let outcome = await transmit(text, destination)
      MeconLog.backend.info("local send outcome=\(outcome.logName) attempt=\(MeconLog.id(id))")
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
        MeconLog.backend.info("local send reported attempt=\(MeconLog.id(id)) record=\(MeconLog.id(record.id))")
        if status == .transmitted { update(id, scope, .sentLocally(record)) }
        return
      } catch let error as ReaderAPIError where error.isDefiniteSendRefusal {
        MeconLog.backend.warning("local send report refused attempt=\(MeconLog.id(id)) \(error.logDescription)")
        await reloadForStaleIdentity(scope, after: error)
        return
      } catch {
        MeconLog.backend.warning("local send report failed attempt=\(MeconLog.id(id)) \(MeconLog.describe(error))")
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
  ///
  /// The repeat is posted even if sending has been switched off since: the Backend may hold
  /// the attempt, and only its answer can tell. The send stays "not confirmed" until an
  /// answer proves either way.
  func checkAgain(_ id: String) {
    guard let item = outgoing.first(where: { $0.id == id }), item.canCheckAgain, isOnInstance(of: item) else { return }
    if case .notConfirmed = item.phase { submit(id, repeating: true) } else { follow(id) }
  }

  /// Whether the account is on the instance the send is bound to (always, in manual mode).
  func isOnInstance(of item: BackendOutgoing) -> Bool {
    item.instance == discovery?.endpoint?.instanceId
  }

  // MARK: Drafts

  func draft(for conversationID: String) -> String {
    drafts[conversationID] ?? ""
  }

  /// Keeps the draft, and writes it to the account's offline cache once typing pauses, so it
  /// survives offline use and a restart. A draft is never sent by itself.
  func setDraft(_ text: String, for conversationID: String) {
    drafts[conversationID] = text.isEmpty ? nil : text
    guard let scope = draftScope else { return }
    if unsavedDraftScope != scope { flushDrafts() }
    unsavedDraftScope = scope
    unsavedDrafts[conversationID] = text
    draftSaveTask?.cancel()
    let delay = draftSaveDelay
    draftSaveTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      self?.flushDrafts()
    }
  }

  /// The offline store drafts go to: the signed-in account's, or offline, the unlocked one's.
  private var draftScope: OfflineCacheScope? {
    if let offlineScope { return offlineScope }
    if isOffline, case .unlocked = offlineRead { return offlineAccount }
    return nil
  }

  /// Writes the draft edits not yet written, to the account they were typed for.
  func flushDrafts() {
    draftSaveTask?.cancel()
    draftSaveTask = nil
    guard let scope = unsavedDraftScope, !unsavedDrafts.isEmpty else { return }
    let pending = unsavedDrafts
    unsavedDrafts = [:]
    enqueueOffline { cache in
      for (conversationID, text) in pending.sorted(by: { $0.key < $1.key }) {
        try? await cache.setDraft(text, conversationID: conversationID, for: scope)
      }
    }
  }

  /// Edits not yet written are dropped: their account's store is being purged.
  private func dropUnsavedDrafts() {
    draftSaveTask?.cancel()
    draftSaveTask = nil
    unsavedDrafts = [:]
    unsavedDraftScope = nil
  }

  /// Fills in drafts kept in the cache where none is being typed now.
  private func restoreDrafts(_ kept: [CachedDraft], scope: OfflineCacheScope) {
    guard draftScope == scope else { return }
    for draft in kept where drafts[draft.conversationID] == nil {
      drafts[draft.conversationID] = draft.text
    }
  }

  /// `repeating`: the same request was posted before and its outcome is unknown.
  private func submit(_ id: String, repeating: Bool = false) {
    guard let index = outgoing.firstIndex(where: { $0.id == id }) else { return }
    let signedOut: BackendOutgoing.Phase = repeating ? .notConfirmed : .refused(.signedOut)
    guard let scope = syncScope else {
      outgoing[index].phase = signedOut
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
        self?.update(id, scope, signedOut)
        return
      }
      // A switch since `submit` made this send "not confirmed"; it is not posted anywhere.
      guard !Task.isCancelled, self?.syncScope == scope,
            self?.outgoing.first(where: { $0.id == id })?.phase == .submitting
      else { return }
      do {
        let attempt = try await client.createSendAttempt(request, repeating: repeating)
        self?.update(id, scope, .accepted(attempt))
        await self?.poll(id, scope: scope, client: client)
      } catch let error as ReaderAPIError where repeating ? error.isDefiniteRepeatRefusal : error.isDefiniteSendRefusal {
        MeconLog.backend.warning("send refused attempt=\(MeconLog.id(id)) \(error.logDescription)")
        var refusal = BackendOutgoing.refusal(for: error)
        await self?.reloadForStaleIdentity(scope, after: error)
        if case .notFound = error { refusal = .identityChanged }
        self?.update(id, scope, .refused(refusal))
      } catch {
        MeconLog.backend.warning("send not confirmed attempt=\(MeconLog.id(id)) \(MeconLog.describe(error))")
        // A lost answer, a timeout or a 5xx, or a repeat the Backend did not look up: the
        // attempt may exist.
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
    let old = Self.logName(outgoing[index].phase)
    outgoing[index].phase = phase
    let new = Self.logName(phase)
    if old != new {
      MeconLog.backend.info("send \(Self.logName(outgoing[index].phase)) attempt=\(MeconLog.id(id)) "
        + "conversation=\(MeconLog.id(outgoing[index].conversationID))")
    }
  }

  private static func logName(_ phase: BackendOutgoing.Phase) -> String {
    switch phase {
    case .submitting: "submitting"
    case .notConfirmed: "not confirmed"
    case .refused: "refused"
    case let .accepted(attempt): "accepted send_id=\(MeconLog.id(attempt.id)) status=\(attempt.status.rawValue)"
    case .sentLocally: "sent locally"
    case .failedLocally: "failed locally"
    }
  }

  // MARK: Contact and channel writes

  /// Whether the session serves contact and channel writes. Without it nothing is posted
  /// and the lists are read-only.
  var offersWrites: Bool {
    capabilities?.isAvailable(.contactChannelWrites) == true
  }

  /// Whether `identityID` may change its Companion's contacts and channels from here: the
  /// Backend offers writes, and the identity is the account's and may use its Companion.
  func canWrite(as identityID: String) -> Bool {
    guard offersWrites, let snapshot, let identity = snapshot.identities.first(where: { $0.id == identityID }) else {
      return false
    }
    switch snapshot.role(of: identity) {
    case .primary, .alternate: return true
    case .receiveOnly, .deviceAbsent: return false
    }
  }

  /// The writes made as one identity, oldest first.
  func writes(as identityID: String) -> [BackendWrite] {
    writes.filter { $0.identityID == identityID }
  }

  /// Adds a contact to the identity's Companion through the Backend. Returns the write's
  /// key, or nil when nothing was posted (no writes offered, the identity may not write,
  /// or no signed-in endpoint).
  @discardableResult
  func addContact(_ source: ContactSource, title: String, as identityID: String) -> String? {
    startWrite(.addContact(source), title: title, as: identityID)
  }

  @discardableResult
  func removeContact(_ contactID: String, title: String, as identityID: String) -> String? {
    startWrite(.removeContact(contactID: contactID), title: title, as: identityID)
  }

  @discardableResult
  func joinChannel(_ source: ChannelSource, title: String, as identityID: String) -> String? {
    startWrite(.joinChannel(source), title: title, as: identityID)
  }

  @discardableResult
  func leaveChannel(_ channelID: String, title: String, as identityID: String) -> String? {
    startWrite(.leaveChannel(channelID: channelID), title: title, as: identityID)
  }

  private func startWrite(_ request: BackendWrite.Request, title: String, as identityID: String) -> String? {
    guard canWrite(as: identityID), syncScope != nil else { return nil }
    let write = BackendWrite(id: BackendWrite.newKey(), identityID: identityID, request: request, title: title,
                             instance: discovery?.endpoint?.instanceId)
    writes.append(write)
    MeconLog.backend.info("write requested kind=\(write.kind.rawValue) write=\(MeconLog.id(write.id)) "
      + "identity=\(MeconLog.id(identityID))")
    postWrite(write.id)
    return write.id
  }

  /// The user's follow-up on a write. One with no answer is posted again, the same request
  /// with the same key, which the Backend answers with the write it may already have; an
  /// accepted write still open is read again. Nothing calls this by itself.
  ///
  /// In discovery mode a write is followed only on its own instance, never posted to another.
  func checkWriteAgain(_ id: String) {
    guard let item = writes.first(where: { $0.id == id }), item.instance == discovery?.endpoint?.instanceId,
          canWrite(as: item.identityID)
    else { return }
    if item.canTryAgain {
      postWrite(id)
    } else if item.canCheckAgain {
      followWrite(id)
    }
  }

  private func postWrite(_ id: String) {
    guard let index = writes.firstIndex(where: { $0.id == id }), let request = writes[index].request,
          let scope = syncScope
    else { return }
    writes[index].move(to: .submitting)
    let identityID = writes[index].identityID
    // The account of the endpoint in use now: the write goes there or nowhere.
    let account = account
    writeTasks[id]?.cancel()
    writeTasks[id] = Task { [weak self] in
      guard let client = await account.client else {
        self?.moveWrite(id, scope, .refused(.signedOut))
        return
      }
      guard !Task.isCancelled, self?.syncScope == scope,
            self?.writes.first(where: { $0.id == id })?.phase == .submitting
      else { return }
      do {
        let write = try await Self.post(request, as: identityID, key: id, client: client)
        self?.moveWrite(id, scope, .accepted(write))
        await self?.pollWrite(id, scope: scope, client: client)
      } catch let error as ReaderAPIError where error.isDefiniteSendRefusal {
        MeconLog.backend.warning("write refused write=\(MeconLog.id(id)) \(error.logDescription)")
        var refusal = BackendWriteRefusal(error)
        await self?.reloadForStaleIdentity(scope, after: error)
        if case .notFound = error {
          // An invite that is unknown or expired is not found either; its text says so.
          if case .joinChannel(.invite) = request {} else if refusal == .notFound { refusal = .identityChanged }
        }
        self?.moveWrite(id, scope, .refused(refusal))
      } catch {
        MeconLog.backend.warning("write not confirmed write=\(MeconLog.id(id)) \(MeconLog.describe(error))")
        // A lost answer, a timeout, a 5xx or an unreadable answer: the write may exist.
        self?.moveWrite(id, scope, .notConfirmed)
      }
    }
  }

  private static func post(_ request: BackendWrite.Request, as identityID: String, key: String,
                           client: ReaderAPIClient) async throws -> DeviceWrite {
    switch request {
    case let .addContact(source):
      try await client.addContact(identityID: identityID, source: source, idempotencyKey: key).deviceWrite
    case let .removeContact(contactID):
      try await client.removeContact(contactID: contactID, identityID: identityID, idempotencyKey: key).deviceWrite
    case let .joinChannel(source):
      try await client.addChannel(identityID: identityID, source: source, idempotencyKey: key).deviceWrite
    case let .leaveChannel(channelID):
      try await client.leaveChannel(channelID: channelID, identityID: identityID, idempotencyKey: key).deviceWrite
    }
  }

  private func followWrite(_ id: String) {
    guard let scope = syncScope else { return }
    let account = account
    writeTasks[id]?.cancel()
    writeTasks[id] = Task { [weak self] in
      guard let client = await account.client else { return }
      await self?.pollWrite(id, scope: scope, client: client, waitFirst: false)
    }
  }

  /// Reads an accepted write until it is final or the limit is reached, and reads the
  /// lists again once it is applied. Reading never posts the write again.
  private func pollWrite(_ id: String, scope: AccountScope, client: ReaderAPIClient, waitFirst: Bool = true) async {
    var wait = waitFirst
    for _ in 0..<writePollLimit {
      guard syncScope == scope, let item = writes.first(where: { $0.id == id }), let write = item.deviceWrite else { return }
      if write.status == .applied {
        await reloadLists(scope: scope)
        return
      }
      guard !write.status.isFinal else { return }
      if wait { try? await Task.sleep(for: writePollInterval) }
      wait = true
      guard !Task.isCancelled else { return }
      if let read = try? await client.getDeviceWrite(id: write.id), read.id == write.id {
        moveWrite(id, scope, .accepted(read))
      }
    }
  }

  private func moveWrite(_ id: String, _ scope: AccountScope, _ phase: BackendWrite.Phase) {
    guard syncScope == scope, let index = writes.firstIndex(where: { $0.id == id }) else { return }
    let old = writes[index].logDescription
    writes[index].move(to: phase)
    if old != writes[index].logDescription { MeconLog.backend.info("write \(writes[index].logDescription)") }
  }

  /// Reads the contacts and channels again (and the catalogue, when it was read), so the
  /// lists show what an applied write changed.
  func reloadLists() async {
    guard let scope = syncScope else { return }
    await reloadLists(scope: scope)
  }

  private func reloadLists(scope: AccountScope) async {
    guard let client = await account.client else { return }
    let contacts = try? await Self.allContacts(client)
    let channels = try? await client.channels().items
    guard syncScope == scope, contacts != nil || channels != nil else { return }
    await publishLists(scope: scope) {
      if let contacts {
        $0.contacts = contacts
        $0.contactsState = .loaded
      }
      if let channels { $0.channels = channels }
    }
    if catalogue != nil { await loadCatalogue() }
  }

  private static func allContacts(_ client: ReaderAPIClient) async throws -> [Contact] {
    var items: [Contact] = []
    var cursor: String?
    var seen = Set<String>()
    for _ in 0..<ReadModelLoader.maximumPages {
      let page = try await client.contacts(cursor: cursor, limit: 200)
      items += page.items
      guard let next = page.nextCursor, seen.insert(next).inserted else { break }
      cursor = next
    }
    var ids = Set<String>()
    return items.filter { ids.insert($0.id).inserted }
  }

  /// Shows the snapshot with `change` and makes the same change to the account's cached one,
  /// so the event stream applies its next change on top of it. Only the change: a history or
  /// the rest of the contacts, read meanwhile, stay.
  private func publishLists(scope: AccountScope, _ change: @escaping @Sendable (inout ReadSnapshot) -> Void) async {
    guard var changed = snapshot else { return }
    change(&changed)
    snapshot = changed
    recordOffline(changed)
    await cache.update(for: scope, change)
  }

  /// Reads the channels the account may join.
  func loadCatalogue() async {
    guard offersWrites, let scope = syncScope, let client = await account.client else { return }
    if catalogue == nil { catalogue = .loading }
    do {
      let entries = try await client.listChannelCatalogue().items
      guard syncScope == scope else { return }
      catalogue = .loaded(entries)
    } catch {
      MeconLog.backend.warning("channel catalogue failed \(MeconLog.describe(error))")
      guard syncScope == scope else { return }
      catalogue = .failed
    }
  }

  /// Changes the account's own label or favourite of a contact. Sent with the revision
  /// held, so a change made elsewhere meanwhile is refused (`revisionConflict`) rather than
  /// overwritten. Nothing is sent to any Companion, and nothing is sent again by itself.
  func editContact(_ contactID: String, label: ContactUpdate.Label?, favourite: Bool?) async {
    guard offersWrites, let scope = syncScope, label != nil || favourite != nil,
          let contact = snapshot?.contacts.first(where: { $0.id == contactID })
    else { return }
    contactEdits[contactID] = .saving
    guard let client = await account.client else {
      contactEdits[contactID] = .refused(.signedOut)
      return
    }
    let update = ContactUpdate(label: label, favourite: favourite, expectedRevision: contact.revision)
    let result: BackendContactEdit
    var saved: Contact?
    do {
      saved = try await client.updateContact(contactID: contactID, update)
      result = .saved
    } catch let error as ReaderAPIError where error.isDefiniteSendRefusal {
      MeconLog.backend.warning("contact change refused contact=\(MeconLog.id(contactID)) \(error.logDescription)")
      result = .refused(BackendWriteRefusal(error))
    } catch {
      MeconLog.backend.warning("contact change not confirmed contact=\(MeconLog.id(contactID)) \(MeconLog.describe(error))")
      result = .notConfirmed
    }
    guard syncScope == scope else { return }
    contactEdits[contactID] = result
    if let saved {
      await publishLists(scope: scope) {
        guard let index = $0.contacts.firstIndex(where: { $0.id == contactID }) else { return }
        $0.contacts[index] = saved
      }
    }
  }

  /// After a conflict or an unconfirmed change: reads the contacts again and forgets the
  /// change's state, so the screen shows what the Backend holds.
  func reloadContact(_ contactID: String) async {
    contactEdits[contactID] = nil
    await reloadLists()
  }

  /// Creates an invite to a channel. Each call mints another invite: the contract gives
  /// this no idempotency key, so it is never repeated by itself.
  func createInvite(channelID: String) async {
    guard offersWrites, let scope = syncScope, invites[channelID] != .creating else { return }
    invites[channelID] = .creating
    guard let client = await account.client else {
      invites[channelID] = .refused(.signedOut)
      return
    }
    let result: BackendChannelInvite
    do {
      result = try await .created(client.createChannelInvite(channelID: channelID))
    } catch let error as ReaderAPIError where error.isDefiniteSendRefusal {
      MeconLog.backend.warning("invite refused channel=\(MeconLog.id(channelID)) \(error.logDescription)")
      result = .refused(BackendWriteRefusal(error))
    } catch {
      MeconLog.backend.warning("invite not confirmed channel=\(MeconLog.id(channelID)) \(MeconLog.describe(error))")
      result = .notConfirmed
    }
    guard syncScope == scope else { return }
    invites[channelID] = result
  }

  /// Another account's writes, edits and invites are never shown; an open write simply
  /// stops being followed, and any channel key or invite it held goes with it.
  private func dropWrites() {
    for task in writeTasks.values {
      task.cancel()
    }
    writeTasks = [:]
    writes = []
    catalogue = nil
    contactEdits = [:]
    invites = [:]
    dropOffers()
  }

  // MARK: Device assignment offers

  /// The account whose offers can be read; nil when the session serves none.
  var offersScope: AccountScope? {
    capabilities?.isAvailable(.assignmentOffers) == true ? syncScope : nil
  }

  /// Reads the open offers. An offer whose answer is under way or not confirmed stays, listed
  /// or not; one answered before this read goes once it is no longer listed. A read that an
  /// endpoint switch overtakes is dropped: its ids are of the endpoint it was sent to.
  func loadOffers() async {
    let endpoint = discovery?.endpoint
    let idInstance = endpoint.flatMap { $0.idScope == "deployment" ? nil : $0.instanceId }
    guard let scope = offersScope, let client = await account.client else { return }
    let settled = Set(offers.filter { $0.answer?.phase == .done }.map(\.id))
    do {
      let listed = try await client.assignmentOffers().items
      guard offersScope == scope, discovery?.endpoint == endpoint else { return }
      let answers = Dictionary(offers.map { ($0.id, $0.answer) }, uniquingKeysWith: { first, _ in first })
      var read = listed.map { BackendOffer(offer: $0, idInstance: idInstance) }
      for index in read.indices {
        read[index].answer = answers[read[index].id] ?? nil
      }
      let ids = Set(read.map(\.id))
      let kept = offers.filter { !ids.contains($0.id) && ($0.isOpen || ($0.answer?.phase == .done && !settled.contains($0.id))) }
      offers = kept + read
      offersFailed = false
    } catch {
      // The page was left.
      guard !Task.isCancelled else { return }
      MeconLog.backend.warning("offers failed \(MeconLog.describe(error))")
      guard offersScope == scope, discovery?.endpoint == endpoint else { return }
      offersFailed = true
    }
  }

  /// Answers an offer, when it may still be answered that way. Posted once.
  func answerOffer(_ id: String, _ choice: BackendOffer.Choice) {
    guard offersScope != nil, let index = offers.firstIndex(where: { $0.id == id }),
          choice == .accept ? offers[index].canAccept : offers[index].canDecline
    else { return }
    postAnswer(BackendOffer.Answer(choice: choice, key: BackendWrite.newKey(), instance: discovery?.endpoint?.instanceId,
                                   phase: .submitting), at: index)
  }

  /// The user's follow-up on an answer that was not confirmed: the same request with the same
  /// key, which the Backend answers as the first time. Nothing calls this by itself.
  ///
  /// In discovery mode an answer is repeated only on its own instance, never on another.
  func repeatOfferAnswer(_ id: String) {
    guard let index = offers.firstIndex(where: { $0.id == id }), canRepeatAnswer(to: offers[index]),
          var answer = offers[index].answer
    else { return }
    answer.phase = .submitting
    postAnswer(answer, at: index, repeated: true)
  }

  /// Whether the answer can be repeated now: it is not confirmed, and the account is on the
  /// instance it was first posted to (always, in manual mode).
  func canRepeatAnswer(to item: BackendOffer) -> Bool {
    offersScope != nil && item.canTryAgain && item.answer?.instance == discovery?.endpoint?.instanceId
  }

  private func postAnswer(_ answer: BackendOffer.Answer, at index: Int, repeated: Bool = false) {
    let id = offers[index].id
    let offerID = offers[index].offer.id
    offers[index].answer = answer
    MeconLog.backend.info("offer answer requested choice=\(answer.choice.rawValue) offer=\(MeconLog.id(id))")
    let account = account
    offerTasks[id] = Task { [weak self] in
      guard let client = await account.client else {
        self?.settleAnswer(answer, to: id, repeated ? .notConfirmed : .refused(.other(.signedOut)))
        return
      }
      guard !Task.isCancelled else { return }
      do {
        switch answer.choice {
        case .accept: _ = try await client.acceptAssignmentOffer(id: offerID, idempotencyKey: answer.key)
        case .decline: _ = try await client.declineAssignmentOffer(id: offerID, idempotencyKey: answer.key)
        }
        guard self?.settleAnswer(answer, to: id, .done) == true else { return }
        if answer.choice == .accept { await self?.reloadForAcceptedOffer() }
      } catch let error as ReaderAPIError where error.isDefiniteSendRefusal {
        MeconLog.backend.warning("offer answer refused offer=\(MeconLog.id(id)) \(error.logDescription)")
        let refusal = BackendOfferRefusal(error)
        let phase: BackendOffer.Phase = repeated && !refusal.settlesRepeat ? .notConfirmed : .refused(refusal)
        guard self?.settleAnswer(answer, to: id, phase) == true else { return }
        // It may have been accepted elsewhere, or by an earlier answer that was lost.
        if refusal == .offer(.answered) { await self?.reloadForAcceptedOffer() }
      } catch {
        MeconLog.backend.warning("offer answer not confirmed offer=\(MeconLog.id(id)) \(MeconLog.describe(error))")
        self?.settleAnswer(answer, to: id, .notConfirmed)
      }
    }
  }

  /// False when the account or its endpoint was left: the answer is no longer held, or is
  /// kept as not confirmed and perhaps repeated since, so a late end of the first post says
  /// nothing of it.
  @discardableResult
  private func settleAnswer(_ answer: BackendOffer.Answer, to id: String, _ phase: BackendOffer.Phase) -> Bool {
    guard !Task.isCancelled, let index = offers.firstIndex(where: { $0.id == id }), offers[index].answer?.key == answer.key
    else { return false }
    offers[index].answer?.phase = phase
    return true
  }

  /// Reads the devices, identities and conversations again: the accepted device brings them.
  private func reloadForAcceptedOffer() async {
    // Not in the middle of a sync that is being paused or replaced.
    await syncStep?.value
    await currentSync?.reloadAfterChange()
  }

  /// Another account's offers are never shown. An answer under way may have reached the
  /// Backend: the next read of the offers tells.
  private func dropOffers() {
    for task in offerTasks.values {
      task.cancel()
    }
    offerTasks = [:]
    offers = []
    offersFailed = false
  }

  /// At an endpoint switch: another endpoint's offers are not shown, except the ones with an
  /// answer that is not confirmed. That answer keeps its key, for a repeat on its own instance.
  private func keepUnconfirmedOffers() {
    offers.removeAll { $0.answer?.phase != .notConfirmed }
    offersFailed = false
  }

  /// Starts the read-only sync again after it stopped on an error.
  func retrySync() async {
    await serialized("retry") {
      await self.stopSync()
      await self.performSync(switching: false)
    }
  }

  /// Runs one sync step at a time, in the order asked for: a step reads what the one before
  /// it left, never a half-made change. Every start, pause and stop of a sync runs in a step.
  /// A step must not ask for another one and wait for it: that one waits for this to end.
  private func serialized(_ name: StaticString, _ step: @escaping @MainActor () async -> Void) async {
    let previous = syncStep
    let next = Task {
      await previous?.value
      MeconLog.backend.info("sync step \(name) started")
      let started = ContinuousClock.now
      await step()
      MeconLog.backend.info("sync step \(name) ended duration_ms=\(MeconLog.milliseconds(since: started))")
    }
    syncStep = next
    await next.value
  }

  private func sync(switching: Bool = false) async {
    await serialized(switching ? "sync-switching" : "sync") { await self.performSync(switching: switching) }
  }

  /// Follows the same account again, keeping drafts and sends. The pause and the start are
  /// one step, so no other sync sees the account paused and drops them.
  private func restartSync() async {
    await serialized("restart") {
      await self.pauseSync()
      await self.performSync(switching: true)
    }
  }

  /// - Parameter switching: an endpoint switch within the enrolled Deployment. Then the
  ///   same user's drafts, sends and snapshot are kept; another user's session drops them.
  private func performSync(switching: Bool) async {
    state = await account.state
    endpoint = await account.baseURL
    sessionUnreachable = await account.sessionUnreachable
    defer { updateOfflineMode() }
    // A session read answered revoked (launch, foreground, reconnect try): offline use ends too,
    // and the account is torn down below even within a switch.
    // Asked of the account too: a second read, its cookie gone, has replaced the state.
    let taken = await account.takeRevocation()
    let revoked = taken || state == .ended(.revoked)
    if revoked {
      if let namespace = endpointNamespace { purgeRevokedOffline(namespace: namespace) }
      // Signed in again since: a new session, started from nothing.
      if case .signedIn = state { await stopSync() }
    }
    if case let .signedIn(session) = state, let client = await account.client {
      let scope = AccountScope(host: client.host, userID: session.user.id)
      await coverageCredentials?.accountSignedIn(
        scope: offlineScope(userID: session.user.id, host: client.host), api: client,
        offered: ReaderCapabilities(session: session).isAvailable(.coverageSources)
      )
      // Before the guard: a failed registration is tried again at any later sync.
      nativePush.sessionSynced(
        available: ReaderCapabilities(session: session).isAvailable(.pushNative),
        session: NativePushSession(host: client.host, userID: session.user.id, csrfToken: session.csrfToken),
        api: client
      )
      await syncWillStart()
      guard scope != syncScope else { return }
      if switching, discoveryUserID == nil || discoveryUserID == session.user.id {
        await pauseSync()
      } else {
        await stopSync()
      }
      if discovery != nil { discoveryUserID = session.user.id }
      let linked = offlineScope(userID: session.user.id, host: client.host)
      integrations.recordIfFirst(linked, now: .now)
      integrationScope = linked
      startOfflineCache(linked, client: client)
      // A return to an endpoint shows what was read there, and its stream resumes from its
      // own cursor, bringing what changed meanwhile.
      if resumeCursors[scope] != nil, let cached = await cache.snapshot(for: scope) { snapshot = cached }
      startSync(client: client, scope: scope)
      resumeFollowing()
    } else if switching, !revoked {
      // No session at the new endpoint yet: nothing is sent, and nothing is dropped.
      await pauseSync()
    } else {
      // A session that ended (revoked, expired) or was removed: no credential stays on this device. Not when the Backend
      // simply could not be reached: the stored session is kept for a later try, and so is the credential.
      if !sessionUnreachable {
        await coverageCredentials?.sessionEnded()
        nativePush.sessionEnded()
      }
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
  /// - keeps drafts, every send's attempt identity, and an answer to a device offer that is
  ///   not confirmed, with its key, which is likewise repeated only on its own instance;
  /// - keeps the snapshot on screen while the new endpoint's is read, unless the two
  ///   instances' ids cannot be matched (then it is dropped at once);
  /// - resumes the new endpoint's event stream from its own cursor, never another's.
  func followDiscovery(deploymentID: String, endpoint next: DiscoveredEndpoint?) async {
    // Asked every second: with nothing to switch, and no switch under way, no step is made.
    if discoverySteps == 0, keepsDiscovery(deploymentID: deploymentID, endpoint: next) { return }
    // At once, not when the step's turn comes: a send that has not left yet is posted nowhere.
    if discovery?.deploymentID == deploymentID { interruptSends() }
    await discoveryStep("discovery-switch") {
      if self.keepsDiscovery(deploymentID: deploymentID, endpoint: next) {
        // The step before this one went there: only the sends stopped above go on.
        self.resumeFollowing()
        return
      }
      if let next, next.deploymentId == deploymentID, let url = next.readerBaseURL {
        await self.switchDiscovery(deploymentID: deploymentID, to: next, url: url)
      } else {
        await self.switchDiscovery(deploymentID: deploymentID, to: nil, url: nil)
      }
    }
  }

  /// A change of the endpoint followed, as one sync step: another sync that ran while the new
  /// account's session is read would take it for another account and drop drafts and sends.
  private func discoveryStep(_ name: StaticString, _ step: @escaping @MainActor () async -> Void) async {
    discoverySteps += 1
    defer { discoverySteps -= 1 }
    await serialized(name, step)
  }

  /// Whether the endpoint chosen is the one followed already. When only its session's end
  /// moved, takes over the new end.
  private func keepsDiscovery(deploymentID: String, endpoint next: DiscoveredEndpoint?) -> Bool {
    if let current = discovery, current.deploymentID == deploymentID, current.endpoint == next { return true }
    // Only the session's end moved (a renewal): nothing to switch.
    if let current = discovery, current.deploymentID == deploymentID, var held = current.endpoint, let next {
      held.sessionExpires = next.sessionExpires
      if held == next {
        discovery = (deploymentID, next)
        return true
      }
    }
    return false
  }

  /// Runs inside a sync step.
  private func switchDiscovery(deploymentID: String, to next: DiscoveredEndpoint?, url: URL?) async {
    let within = discovery?.deploymentID == deploymentID
    let previous = discovery?.endpoint
    if !within {
      cancelSignIn()
      await stopSync()
      syncError = nil
      discoveryUserID = nil
      resumeCursors = [:]
    } else {
      interruptSends()
      keepUnconfirmedOffers()
    }
    discovery = (deploymentID, next)
    MeconLog.backend.info("discovery switch deployment=\(MeconLog.id(deploymentID)) "
      + "endpoint=\(MeconLog.id(next?.endpointId)) within=\(within)")
    if let previous, let next, !previous.sharesIDs(with: next) {
      // Ids read from the instance left mean nothing on this one.
      snapshot = nil
      catalogue = nil
      contactEdits = [:]
      invites = [:]
    }
    guard let next, let url else {
      if within { await pauseSync() }
      state = .signedOut
      endpoint = nil
      updateOfflineMode()
      return
    }
    // A new account for the endpoint, holding the session the discovery client has there.
    account = makeDiscoveredAccount(next, url)
    isBusy = true
    defer { isBusy = false }
    await recordRevocations(of: account, deploymentID: deploymentID)
    await account.restore()
    await performSync(switching: within)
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

  /// Leaving the Deployment: every offline cache of it goes, whoever's it was.
  func forgetOfflineCache(deploymentID: String) {
    forgetOfflineCache(namespace: OfflineCacheScope.deploymentNamespace(deploymentID))
  }

  /// Leaves discovery mode for the manual account, as it was before.
  func leaveDiscovery() async {
    guard discovery != nil || discoverySteps > 0 else { return }
    await discoveryStep("discovery-leave") {
      guard let deploymentID = self.discovery?.deploymentID else { return }
      MeconLog.backend.info("discovery left deployment=\(MeconLog.id(deploymentID))")
      await self.stopSync()
      self.syncError = nil
      self.discovery = nil
      self.discoveryUserID = nil
      self.resumeCursors = [:]
      self.account = self.manualAccount
      self.isBusy = true
      self.errorText = nil
      defer { self.isBusy = false }
      await self.recordRevocations(of: self.account, deploymentID: nil)
      await self.account.restore()
      await self.performSync(switching: false)
    }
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
      MeconLog.backend.warning("send interrupted by an endpoint switch attempt=\(MeconLog.id(outgoing[index].id))")
      outgoing[index].phase = .notConfirmed
    }
    for task in writeTasks.values {
      task.cancel()
    }
    writeTasks = [:]
    for index in writes.indices {
      writes[index].interrupt()
    }
    for task in offerTasks.values {
      task.cancel()
    }
    offerTasks = [:]
    for index in offers.indices {
      offers[index].interrupt()
    }
  }

  /// After a switch: reads again the status of accepted sends of the instance now in use.
  private func resumeFollowing() {
    for item in outgoing where !item.isLocal && item.attemptID != nil && item.isOpen && isOnInstance(of: item) {
      follow(item.id)
    }
    for item in writes where item.isOpen && item.instance == discovery?.endpoint?.instanceId {
      followWrite(item.id)
    }
  }

  // MARK: Offline cache

  /// Discovery: one store per Deployment and user, shared by its endpoints. Manual: per host.
  private func offlineScope(userID: String, host: String) -> OfflineCacheScope {
    if let discovery { .deployment(discovery.deploymentID, userID: userID) } else { .host(host, userID: userID) }
  }

  /// The namespace of the account in use: the signed-in one, else the Deployment or endpoint.
  private var offlineNamespace: String? {
    offlineScope?.namespace ?? endpointNamespace
  }

  /// The namespace of the Deployment or endpoint in use, whoever is signed in.
  private var endpointNamespace: String? {
    if let discovery { return OfflineCacheScope.deploymentNamespace(discovery.deploymentID) }
    return endpoint?.host.map(OfflineCacheScope.hostNamespace)
  }

  /// A signed-in account starts recording. Another user's store in the same namespace is
  /// purged first (an account change); then the lease is renewed when due. Renewal runs on
  /// every sign-in and session start, never in a loop.
  private func startOfflineCache(_ scope: OfflineCacheScope, client: ReaderAPIClient) {
    guard offlineCache != nil else { return }
    if offlineScope != scope { leaseRefresh = nil }
    offlineScope = scope
    enqueueOffline { [weak self] cache in
      _ = try? await cache.activate(scope)
      // Drafts typed earlier, online or offline, come back to the composer; none is sent.
      let kept = await (try? cache.drafts(for: scope)) ?? []
      await self?.restoreDrafts(kept, scope: scope)
      let outcome = await cache.refreshLease(for: scope, client: client)
      await self?.recordLeaseRefresh(outcome, scope: scope)
    }
  }

  /// Signed in and online: renews the lease when it is due (missing, or past half its
  /// lifetime). The cache decides; a refusal is not asked again for hours.
  private func renewLeaseIfSignedIn() async {
    guard let scope = offlineScope, case .signedIn = state, let client = await account.client else { return }
    enqueueOffline { [weak self] cache in
      let outcome = await cache.refreshLease(for: scope, client: client)
      await self?.recordLeaseRefresh(outcome, scope: scope)
    }
  }

  private func recordLeaseRefresh(_ outcome: LeaseRefreshOutcome, scope: OfflineCacheScope) {
    guard offlineScope == scope else { return }
    leaseRefresh = outcome
    MeconLog.backend.info("offline lease \(outcome.logName)")
    // The cache already purged itself (a revoked lease key or session); record nothing more.
    if case .purged = outcome { offlineScope = nil }
  }

  private func recordOffline(_ snapshot: ReadSnapshot) {
    guard let scope = offlineScope, snapshot.scope.userID == scope.userID else { return }
    enqueueOffline { cache in try? await cache.recordSnapshot(snapshot, as: scope) }
  }

  /// - Parameter revoked: the account was revoked: the purge is marked as owed until it succeeds.
  private func purgeOffline(_ scope: OfflineCacheScope, revoked: Bool = false) {
    if offlineScope == scope {
      offlineScope = nil
      leaseRefresh = nil
    }
    if unsavedDraftScope == scope { dropUnsavedDrafts() }
    if offlineAccount == scope { closeOfflineAccount() }
    enqueueOffline { cache in
      if revoked { try? await cache.purgeRevoked(scope) } else { try? await cache.purge(scope) }
    }
  }

  /// Marks a revocation in the offline cache as soon as the account reads it, before its cookie
  /// goes: if the app ends, or the purge fails, it runs at the next launch.
  private func recordRevocations(of account: ReaderAccount, deploymentID: String?) async {
    guard let offlineCache else { return }
    await account.onRevocation { url in
      let namespace = deploymentID.map(OfflineCacheScope.deploymentNamespace) ?? url.host.map(OfflineCacheScope.hostNamespace)
      guard let namespace else { return }
      try? await offlineCache.markRevoked(namespace: namespace)
    }
  }

  /// A discovery probe found a session of the Deployment revoked: purged as for a session read.
  /// Signed in at another endpoint of it that stays the one chosen (`next`), the account goes on
  /// there with a new, empty store. Otherwise it is torn down. False when the revocation could be neither recorded nor acted on:
  /// nothing was done, and the caller asks again.
  func discoveredSessionRevoked(deploymentID: String, next: DiscoveredEndpoint?) async -> Bool {
    let namespace = OfflineCacheScope.deploymentNamespace(deploymentID)
    if let offlineCache, await (try? offlineCache.markRevoked(namespace: namespace)) == nil,
       await (try? offlineCache.purgeNamespace(namespace)) == nil { return false }
    await serialized("revoked") {
      let linked = self.integrationScope
      self.purgeRevokedOffline(namespace: namespace)
      guard let current = self.discovery, current.deploymentID == deploymentID else { return }
      let stays = next != nil && next?.endpointId == current.endpoint?.endpointId && next?.sessionId == current.endpoint?.sessionId
      if stays, case .signedIn = self.state, let linked, let client = await self.account.client {
        self.integrations.recordIfFirst(linked, now: .now)
        self.startOfflineCache(linked, client: client)
        if let snapshot = self.snapshot { self.recordOffline(snapshot) }
      } else {
        await self.coverageCredentials?.sessionEnded()
        self.nativePush.sessionEnded()
        await self.stopSync()
      }
    }
    return true
  }

  /// A session read answered revoked: the store, the lease and the key of the account go, as on
  /// the stream's revocation, and so do the account remembered for offline entry and its link
  /// time. The session's user is not known here, so the signed-in, unlocked or remembered account
  /// of the endpoint or Deployment in use is the one; a namespace remembers one account, the last
  /// signed in. A scope left from another endpoint or Deployment is never touched.
  private func purgeRevokedOffline(namespace: String) {
    MeconLog.backend.info("session revoked; purging the offline store")
    for scope in [integrationScope, offlineScope, offlineAccount].compactMap(\.self) where scope.namespace == namespace {
      integrations.forget(scope)
      purgeOffline(scope, revoked: true)
    }
    enqueueOffline { [weak self] cache in
      let remembered = try? await cache.storedAccount(namespace: namespace)
      try? await cache.purgeRevoked(namespace: namespace)
      if let remembered { await self?.forgetIntegration(remembered) }
    }
  }

  private func forgetIntegration(_ scope: OfflineCacheScope) {
    integrations.forget(scope)
  }

  /// Sign-out, endpoint removed or Deployment left: every store of the namespace goes.
  private func forgetOfflineCache(namespace: String?) {
    offlineScope = nil
    leaseRefresh = nil
    dropUnsavedDrafts()
    closeOfflineAccount()
    guard let namespace else { return }
    enqueueOffline { cache in try? await cache.purgeNamespace(namespace) }
  }

  private func enqueueOffline(_ work: @escaping @Sendable (OfflineCache) async -> Void) {
    guard let offlineCache else { return }
    let previous = offlineWork
    offlineWork = Task {
      await previous?.value
      await work(offlineCache)
    }
  }

  /// Waits for the offline-cache work asked for so far.
  func settleOfflineCache() async {
    await offlineWork?.value
  }

  /// Runs cache work in the offline queue's order and returns its result.
  private func offlineCall<T: Sendable>(_ work: @escaping @Sendable (OfflineCache) async -> T) async -> T? {
    guard let offlineCache else { return nil }
    let previous = offlineWork
    let task = Task {
      await previous?.value
      return await work(offlineCache)
    }
    offlineWork = Task { _ = await task.value }
    return await task.value
  }

  // MARK: Offline mode

  /// What the offline cache shows.
  enum OfflineRead: Equatable {
    /// Not unlocked: only the account-independent shell shows.
    case locked
    case unlocking
    /// Trusted unlock failed or was cancelled; nothing is shown.
    case refused
    /// Unlocked: the conversations, history, drafts and attempts kept for the account.
    case unlocked(OfflineCacheContents)

    var isUnlocked: Bool {
      if case .unlocked = self { true } else { false }
    }

    var contents: OfflineCacheContents? {
      if case let .unlocked(contents) = self { contents } else { nil }
    }
  }

  /// Enters or leaves offline mode when the signals say so. Called wherever a signal changes;
  /// it never polls.
  private func updateOfflineMode() {
    let withoutEndpoint = discovery != nil && discovery?.endpoint == nil
    // With no endpoint chosen the sync is paused: its `.reloading` (kept for the snapshot on
    // screen) is no Backend that answers. A sync that did start again still counts as it is.
    let paused = if withoutEndpoint, case .reloading? = syncStatus { true } else { false }
    let reachability = BackendReachability(
      hasBackend: endpoint != nil || discovery != nil,
      sessionUnreachable: sessionUnreachable,
      sync: paused ? nil : syncStatus,
      discoveryWithoutEndpoint: withoutEndpoint
    )
    let offline = offlineCache != nil && OfflineDetector.isOffline(reachability)
    guard offline != isOffline else { return }
    isOffline = offline
    if offline {
      // The signed-in account, or the one remembered for this Deployment or endpoint.
      let signedIn = offlineScope
      let namespace = offlineNamespace
      offlineAccount = signedIn
      offlineRead = .locked
      guard signedIn == nil, let namespace else { return }
      enqueueOffline { [weak self] cache in
        let remembered = try? await cache.rememberedAccount(namespace: namespace)
        await self?.adoptOfflineAccount(remembered, namespace: namespace)
      }
    } else {
      // Back online: the cache is locked again, and nothing kept is sent by itself.
      flushDrafts()
      closeOfflineAccount()
    }
  }

  private func adoptOfflineAccount(_ scope: OfflineCacheScope?, namespace: String) {
    guard isOffline, offlineAccount == nil, offlineNamespace == namespace else { return }
    offlineAccount = scope
  }

  /// Locks the offline cache and forgets what was read from it.
  private func closeOfflineAccount() {
    offlineAccount = nil
    offlineRead = .locked
    enqueueOffline { cache in await cache.lockOffline() }
  }

  /// Whether Chats shows the offline shell: offline, with an account kept on this device.
  var showsOfflineShell: Bool {
    isOffline && offlineAccount != nil
  }

  /// Asks for trusted local unlock (Face ID, Touch ID or the passcode), then reads the kept
  /// conversations. A refusal shows nothing kept.
  func unlockOffline(reason: String) async {
    guard isOffline, let scope = offlineAccount, offlineRead != .unlocking else { return }
    offlineRead = .unlocking
    let read: Result<OfflineCacheContents?, OfflineCacheError>? = await offlineCall { cache in
      do {
        let contents = try await cache.readForOffline(scope, reason: reason)
        return .success(contents)
      } catch {
        return .failure(error as? OfflineCacheError ?? .unreadable)
      }
    }
    if case .success? = read {
      MeconLog.backend.info("offline unlock succeeded")
    } else {
      MeconLog.backend.warning("offline unlock refused")
    }
    // Back online, purged or another account meanwhile: nothing read is shown.
    guard isOffline, offlineAccount == scope, offlineRead == .unlocking else { return }
    switch read {
    case let .success(contents)?:
      let kept = contents ?? OfflineCacheContents(scope: scope)
      offlineRead = .unlocked(kept)
      restoreDrafts(kept.drafts, scope: scope)
    case .failure?, nil:
      offlineRead = .refused
    }
  }

  /// Set when the app leaves the foreground, until the next return to it.
  private var wasBackgrounded = false
  /// Whether a reconnect attempt is running; a second trigger meanwhile does nothing.
  private var isReconnecting = false
  private var networkTask: Task<Void, Never>?
  /// Called each time the network path returns, online or offline, beside the model's own try.
  var networkReturned: (@MainActor () async -> Void)?

  /// When a returning network path triggers retries of an offline Backend (tests use `[.zero]`).
  var reconnectDelays: [Duration] = [.zero, .seconds(3), .seconds(10)]

  /// The system network path as a stream of "a network path is satisfied", from `NWPathMonitor`.
  /// Ends (and stops the monitor) when its consumer stops.
  nonisolated static func systemPathUpdates() -> AsyncStream<Bool> {
    AsyncStream { continuation in
      let monitor = NWPathMonitor()
      continuation.onTermination = { _ in monitor.cancel() }
      monitor.pathUpdateHandler = { continuation.yield($0.status == .satisfied) }
      // NWPathMonitor requires a DispatchQueue; no Swift concurrency alternative exists.
      monitor.start(queue: .global(qos: .utility))
    }
  }

  /// Follows the network path: when it returns (a change to satisfied), an offline Backend is
  /// tried again, so offline mode ends by itself. Only that change triggers a try, and
  /// `reconnectIfOffline` runs one at a time. Starting again replaces the earlier input.
  func startNetworkMonitoring(_ updates: AsyncStream<Bool> = MeconBackendModel.systemPathUpdates()) {
    networkTask?.cancel()
    networkTask = Task { [weak self] in
      var wasSatisfied: Bool?
      for await satisfied in updates {
        let returned = satisfied && wasSatisfied != true
        wasSatisfied = satisfied
        guard returned else { continue }
        if let networkReturned = self?.networkReturned { Task { await networkReturned() } }
        // A path can report satisfied a moment before names resolve: try a few times, spaced out.
        guard let delays = self?.reconnectDelays else { return }
        for delay in delays {
          if delay > .zero { try? await Task.sleep(for: delay) }
          guard !Task.isCancelled, let self, self.isOffline else { break }
          await self.reconnectIfOffline()
        }
      }
    }
  }

  /// Tries the Backend again while offline, from a trigger the app has anyway (return to the
  /// foreground, the user's Try again). A joined Deployment's discovery loop does this by itself.
  func reconnectIfOffline() async {
    guard isOffline, !isReconnecting else { return }
    isReconnecting = true
    defer { isReconnecting = false }
    if discovery != nil, discovery?.endpoint == nil { return }
    // One session read: while it reaches nothing, offline mode and its unlock stay as they are.
    MeconLog.backend.info("reconnect try while offline")
    await account.refreshSession()
    guard await !(account.sessionUnreachable), isOffline else { return }
    if syncScope != nil {
      // The stream stopped or is still backing off: start it again now, keeping what is on
      // screen, drafts and sends.
      await restartSync()
    } else {
      await sync()
    }
  }

  /// The app left the foreground, where iOS may suspend it and cut a sync off.
  func enteredBackground() {
    wasBackgrounded = true
  }

  /// The app is in the foreground again. Offline, the Backend is tried as above. A sync that
  /// is not live (a read failed or was cut off, or the stream was lost) is started again from
  /// its cursor, or with the staged load when it has none. A live stream is left alone.
  func returnedToForeground() async {
    let returned = wasBackgrounded
    wasBackgrounded = false
    if isOffline { return await reconnectIfOffline() }
    guard returned, !isReconnecting else { return }
    isReconnecting = true
    defer { isReconnecting = false }
    guard syncScope != nil else {
      // The session read itself got no answer: nothing was started.
      if sessionUnreachable { await refresh() }
      return
    }
    switch syncStatus {
    case .connecting, .loading, .reloading, .reconnecting, .ended(.failed):
      MeconLog.backend.info("returned to foreground: restarting sync from \(Self.logName(syncStatus))")
      await restartSync()
    case .live, .ended, nil:
      break
    }
  }

  /// The kept conversations, for Chats while offline and unlocked.
  private var offlineChats: [BackendChat] {
    guard let contents = offlineRead.contents, let scope = offlineAccount else { return [] }
    let chatScope = if let discovery {
      AccountScope(host: discovery.deploymentID, userID: scope.userID)
    } else {
      AccountScope(host: endpoint?.host ?? scope.namespace, userID: scope.userID)
    }
    return BackendChat.chats(fromCache: contents, scope: chatScope)
  }

  func offlineConversation(_ conversationID: String) -> CachedConversation? {
    offlineRead.contents?.conversations.first { $0.id == conversationID }
  }

  /// The kept history of a conversation, oldest first.
  func offlineHistory(_ conversationID: String) -> [CachedMessage] {
    (offlineRead.contents?.history ?? []).filter { $0.conversationID == conversationID }
  }

  /// The conversation's offline send attempts, oldest first, with the state to show: one this
  /// run is not sending now and that never got its answer shows as not confirmed.
  func offlineAttempts(_ conversationID: String) -> [OfflineAttemptRow] {
    let sending = Set(offlineSending.map(\.clientAttemptID))
    let kept = (offlineRead.contents?.attempts ?? []).filter { !sending.contains($0.clientAttemptID) }
    return (kept + offlineSending)
      .filter { $0.conversationID == conversationID }
      .sorted { $0.createdAt < $1.createdAt }
      .map { OfflineAttemptRow(attempt: $0, state: .shown($0.state, inFlight: sending.contains($0.clientAttemptID))) }
  }

  func offlineIdentityName(_ conversationID: String) -> String? {
    guard let contents = offlineRead.contents,
          let conversation = contents.conversations.first(where: { $0.id == conversationID })
    else { return nil }
    return contents.identities?.first { $0.id == conversation.identityID }?.displayName
  }

  /// Whether a send or receive in the conversation may go through the connected Companion now.
  func offlineDecision(_ operation: OfflineOperation, conversationID: String, companionPublicKey: Data?) async -> OfflineDecision {
    guard isOffline, let scope = offlineAccount, offlineRead.isUnlocked else { return .blocked(.locked) }
    let decision = await offlineCall { cache in
      await (try? cache.decideOffline(operation, conversationID: conversationID, companionPublicKey: companionPublicKey,
                                      for: scope)) ?? .blocked(.locked)
    }
    return decision ?? .blocked(.locked)
  }

  /// Sends once through the connected Companion while offline, when the lease permits it now
  /// and the Companion holds the conversation's identity (checked again here, at send time).
  /// Otherwise nothing is sent and the text stays a draft. The attempt is recorded; it is never
  /// sent again by itself, offline or once back online.
  @discardableResult
  func sendOffline(text: String, conversationID: String, destination: LocalDestination, companionPublicKey: Data?,
                   transmit: @escaping LocalTransmit) async -> OfflineSendResult? {
    guard isOffline, !text.isEmpty, let scope = offlineAccount, offlineRead.isUnlocked else { return nil }
    let attempt = CachedAttempt(clientAttemptID: "att_" + UUID().uuidString.lowercased(), conversationID: conversationID,
                                createdAt: .now, state: OfflineAttemptState.sending.rawValue, text: text)
    offlineSending.append(attempt)
    setDraft("", for: conversationID)
    let result = await offlineCall { cache -> OfflineSendResult? in
      try? await cache.sendOffline(text: text, conversationID: conversationID, attemptID: attempt.clientAttemptID,
                                   companionPublicKey: companionPublicKey, for: scope) { text in
        switch await transmit(text, destination) {
        case .sent: .sent
        case .failed: .failed
        case .notConfirmed: .notConfirmed
        }
      }
    } ?? nil
    MeconLog.backend.info("offline send attempt=\(MeconLog.id(attempt.clientAttemptID)) conversation=\(MeconLog.id(conversationID)) "
      + "result=\(result.logName)")
    offlineSending.removeAll { $0.clientAttemptID == attempt.clientAttemptID }
    if case .attempted = result {
      await reloadOfflineContents(scope)
    } else if draft(for: conversationID).isEmpty {
      // Nothing was sent: the text is a draft again.
      setDraft(text, for: conversationID)
    }
    return result
  }

  /// Reads the unlocked account's contents again (after an offline send), with no new prompt.
  private func reloadOfflineContents(_ scope: OfflineCacheScope) async {
    let contents = await offlineCall { cache in try? await cache.unlockedContents(scope) } ?? nil
    guard isOffline, offlineAccount == scope, offlineRead.isUnlocked, let contents else { return }
    offlineRead = .unlocked(contents)
  }

  // MARK: Read-only sync

  private func startSync(client: ReaderAPIClient, scope: AccountScope) {
    // Its step stopped the sync before it; never two at once, should one be missed.
    syncTask?.cancel()
    syncScope = scope
    syncStatus = .connecting
    let sync = AccountSync(client: client, scope: scope, cache: cache, resumeFrom: resumeCursors[scope])
    currentSync = sync
    syncTask = Task { [weak self] in
      let runner = Task { await sync.run() }
      defer { runner.cancel() }
      for await update in sync.updates {
        guard !Task.isCancelled, let self, self.syncScope == scope else { return }
        switch update {
        case let .snapshot(snapshot):
          self.snapshot = snapshot
          self.recordOffline(snapshot)
        case let .status(status):
          self.syncStatus = status
          if case let .ended(end) = status { self.syncError = (scope.host, BackendErrorSummary(end: end)) }
          self.updateOfflineMode()
        }
      }
      // A sync that was paused or replaced leaves the status of its successor alone.
      guard let self, self.currentSync === sync, case let .ended(reason)? = self.syncStatus else { return }
      // A failed sync keeps its last snapshot on screen, marked stopped, with Retry.
      if case .failed = reason { return }
      // A confirmed revocation ends offline use too: the account's cache and its key go.
      if case .revoked = reason, let offline = self.offlineScope { self.purgeOffline(offline, revoked: true) }
      if case .revoked = reason, let linked = self.integrationScope { self.integrations.forget(linked) }
      // The session ended or changed hands: forget what was shown and let the account
      // read its session again, which moves to signed out or to the new user.
      self.snapshot = nil
      self.syncTask = nil
      Task { await self.refresh() }
    }
  }

  private func stopSync() async {
    // Draft edits still to write go to the account they were typed for, before it is left.
    flushDrafts()
    syncTask?.cancel()
    syncTask = nil
    currentSync = nil
    // Every endpoint's cached snapshot of this account goes, not only the current one's.
    await cache.discardAll()
    resumeCursors = [:]
    syncScope = nil
    integrationScope = nil
    snapshot = nil
    syncStatus = nil
    // Another account's sends are never shown; an open one simply stops being followed.
    for task in sendTasks.values {
      task.cancel()
    }
    sendTasks = [:]
    outgoing = []
    // Offline, with no session, the unlocked account's drafts stay in the composer.
    if case .signedIn = state { drafts = [:] } else if !(isOffline && offlineRead.isUnlocked) { drafts = [:] }
    dropWrites()
    updateOfflineMode()
  }

  /// Stops following the endpoint left, at a switch within the Deployment, keeping what the
  /// same user still needs: the snapshot on screen, drafts, sends, and the endpoint's cached
  /// snapshot and cursor for a return to it.
  func pauseSync() async {
    syncTask?.cancel()
    syncTask = nil
    if let scope = syncScope, let sync = currentSync {
      let cursor = await readResumeCursor(sync)
      // Stopped or replaced meanwhile: what is there now is not this pause's to clear.
      guard currentSync === sync else { return }
      resumeCursors[scope] = cursor
    }
    currentSync = nil
    syncScope = nil
    syncStatus = snapshot == nil ? nil : .reloading
    updateOfflineMode()
  }
}

private extension LeaseRefreshOutcome {
  /// The case only; a failure by its kind, status, code and request id, never its text.
  var logName: String {
    switch self {
    case .renewed: "renewed"
    case .current: "current"
    case .deferred: "deferred"
    case .notOffered: "not offered"
    case .signingUnavailable: "signing unavailable"
    case .rejected: "rejected"
    case .purged: "purged"
    case let .failed(error): "failed \(error.logDescription)"
    }
  }
}

private extension OfflineSendResult? {
  var logName: String {
    switch self {
    case nil: "none"
    case .alreadyAttempted: "already attempted"
    case let .attempted(state): "attempted \(state.rawValue)"
    case let .blocked(block):
      switch block {
      case .locked: "blocked locked"
      case .conversationUnknown: "blocked conversation unknown"
      case .identityUnknown: "blocked identity unknown"
      case .identityWithoutDevice: "blocked identity without device"
      case .directNotPermitted: "blocked direct not permitted"
      case .noLease: "blocked no lease"
      case .lease: "blocked lease"
      case .noCompanion: "blocked no companion"
      case .identityKeyTooShort: "blocked identity key too short"
      case .companionNotIdentity: "blocked companion not identity"
      }
    }
  }
}
