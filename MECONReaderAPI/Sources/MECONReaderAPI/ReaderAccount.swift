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
    /// The link was confirmed; the user types the code its page showed (`confirm(code:)`).
    /// `attemptsLeft` is known after a wrong code (the fifth wrong one ends the request).
    case awaitingCode(expiresAt: Date, attemptsLeft: Int?)
    case signedIn(Session)
    /// The last sign-in or session ended without one; tell the user why.
    case ended(EndReason)
  }

  public enum EndReason: Sendable, Equatable {
    /// A stored session is no longer valid: it expired, or a plain 401 gave no reason.
    case sessionExpired
    /// The Backend answered that the session or the credential was revoked
    /// (`OfflineCache.revocationCodes`). The account's offline store goes too.
    case revoked
    /// The link was opened, but the approval went to an earlier poll.
    case approvalLost
    /// The link was not opened in time, or the request ended before the code was accepted.
    case linkExpired
    /// The fifth wrong code ended the request; sign in again.
    case codeAttemptsExhausted
    /// The Backend refused access (`code` from its error body, if any).
    case accessDenied(String?)
  }

  public typealias ClientFactory = @Sendable (_ baseURL: URL, _ cookieStore: any SessionCookieStore) -> ReaderAPIClient
  public typealias CookieStoreFactory = @Sendable (_ host: String) -> any SessionCookieStore

  public private(set) var state: State = .noEndpoint
  public private(set) var baseURL: URL?
  /// Whether the last session read got no usable answer from the endpoint (offline, a timeout,
  /// a 5xx or an unreadable answer). A 401 or 403 is an answer, so it clears this. One of the
  /// signals offline mode is entered on (`OfflineDetector`).
  public private(set) var sessionUnreachable = false
  /// A session read was answered revoked and no one has acted on it yet (`takeRevocation`).
  /// Apart from `state`, which a second read replaces once the cookie is gone.
  private var revocationSeen = false
  private var recordRevocation: (@Sendable (_ baseURL: URL) async -> Void)?

  private let endpointStore: any ReaderEndpointStore
  private let cookieStoreFor: CookieStoreFactory
  private let makeClient: ClientFactory
  private let allowInsecureLoopback: Bool
  /// The login request waiting for its code; never exposed.
  private var pendingRequestID: String?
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

  /// The session cookie held for the configured endpoint, if any. For a caller that must hand the session on, such as the
  /// endpoint-discovery client recording a sign-in made at the endpoint it chose; never log it.
  public func sessionCookie() -> SessionCookie? {
    try? current?.cookies.load()
  }

  /// Sets what records a revocation where it survives the app ending. It runs before the revoked
  /// session's cookie is forgotten: after that no read would be answered revoked again.
  public func onRevocation(_ record: @escaping @Sendable (_ baseURL: URL) async -> Void) {
    recordRevocation = record
  }

  /// Whether a session at the current endpoint was answered revoked since this was last called,
  /// whatever the state has become since.
  public func takeRevocation() -> Bool {
    defer { revocationSeen = false }
    return revocationSeen
  }

  /// Loads the stored endpoint and checks any stored session against the Backend.
  public func restore() async {
    guard let stored = try? endpointStore.load(),
          (try? ReaderAPIClient.validate(baseURL: stored, allowInsecureLoopback: allowInsecureLoopback)) != nil
    else {
      sessionUnreachable = false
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
    pendingRequestID = nil
    activate(newURL)
    sessionUnreachable = false
    state = .signedOut
  }

  /// Forgets the endpoint and signs out of it locally. The app returns to standalone.
  public func removeEndpoint() throws {
    try current?.cookies.clear()
    try endpointStore.save(nil)
    pendingRequestID = nil
    current = nil
    baseURL = nil
    revocationSeen = false
    sessionUnreachable = false
    state = .noEndpoint
  }

  /// Signs in by magic link and waits for the link to be opened and confirmed. Then the
  /// state is `awaitingCode` and this returns: the user types the code the link's page
  /// showed and the caller passes it to `confirm(code:)`. Cancel the calling task to stop
  /// waiting; the state then returns to signed out. A new sign-in forgets a pending one.
  public func signIn(email: String) async throws {
    guard let client = current?.client else { throw ReaderAPIError.invalidArgument("no endpoint configured") }
    pendingRequestID = nil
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
      case .codeRequired:
        pendingRequestID = started.requestID
        state = .awaitingCode(expiresAt: started.expiresAt.date, attemptsLeft: nil)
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

  /// Sends the confirmation code of the pending sign-in. Only in `awaitingCode`. On success
  /// the session is read and the state is `signedIn`. A wrong code (422 `code_rejected`)
  /// updates the attempts left, or ends the sign-in with `codeAttemptsExhausted` when none
  /// are left; an ended request (404) ends it as `linkExpired`. Each is rethrown. A code
  /// that is not 8 characters of the alphabet is refused locally and changes nothing.
  /// Throttling and other failures leave the state as it was.
  public func confirm(code: String) async throws {
    guard let client = current?.client, let requestID = pendingRequestID,
          case let .awaitingCode(expiresAt, _) = state
    else { throw ReaderAPIError.invalidArgument("no sign-in is waiting for a code") }
    do {
      try await client.confirmLogin(requestID: requestID, code: code)
    } catch {
      // A sign-out or a new sign-in while the request was in flight owns the state now.
      guard pendingRequestID == requestID else { throw error }
      switch error {
      case let ReaderAPIError.invalidRequest(body) where body?.code == "code_rejected":
        if body?.attemptsLeft == 0 {
          pendingRequestID = nil
          state = .ended(.codeAttemptsExhausted)
        } else if let left = body?.attemptsLeft {
          state = .awaitingCode(expiresAt: expiresAt, attemptsLeft: left)
        }
      case ReaderAPIError.notFound:
        pendingRequestID = nil
        state = .ended(.linkExpired)
      default:
        break
      }
      throw error
    }
    guard pendingRequestID == requestID else { return }
    pendingRequestID = nil
    await refreshSession()
  }

  /// Signs out at the Backend when it can, and always forgets the session locally.
  public func signOut() async {
    pendingRequestID = nil
    if let client = current?.client { try? await client.logout() }
    try? current?.cookies.clear()
    sessionUnreachable = false
    state = current == nil ? .noEndpoint : .signedOut
  }

  /// Re-reads the session, for app launch and return to foreground.
  public func refreshSession() async {
    guard let (client, cookies) = current else {
      sessionUnreachable = false
      state = .noEndpoint
      return
    }
    let held = try? cookies.load()
    do {
      state = try await .signedIn(client.session())
      sessionUnreachable = false
    } catch let error as ReaderAPIError where OfflineCache.isConfirmedRevocation(error) {
      // A revocation, not an expiry: the caller purges the account's offline store.
      sessionUnreachable = false
      revocationSeen = true
      state = .ended(.revoked)
      if let recordRevocation, let baseURL { await recordRevocation(baseURL) }
      // Not a session signed in meanwhile.
      if (try? cookies.load())?.value == held?.value { try? cookies.clear() }
    } catch ReaderAPIError.unauthenticated {
      sessionUnreachable = false
      try? cookies.clear()
      state = held != nil ? .ended(.sessionExpired) : .signedOut
    } catch let ReaderAPIError.forbidden(body) {
      sessionUnreachable = false
      state = .ended(.accessDenied(body?.code))
    } catch {
      // Offline or the Backend is unavailable: keep any stored session for a later try.
      sessionUnreachable = true
      if case .signedIn = state { return }
      state = .signedOut
    }
  }

  private func activate(_ url: URL) {
    let host = url.host?.lowercased() ?? ""
    // A revocation at another host is not this one's.
    if host != baseURL?.host?.lowercased() { revocationSeen = false }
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
