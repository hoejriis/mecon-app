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
@MainActor
@Observable
final class MeconBackendModel {
  static let shared = MeconBackendModel()

  /// Keychain service for session cookies; the account is the endpoint host.
  static let keychainService = "io.github.hoejriis.mecon.reader-session"

  private(set) var state: ReaderAccount.State = .noEndpoint
  private(set) var endpoint: URL?
  private(set) var errorText: String?
  private(set) var isBusy = false

  private let account: ReaderAccount
  private var signInTask: Task<Void, Never>?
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
          await MainActor.run { self?.state = state }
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

  private func sync() async {
    state = await account.state
    endpoint = await account.baseURL
  }
}
