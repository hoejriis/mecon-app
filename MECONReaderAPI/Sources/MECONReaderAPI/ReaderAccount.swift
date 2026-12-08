import Foundation

/// Where the app keeps the configured Backend endpoint between launches.
public protocol ReaderEndpointStore: Sendable {
  func load() throws -> URL?
  func save(_ baseURL: URL?) throws
}

/// Keeps the endpoint in memory only. For tests and callers that do not persist.
public final class InMemoryEndpointStore: ReaderEndpointStore, @unchecked Sendable {
  private let lock = NSLock()
  private var baseURL: URL?

  public init(initial: URL? = nil) {
    baseURL = initial
  }

  public func load() throws -> URL? {
    lock.lock(); defer { lock.unlock() }
    return baseURL
  }

  public func save(_ baseURL: URL?) throws {
    lock.lock(); defer { lock.unlock() }
    self.baseURL = baseURL
  }
}

/// One configured Backend endpoint and the signed-in account on it.
///
/// Credentials are partitioned by endpoint host: each host gets its own
/// `SessionCookieStore`, so switching endpoints never sends one Backend's session to
/// another. Only `https` endpoints are accepted (plain `http` to a loopback host only with
/// `allowInsecureLoopback`). Nothing here grants device or MECON privileges; it only
/// holds a Reader session.
public actor ReaderAccount {
  public enum State: Sendable, Equatable {
    /// No endpoint configured; the app runs standalone.
    case noEndpoint
    /// An endpoint is configured and there is no session.
    case signedOut
    /// A link was mailed (or silently not sent); waiting for it to be opened.
    case awaitingApproval(expiresAt: Date)
    case signedIn(Session)
    /// The last sign-in or session ended without one; tell the user why.
    case ended(EndReason)
  }

  public enum EndReason: Sendable, Equatable {
    /// A stored session is no longer valid (expired or revoked).
    case sessionExpired
    /// The link was opened, but the approval went to an earlier poll.
    case approvalLost
    /// The link was not opened in time.
    case linkExpired
    /// The Backend refused access (`code` from its error body, if any).
    case accessDenied(String?)
  }

  public typealias ClientFactory = @Sendable (_ baseURL: URL, _ cookieStore: any SessionCookieStore) -> ReaderAPIClient
  public typealias CookieStoreFactory = @Sendable (_ host: String) -> any SessionCookieStore

  public private(set) var state: State = .noEndpoint
  public private(set) var baseURL: URL?

  private let endpointStore: any ReaderEndpointStore
  private let cookieStoreFor: CookieStoreFactory
  private let makeClient: ClientFactory
  private let allowInsecureLoopback: Bool
  private var current: (client: ReaderAPIClient, cookies: any SessionCookieStore)?

  /// - Parameters:
  ///   - makeClient: builds the client for an endpoint; the default uses
  ///     `URLSessionTransport` with that endpoint's cookie store.
  public init(
    endpointStore: any ReaderEndpointStore,
    cookieStores: @escaping CookieStoreFactory,
    allowInsecureLoopback: Bool = false,
    makeClient: ClientFactory? = nil
  ) {
    self.endpointStore = endpointStore
    cookieStoreFor = cookieStores
    self.allowInsecureLoopback = allowInsecureLoopback
    self.makeClient = makeClient ?? { baseURL, cookies in
      ReaderAPIClient(
        baseURL: baseURL, transport: URLSessionTransport(cookieStore: cookies),
        allowInsecureLoopback: allowInsecureLoopback
      )
    }
  }

  /// The client for the configured endpoint, for reads once signed in.
  public var client: ReaderAPIClient? {
    current?.client
  }

  /// Loads the stored endpoint and checks any stored session against the Backend.
  public func restore() async {
    guard let stored = try? endpointStore.load(),
          (try? ReaderAPIClient.validate(baseURL: stored, allowInsecureLoopback: allowInsecureLoopback)) != nil
    else {
      state = .noEndpoint
      return
    }
    activate(stored)
    await refreshSession()
  }

  /// Sets the endpoint. A different host gets its own cookie store; the previous host's
  /// session is left in its own store and is never sent to the new host.
  public func configure(baseURL newURL: URL) throws {
    try ReaderAPIClient.validate(baseURL: newURL, allowInsecureLoopback: allowInsecureLoopback)
    try endpointStore.save(newURL)
    activate(newURL)
    state = .signedOut
  }

  /// Forgets the endpoint and signs out of it locally. The app returns to standalone.
  public func removeEndpoint() throws {
    try current?.cookies.clear()
    try endpointStore.save(nil)
    current = nil
    baseURL = nil
    state = .noEndpoint
  }

  /// Signs in by magic link and waits for the link to be opened. Cancel the calling task
  /// to stop waiting; the state then returns to signed out.
  public func signIn(email: String) async throws {
    guard let client = current?.client else { throw ReaderAPIError.invalidArgument("no endpoint configured") }
    let started: LoginStarted
    do {
      started = try await client.startLogin(email: email)
    } catch {
      try record(error)
      return
    }
    state = .awaitingApproval(expiresAt: started.expiresAt.date)
    do {
      switch try await client.waitForLogin(started) {
      case let .signedIn(session): state = .signedIn(session)
      case .approvalLost: state = .ended(.approvalLost)
      case .expired: state = .ended(.linkExpired)
      }
    } catch is CancellationError {
      state = .signedOut
      throw CancellationError()
    } catch {
      try record(error)
    }
  }

  /// Signs out at the Backend when it can, and always forgets the session locally.
  public func signOut() async {
    if let client = current?.client { try? await client.logout() }
    try? current?.cookies.clear()
    state = current == nil ? .noEndpoint : .signedOut
  }

  /// Re-reads the session, for app launch and return to foreground.
  public func refreshSession() async {
    guard let (client, cookies) = current else {
      state = .noEndpoint
      return
    }
    let hadCookie = (try? cookies.load()) != nil
    do {
      state = try await .signedIn(client.session())
    } catch ReaderAPIError.unauthenticated {
      try? cookies.clear()
      state = hadCookie ? .ended(.sessionExpired) : .signedOut
    } catch let ReaderAPIError.forbidden(body) {
      state = .ended(.accessDenied(body?.code))
    } catch {
      // Offline or the Backend is unavailable: keep any stored session for a later try.
      if case .signedIn = state { return }
      state = .signedOut
    }
  }

  private func activate(_ url: URL) {
    let host = url.host?.lowercased() ?? ""
    let cookies = cookieStoreFor(host)
    current = (makeClient(url, cookies), cookies)
    baseURL = url
  }

  /// Maps an error that ends a sign-in to a state; errors the user can retry are rethrown.
  private func record(_ error: Error) throws {
    switch error {
    case let ReaderAPIError.forbidden(body):
      state = .ended(.accessDenied(body?.code))
    case ReaderAPIError.unauthenticated:
      state = .signedOut
    default:
      state = .signedOut
      throw error
    }
  }
}
