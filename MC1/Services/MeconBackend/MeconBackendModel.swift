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
  }
}
