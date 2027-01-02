import Foundation
import MECONReaderAPI

/// What the join flow needs of endpoint discovery: `EndpointDiscoveryRunner` in the app, a fake in tests.
protocol DeploymentDiscoveryDriving: AnyObject, Sendable {
  /// Enrols from an invitation. Its invite token is used for the bootstrap catalogue fetch only.
  func enrol(_ invitation: Invitation) async -> EnrolmentResult
  /// One step of time; the endpoint chosen after it.
  func step(now: Int) async -> DiscoveredEndpoint?
  /// Records a session the user obtained by signing in at an endpoint; the endpoint chosen after it.
  func recordSession(endpoint: String, sid: String, expires: Int) async -> DiscoveredEndpoint?
  /// The Deployment a previous run enrolled in, if any.
  func enrolledDeployment() async -> String?
  /// Whether a probe found a session of the Deployment revoked and `clearRevocationSeen` has not been called since. It
  /// survives a restart.
  func revocationSeen() async -> Bool
  /// The revocation has been acted on.
  func clearRevocationSeen() async
  /// Signs out of every endpoint it can reach, keeps the revocations of the others and forgets the enrolment.
  func leave() async
}

/// The pins of the catalogue's `pinned_spki` endpoints, by origin, read by the transport's TLS check from any thread.
final class DiscoveryPinTable: @unchecked Sendable {
  private let lock = NSLock()
  private var table: [String: [String]] = [:]

  func pins(for origin: String) -> [String] {
    lock.lock(); defer { lock.unlock() }
    return table[origin] ?? []
  }

  func replace(with table: [String: [String]]) {
    lock.lock(); defer { lock.unlock() }
    self.table = table
  }
}

extension LeftRevocationQueue {
  /// The app's own: the revocations still to send for Deployments that were left, in a Keychain item beside the discovery store's.
  static let app = LeftRevocationQueue(secrets: KeychainDiscoverySecretItem(service: "io.github.hoejriis.mecon.left-revocations")) {
    URLSessionEndpointTransport(pinsFor: $0)
  }
}

/// The app's runner: the discovery store saved to Application Support and the Keychain after every input, and the HTTPS
/// transport pinning each `pinned_spki` endpoint to the keys its catalogue lists.
final class AppDiscoveryDriver: DeploymentDiscoveryDriving {
  private let runner: EndpointDiscoveryRunner
  private let pins: DiscoveryPinTable
  private let leftRevocations: LeftRevocationQueue

  init(now: Int, leftRevocations: LeftRevocationQueue = .app) throws {
    self.leftRevocations = leftRevocations
    let archive = try DiscoveryStoreArchive(
      file: FileDiscoveryBlobStorage(url: FileDiscoveryBlobStorage.defaultURL()),
      secrets: KeychainDiscoverySecretItem(service: "io.github.hoejriis.mecon.endpoint-discovery")
    )
    // A damaged or unreadable store starts not enrolled; the load never crashes.
    let store = (try? archive.load().store) ?? DiscoveryStore()
    let pins = DiscoveryPinTable()
    self.pins = pins
    runner = EndpointDiscoveryRunner(
      user: "app",
      transport: URLSessionEndpointTransport(pinsFor: { pins.pins(for: $0) }),
      verifier: Ed25519DiscoveryVerifier(), store: store, archive: archive, now: now
    )
  }

  func enrol(_ invitation: Invitation) async -> EnrolmentResult {
    let result = await runner.enrol(invitation)
    await refreshPins()
    return result
  }

  func step(now: Int) async -> DiscoveredEndpoint? {
    let chosen = await runner.step(now: now)
    await refreshPins()
    return chosen
  }

  func recordSession(endpoint: String, sid: String, expires: Int) async -> DiscoveredEndpoint? {
    await runner.recordSession(endpoint: endpoint, sid: sid, expires: expires)
  }

  func enrolledDeployment() async -> String? {
    let state = await runner.state()
    pins.replace(with: state.pinsByOrigin)
    return state.isEnrolled ? state.deploymentId : nil
  }

  func revocationSeen() async -> Bool {
    await runner.state().revocationSeen
  }

  func clearRevocationSeen() async {
    await runner.clearRevocationSeen()
  }

  func leave() async {
    let result = await runner.leave(keepingRevocationsIn: leftRevocations)
    if !result.pending.isEmpty { MeconLog.backend.warning("join left with sign-outs still to send") }
  }

  private func refreshPins() async {
    await pins.replace(with: runner.state().pinsByOrigin)
  }
}

/// Joining a MECON Deployment from an invitation (a scanned QR code, a pasted link or a universal link on
/// `https://mecon.cloud/join`), and then following the endpoint discovery chooses.
///
/// The invitation is parsed by the package's `InvitationParser`, exactly as endpoint-discovery v1 defines it. On success the
/// discovery runner enrols (fetching and verifying the signed catalogue from the bootstrap origin), and a loop steps it once a
/// second and hands its choice to `MeconBackendModel.followDiscovery`. A sign-in the user makes at the chosen endpoint is recorded
/// in the runner, so the session is the discovery client's to keep and move.
///
/// The invite token is passed to the runner for the bootstrap fetch and is not kept here, logged or shown.
@Observable
@MainActor
final class DeploymentJoin {
  static let shared: DeploymentJoin = {
    let join = DeploymentJoin(model: .shared, leftRevocations: .app)
    #if DEBUG && targetEnvironment(simulator)
      // The screenshot Backend is in-process. A Deployment this simulator joined before would
      // start real endpoint discovery over HTTPS, so screenshot mode never resumes one.
      if ProcessInfo.processInfo.isScreenshotMode { join.resumesEnrolment = false }
    #endif
    return join
  }()

  /// The universal-link domain and path of an invitation.
  nonisolated static let linkHost = "mecon.cloud"
  nonisolated static let linkPath = "/join"

  enum Phase: Equatable {
    case idle
    case joining
    /// Enrolled; the loop follows the chosen endpoint.
    case joined(deploymentID: String)
  }

  private(set) var phase: Phase = .idle
  /// A refusal or failure, localised; nil after a success.
  private(set) var errorText: String?

  let model: MeconBackendModel
  private let makeDriver: @MainActor () throws -> any DeploymentDiscoveryDriving
  private var driver: (any DeploymentDiscoveryDriving)?
  private var loop: Task<Void, Never>?
  private var resumed = false
  /// The revocations of Deployments left earlier; nil where nothing is to be sent (a join over a test's model).
  private let leftRevocations: LeftRevocationQueue?
  /// Whether `resumeIfEnrolled` follows a Deployment joined in an earlier run, and the revocations of one left earlier are sent.
  /// Off only for the screenshot Backend, which must not reach the network.
  var resumesEnrolment = true
  /// How often the runner is stepped.
  var stepInterval: Duration = .seconds(1)
  /// The runner's clock: whole seconds.
  var now: @MainActor () -> Int = { Int(Date().timeIntervalSince1970) }

  init(model: MeconBackendModel, leftRevocations: LeftRevocationQueue? = nil,
       makeDriver: (@MainActor () throws -> any DeploymentDiscoveryDriving)? = nil) {
    self.model = model
    self.leftRevocations = leftRevocations
    let clock: @MainActor () -> Int = { Int(Date().timeIntervalSince1970) }
    self.makeDriver = makeDriver ?? { try AppDiscoveryDriver(now: clock()) }
    if leftRevocations != nil {
      model.networkReturned = { [weak self] in await self?.retryLeftRevocations() }
    }
  }

  /// Whether a URL is an invitation on the app's universal-link domain (`https://mecon.cloud/join#…`).
  nonisolated static func isInvitationLink(_ url: URL) -> Bool {
    url.scheme?.lowercased() == "https" && url.host?.lowercased() == linkHost
      && (url.path == linkPath || url.path == linkPath + "/")
  }

  /// Joins from the text of an invitation: a scanned QR code, a pasted link or a universal link. A refusal sets `errorText` and
  /// changes nothing else.
  @discardableResult
  func join(text: String) async -> Bool {
    switch InvitationParser.parse(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
    case let .failure(why):
      MeconLog.backend.warning("join refused: invitation \(why.rawValue)")
      errorText = Self.message(for: why)
      return false
    case let .success(parsed):
      return await join(parsed)
    }
  }

  func join(_ parsed: ParsedInvitation) async -> Bool {
    guard phase != .joining else { return false }
    // Joining another Deployment would sign out of this one: that is the user's own step.
    if case .joined = phase {
      errorText = L10n.Settings.MeconBackend.Join.alreadyJoined
      return false
    }
    errorText = nil
    phase = .joining
    stopLoop()
    let driver: any DeploymentDiscoveryDriving
    do {
      driver = try self.driver ?? makeDriver()
    } catch {
      phase = .idle
      MeconLog.backend.error("join failed: discovery store \(MeconLog.describe(error))")
      errorText = L10n.Settings.MeconBackend.Join.Failed.storage
      return false
    }
    self.driver = driver
    MeconLog.backend.info("join started deployment=\(MeconLog.id(parsed.deploymentId))")
    let started = ContinuousClock.now
    let result = await driver.enrol(parsed.invitation)
    MeconLog.backend.info("join \(result.accepted ? "enrolled" : "failed") deployment=\(MeconLog.id(parsed.deploymentId)) "
      + "reason=\(MeconLog.id(result.reason)) duration_ms=\(MeconLog.milliseconds(since: started))")
    guard result.accepted else {
      phase = .idle
      errorText = Self.message(forEnrolmentFailure: result.reason)
      return false
    }
    phase = .joined(deploymentID: parsed.deploymentId)
    await model.followDiscovery(deploymentID: parsed.deploymentId, endpoint: nil)
    startLoop(driver)
    return true
  }

  /// Resumes a Deployment enrolled in an earlier run, once per launch.
  func resumeIfEnrolled() async {
    guard resumesEnrolment, !resumed, phase == .idle else { return }
    resumed = true
    Task { await retryLeftRevocations() }
    guard let driver = try? driver ?? makeDriver(), let deployment = await driver.enrolledDeployment() else { return }
    self.driver = driver
    MeconLog.backend.info("join resumed deployment=\(MeconLog.id(deployment))")
    phase = .joined(deploymentID: deployment)
    await model.followDiscovery(deploymentID: deployment, endpoint: nil)
    startLoop(driver)
  }

  /// Sends what is left of the sign-outs of Deployments left earlier. Called at triggers the app has anyway: the launch, the network
  /// returning and the return to the foreground.
  func retryLeftRevocations() async {
    guard resumesEnrolment, let leftRevocations else { return }
    let delivered = await leftRevocations.retry()
    if delivered > 0 { MeconLog.backend.info("sign-outs of a Deployment left earlier delivered") }
  }

  /// Leaves the Deployment: signs out of its endpoints, forgets the enrolment and returns to the single-endpoint account.
  func leave() async {
    MeconLog.backend.info("join left")
    stopLoop()
    if case let .joined(deployment) = phase { model.forgetOfflineCache(deploymentID: deployment) }
    // Removed before the driver signs the Deployment's sessions out.
    await model.nativePush.deregister()
    if let driver { await driver.leave() }
    driver = nil
    phase = .idle
    errorText = nil
    await model.leaveDiscovery()
  }

  /// One step: the runner's choice, followed by the model.
  func step() async {
    guard let driver, case let .joined(deployment) = phase else { return }
    let chosen = await driver.step(now: now())
    // Before the choice is followed: a probe drops the revoked session, so the account of the endpoint chosen next has none
    // and would only read signed out. Not recorded: asked again at the next step.
    if await driver.revocationSeen(), await model.discoveredSessionRevoked(deploymentID: deployment, next: chosen) {
      await driver.clearRevocationSeen()
    }
    await model.followDiscovery(deploymentID: deployment, endpoint: chosen)
  }

  private func startLoop(_ driver: any DeploymentDiscoveryDriving) {
    model.discoverySessionRecorder = { [weak self] endpoint, sid, expires in
      guard let self, self.driver === driver else { return nil }
      return await driver.recordSession(endpoint: endpoint, sid: sid, expires: expires)
    }
    loop = Task { [weak self] in
      while !Task.isCancelled {
        await self?.step()
        guard let interval = self?.stepInterval else { return }
        try? await Task.sleep(for: interval)
      }
    }
  }

  private func stopLoop() {
    loop?.cancel()
    loop = nil
    model.discoverySessionRecorder = nil
  }

  // MARK: Messages

  static func message(for refusal: InvitationRefusal) -> String {
    switch refusal {
    case .notHttps: L10n.Settings.MeconBackend.Join.Refusal.notHttps
    case .missingField: L10n.Settings.MeconBackend.Join.Refusal.missingField
    case .badField: L10n.Settings.MeconBackend.Join.Refusal.badField
    case .repeatedField: L10n.Settings.MeconBackend.Join.Refusal.repeatedField
    case .unsupportedVersion: L10n.Settings.MeconBackend.Join.Refusal.unsupportedVersion
    case .tooLong: L10n.Settings.MeconBackend.Join.Refusal.tooLong
    case .badOrigin: L10n.Settings.MeconBackend.Join.Refusal.badOrigin
    }
  }

  static func message(forEnrolmentFailure reason: String?) -> String {
    switch reason {
    case "unreachable", "malformed", nil: L10n.Settings.MeconBackend.Join.Failed.unreachable
    default: L10n.Settings.MeconBackend.Join.Failed.unverified(reason ?? "")
    }
  }
}
