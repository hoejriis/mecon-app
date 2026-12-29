import Foundation
import MECONReaderAPI

/// The latest APNs device token of this launch. Kept in memory only and never persisted; a log
/// line holds its first 8 characters at most.
@MainActor
final class PushDeviceTokenHolder {
  static let shared = PushDeviceTokenHolder()
  var token: Data?
}

/// The two push token calls of the Reader API.
protocol NativePushAPI: Sendable {
  func putPushToken(_ request: NativePushRequest) async throws
  func removePushToken(_ request: NativePushRequest) async throws
}

extension ReaderAPIClient: NativePushAPI {
  func putPushToken(_ request: NativePushRequest) async throws {
    _ = try await registerNativePush(request)
  }

  func removePushToken(_ request: NativePushRequest) async throws {
    try await deregisterNativePush(request)
  }
}

/// What tells one signed-in session from another, without holding its cookie.
struct NativePushSession: Equatable, Sendable {
  var host: String
  var userID: String
  var csrfToken: String?
}

/// One token registered, or to register, for one session.
struct NativePushAttempt: Equatable, Sendable {
  var request: NativePushRequest
  var session: NativePushSession

  /// The same token for the same account on the same Backend, whichever of its sessions asks.
  func sameAccount(as other: NativePushAttempt) -> Bool {
    request == other.request && session.host == other.session.host && session.userID == other.session.userID
  }
}

/// Keeps the Backend's push token in step with the signed-in session: registers when the
/// session offers `push_native` and a device token is at hand, once per (token, session),
/// and removes it before a sign-out. The platform's part (asking APNs for a token) is
/// passed in.
@MainActor
final class NativePushRegistrar {
  nonisolated static func environment(isDebugBuild: Bool) -> NativePushEnvironment {
    isDebugBuild ? .sandbox : .production
  }

  nonisolated static var buildEnvironment: NativePushEnvironment {
    #if DEBUG
      environment(isDebugBuild: true)
    #else
      environment(isDebugBuild: false)
    #endif
  }

  /// The registration to make now, or nil: without the capability or a token, or when the
  /// same pair is already registered or on its way, or the Backend refused this token for this
  /// account (a refusal does not depend on the session, so a renewed one does not retry it).
  nonisolated static func attempt(
    available: Bool, token: Data?, session: NativePushSession, appID: String,
    environment: NativePushEnvironment, settled: NativePushAttempt?, pending: NativePushAttempt?,
    refused: NativePushAttempt? = nil
  ) -> NativePushAttempt? {
    guard available, let token, !token.isEmpty else { return nil }
    let attempt = NativePushAttempt(
      request: NativePushRequest(token: NativePush.hex(token), appID: appID, environment: environment),
      session: session
    )
    if let refused, attempt.sameAccount(as: refused) { return nil }
    // While a request is on its way, it is what the Backend will hold next.
    return attempt == (pending ?? settled) ? nil : attempt
  }

  private let appID: String
  private let environment: NativePushEnvironment
  private let deviceToken: @MainActor () -> Data?
  private let requestDeviceToken: @MainActor () -> Void

  /// The signed-in session as last synced; nil when there is none.
  private var context: (available: Bool, session: NativePushSession, api: any NativePushAPI)?
  private var requestedFor: NativePushSession?
  /// The last attempt the Backend answered for good: registered, or refused (not retried).
  private var settled: NativePushAttempt?
  private var pending: NativePushAttempt?
  /// The last attempt the Backend refused (409 or 422): not retried for that account and token.
  private var refused: NativePushAttempt?
  /// What the Backend holds, and the client it was registered through.
  private var registered: (attempt: NativePushAttempt, api: any NativePushAPI)?
  /// A session being signed out: nothing is registered for it again.
  private var retired: NativePushSession?
  /// A session that ended by itself: the Backend dropped its tokens, so a registration that
  /// answers after the end is not recorded.
  private var ended: NativePushSession?
  /// Registrations run one after another.
  private var work: Task<Void, Never>?

  init(
    appID: String = Bundle.main.bundleIdentifier ?? "",
    environment: NativePushEnvironment = NativePushRegistrar.buildEnvironment,
    deviceToken: @escaping @MainActor () -> Data? = { nil },
    requestDeviceToken: @escaping @MainActor () -> Void = {}
  ) {
    self.appID = appID
    self.environment = environment
    self.deviceToken = deviceToken
    self.requestDeviceToken = requestDeviceToken
  }

  /// The registration in words, for the diagnostics export; never the token.
  var diagnosticState: String {
    let status = if registered != nil {
      "registered"
    } else if pending != nil {
      "pending"
    } else if refused != nil {
      "refused"
    } else {
      "not registered"
    }
    return "\(status) (\(environment.rawValue), device token \(deviceToken() == nil ? "absent" : "present"))"
  }

  /// Called at every sync of a signed-in session.
  func sessionSynced(available: Bool, session: NativePushSession, api: any NativePushAPI) {
    context = (available, session, api)
    // A different session: the one signed out earlier no longer needs guarding. Any sync
    // proves the session it names is alive, so nothing it registers is for an ended one.
    if let gone = retired, gone != session { retired = nil }
    ended = nil
    guard available, session != retired else { return }
    // Once per session, and again while no token has arrived. The answer comes back through
    // `deviceTokenChanged`, which never asks again, so this cannot loop.
    if deviceToken() == nil || requestedFor != session {
      requestedFor = session
      MeconLog.push.info("push token requested from the system")
      requestDeviceToken()
    }
    registerIfNeeded()
  }

  func deviceTokenChanged() {
    registerIfNeeded()
  }

  /// The session ended by itself: nothing to remove with it, and nothing to remember.
  func sessionEnded() {
    // A second end with no session left keeps the guard of the first.
    if let session = context?.session { ended = session }
    context = nil
    requestedFor = nil
    settled = nil
    pending = nil
    registered = nil
  }

  /// Removes the registered token while the session still stands. Its errors are ignored:
  /// a sign-out never fails because of it.
  func deregister() async {
    if let session = context?.session { retired = session }
    context = nil
    requestedFor = nil
    await work?.value
    let held = registered
    registered = nil
    settled = nil
    guard let held else { return }
    do {
      try await held.api.removePushToken(held.attempt.request)
      MeconLog.push.info("push token removed from the Backend")
    } catch {
      MeconLog.push.warning("push token removal failed \(MeconLog.describe(error))")
    }
  }

  /// Removes the registered token from a Backend the app is leaving while its session there
  /// stays alive (an endpoint switch sends no logout). Unlike `deregister`, the session is not
  /// retired: coming back to it registers again. Errors are ignored.
  func release() async {
    context = nil
    requestedFor = nil
    await work?.value
    let held = registered
    registered = nil
    settled = nil
    guard let held else { return }
    do {
      try await held.api.removePushToken(held.attempt.request)
    } catch {
      MeconLog.push.warning("push token removal from the endpoint being left failed \(MeconLog.describe(error))")
    }
  }

  /// Waits for the registration under way, if any.
  func settle() async {
    await work?.value
  }

  private func registerIfNeeded() {
    guard let context, context.session != retired,
          let attempt = Self.attempt(
            available: context.available, token: deviceToken(), session: context.session, appID: appID,
            environment: environment, settled: settled, pending: pending, refused: refused
          )
    else { return }
    pending = attempt
    let api = context.api
    let previous = work
    work = Task { [weak self] in
      await previous?.value
      await self?.register(attempt, api: api)
    }
  }

  private func register(_ attempt: NativePushAttempt, api: any NativePushAPI) async {
    defer { if pending == attempt { pending = nil } }
    guard attempt.session != retired else { return }
    // Another account or Backend (an endpoint switch sends no logout): its registration is
    // removed first, so the old Backend stops waking this device for the old account.
    if let held = registered, held.attempt.session.host != attempt.session.host
      || held.attempt.session.userID != attempt.session.userID {
      registered = nil
      do {
        try await held.api.removePushToken(held.attempt.request)
      } catch {
        MeconLog.push.warning("push token removal from the previous account failed \(MeconLog.describe(error))")
      }
    }
    let started = ContinuousClock.now
    do {
      try await api.putPushToken(attempt.request)
      MeconLog.push.info("push registered with the Backend environment=\(attempt.request.environment.rawValue) "
        + "duration_ms=\(MeconLog.milliseconds(since: started))")
      // A session that ended while the request was on its way took its tokens with it.
      guard attempt.session != ended else { return }
      registered = (attempt, api)
      settled = attempt
    } catch let error as ReaderAPIError where error.kind == "conflict" {
      MeconLog.push.warning("push registration refused: token held by another user; not retried \(error.logDescription)")
      settled = attempt
      refused = attempt
    } catch let error as ReaderAPIError where error.kind == "invalid_request" {
      MeconLog.push.error("push registration refused as invalid; not retried \(error.logDescription)")
      settled = attempt
      refused = attempt
    } catch {
      MeconLog.push.warning("push registration failed; retried at the next sync \(MeconLog.describe(error))")
    }
  }
}
