import CoreLocation
import Foundation
import MC1Services
import MECONReaderAPI
import MeshCore
import Observation

/// The app's coverage contribution: the mode and its consent, the phone's recent location fixes, the outbox
/// and what the coverage page shows. Passive and Active modes exist, each with its own consent; nothing is uploaded without the signed-in account's upload credential.
@Observable
@MainActor
final class CoverageService {
  private(set) var mode: CoverageMode
  private(set) var consent: Bool
  /// Observations waiting in the outbox.
  private(set) var queued = 0
  /// Receptions the coverage side did not turn into observations, by reason.
  private(set) var skipCounts = CoverageRxSkipCounts()
  /// Observations the outbox refused or could not store.
  private(set) var failedCount = 0
  /// The last upload attempt made no request because no credential is available.
  private(set) var noCredential = false
  /// The Active test: its dependencies are wired by `configureActiveTest`.
  let activeTest = CoverageActiveTest()
  /// The outbox could not be opened or its key stored, so consent was not recorded.
  private(set) var setupFailed = false
  /// Consent is off but the outbox could not be purged.
  private(set) var purgeFailed = false
  private(set) var locationAuthorized = false
  /// Location is denied or restricted in the system Settings (not merely not yet asked).
  private(set) var locationDenied = false

  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let consentStore: any CoverageConsentStore
  @ObservationIgnored private let modeConsent: CoverageModeConsent
  @ObservationIgnored private let locationService: LocationService
  @ObservationIgnored private let gate: CoverageGate
  @ObservationIgnored private let fixes = CoverageFixStore()
  @ObservationIgnored private let ledger = CoverageIntakeLedger()
  @ObservationIgnored private let hub: CoverageUploadHub
  /// The signed-in account's upload credential: issued when coverage is turned on, revoked when it is turned off.
  let credentials: CoverageCredentialCoordinator
  @ObservationIgnored private var flushTask: Task<Void, Never>?

  /// How long after the first queued observation a flush is attempted.
  static let flushDelay: Duration = .seconds(5)
  /// A history fix is used for a test when it is at most this old.
  static let freshFixMs: Int64 = 5000
  /// How many half-second waits for a fix before the one-shot request.
  static let fixPolls = 16

  init(
    locationService: LocationService, defaults: UserDefaults = .standard,
    consentStore: (any CoverageConsentStore)? = nil, hub: CoverageUploadHub? = nil,
    credentials: CoverageCredentialCoordinator? = nil
  ) {
    let credentials = credentials ?? CoverageCredentialCoordinator(defaults: defaults)
    self.credentials = credentials
    let consentStore = consentStore ?? UserDefaultsCoverageConsentStore(defaults: defaults)
    self.defaults = defaults
    self.consentStore = consentStore
    self.locationService = locationService
    self.hub = hub ?? CoverageUploadHub.live(
      defaults: defaults, consentStore: consentStore, credentials: credentials.provider
    )
    let storedConsent = consentStore.load()
    let modeConsent = CoverageModeConsent(defaults: defaults)
    self.modeConsent = modeConsent
    var startMode = CoverageMode.load(from: defaults)
    modeConsent.migrateLegacyPassive(storedMode: startMode, uploadConsent: storedConsent)
    // A mode without its own consent, or any mode without the upload consent, is Off.
    if !storedConsent || !modeConsent.isGranted(startMode) { startMode = .off }
    startMode.save(to: defaults)
    mode = startMode
    let startConsent = startMode != .off
    consent = startConsent
    gate = CoverageGate(mode: startMode, consent: startConsent)

    locationService.onLocationUpdates = { [weak self] locations in
      self?.ingest(locations)
    }
    locationService.onAuthorizationChange = { [weak self] _ in
      self?.syncLocationAuthorization()
    }
    if startMode == .passive {
      locationService.startContinuousUpdates()
      syncLocationAuthorization()
    }
  }

  // MARK: Reception sink

  /// What `ConnectionManager` wraps around its reception store: the store keeps receiving every batch unchanged.
  func sinkWrapper() -> @Sendable (FileReceptionStore) -> any ReceptionSink {
    let gate = gate
    let fixes = fixes
    let ledger = ledger
    let hub = hub
    return { [weak self] store in
      CoverageTeeSink(
        forward: store, isActive: { gate.isPassiveActive }, fixes: fixes, ledger: ledger,
        enqueue: { try await hub.record($0) },
        didQueue: { Task { @MainActor in self?.scheduleFlush() } }
      )
    }
  }

  // MARK: Actions

  /// Whether the user already agreed to `mode`'s own consent (and the outbox is set up), so choosing it needs no sheet.
  func hasConsent(for mode: CoverageMode) -> Bool {
    mode != .off && modeConsent.isGranted(mode) && consentStore.load()
  }

  /// Records the user's consent to Passive mode and starts using the phone's location. Call only after the user accepted.
  func grantPassive() async {
    await grant(.passive)
  }

  /// Records the user's consent to Active mode. Call only after the user accepted. Active follows the phone's position
  /// only while a test runs, so continuous updates stop.
  func grantActive() async {
    await grant(.active)
  }

  /// Switches to a mode whose own consent is already stored; without it nothing changes.
  func switchMode(to newMode: CoverageMode) async {
    guard newMode != .off, hasConsent(for: newMode) else { return }
    apply(newMode)
    await refresh()
  }

  /// Asks the Backend for the upload credential again, after a failed step or a sign-in that left none.
  func retryCredential() async {
    _ = await credentials.enable()
    await refresh()
  }

  private func grant(_ newMode: CoverageMode) async {
    // The credential comes first: issued and kept, then consent recorded on the Backend. A failure stops here and shows.
    if await credentials.enable() == .failed { return }
    do {
      try await hub.grantConsent()
    } catch {
      setupFailed = true
      return
    }
    setupFailed = false
    modeConsent.set(newMode, granted: true)
    apply(newMode)
    await refresh()
  }

  private func apply(_ newMode: CoverageMode) {
    mode = newMode
    mode.save(to: defaults)
    consent = true
    gate.update(mode: newMode, consent: true, locationAuthorized: locationService.isAuthorized)
    // Asks for permission now (a no-op once decided), so neither mode waits on a prompt later.
    locationService.requestPermissionIfNeeded()
    if newMode == .passive {
      locationService.startContinuousUpdates()
    } else {
      locationService.stopContinuousUpdates()
    }
  }

  /// A mode restored at launch was never applied in this run, so nothing has asked for location yet.
  /// Asks once when the screen opens with a mode on and access not yet decided (a no-op otherwise).
  func requestLocationIfModeOn() {
    guard mode != .off else { return }
    locationService.requestPermissionIfNeeded()
  }

  /// Wires the Active test to the connected radio. `session` is read at each test.
  func configureActiveTest(session: @escaping @MainActor () -> MeshCoreSession?) {
    activeTest.dependencies = CoverageActiveTest.Dependencies(
      hasConsent: { [weak self] in self.map { $0.mode == .active && $0.consent } ?? false },
      hasCompanion: { session() != nil },
      locationAuthorized: { [weak self] in self?.locationAuthorized ?? false },
      locationNeedsRequest: { [weak self] in
        guard let locationService = self?.locationService else { return false }
        return !locationService.isAuthorized && !locationService.isLocationDenied
      },
      requestLocation: { [weak self] in self?.locationService.requestPermissionIfNeeded() },
      fix: { [weak self] in await self?.freshFix() },
      discover: {
        guard let session = session() else { throw CancellationError() }
        return try await CoverageSessionDiscovery.run(session: session, window: NodeDiscoveryViewModel.scanSeconds)
      },
      enqueue: { [weak self] items in await self?.enqueueTestItems(items) ?? 0 }
    )
  }

  /// Switches coverage off: consent is withdrawn first, then the outbox and its key are purged.
  func turnOff() async {
    guard mode != .off || consentStore.load() else { return }
    mode = .off
    mode.save(to: defaults)
    consent = false
    gate.update(mode: .off, consent: false)
    modeConsent.clearAll()
    consentStore.save(false)
    flushTask?.cancel()
    flushTask = nil
    locationService.stopContinuousUpdates()
    fixes.removeAll()
    await credentials.disable()
    do {
      try await hub.withdrawConsent()
      purgeFailed = false
    } catch {
      purgeFailed = true
    }
    await ledger.reset()
    await refresh()
  }

  /// Reads what the page shows.
  func refresh() async {
    consent = mode != .off && modeConsent.isGranted(mode) && consentStore.load()
    syncLocationAuthorization()
    let counts = await ledger.counts
    skipCounts = counts.skips
    failedCount = counts.failed
    guard consent else {
      queued = 0
      noCredential = false
      return
    }
    await hub.updateEndpoints(CoverageUploadHub.backendEndpoints(defaults: defaults))
    guard let status = await hub.status() else { return }
    queued = status.queued
    noCredential = status.noCredential
    if status.queued > 0, status.lastResult == nil { scheduleFlush() }
  }

  // MARK: Private

  /// A usable phone fix from the last few seconds. While Active is on, location runs only for the test, so when the
  /// history has none the phone's updates are started and awaited briefly, then a one-shot request is tried.
  private func freshFix() async -> CoverageFix? {
    if let recent = recentFix() { return recent }
    locationService.startContinuousUpdates()
    defer { if mode == .active { locationService.stopContinuousUpdates() } }
    for _ in 0..<Self.fixPolls {
      try? await Task.sleep(for: .milliseconds(500))
      if let recent = recentFix() { return recent }
    }
    guard let location = try? await locationService.requestCurrentLocation(), location.horizontalAccuracy >= 0 else { return nil }
    let fix = Self.fix(from: location)
    fixes.add(fix)
    return fix
  }

  private func recentFix() -> CoverageFix? {
    let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
    guard let fix = fixes.closestFix(to: nowMs), abs(fix.takenAtMs - nowMs) <= Self.freshFixMs,
          fix.horizontalAccuracyM <= CoverageRxBuilder.maxFixAccuracyM else { return nil }
    return fix
  }

  private func enqueueTestItems(_ items: [CoverageObservation]) async -> Int {
    var queued = 0
    for item in items {
      if case .queued = await (try? hub.record(item)) { queued += 1 }
    }
    if queued > 0 { scheduleFlush() }
    await refresh()
    return queued
  }

  private static func fix(from location: CLLocation) -> CoverageFix {
    CoverageFix(
      lat: location.coordinate.latitude, lon: location.coordinate.longitude,
      horizontalAccuracyM: location.horizontalAccuracy,
      takenAtMs: Int64((location.timestamp.timeIntervalSince1970 * 1000).rounded())
    )
  }

  private func ingest(_ locations: [CLLocation]) {
    for location in locations where location.horizontalAccuracy >= 0 {
      fixes.add(Self.fix(from: location))
    }
    syncLocationAuthorization()
  }

  private func syncLocationAuthorization() {
    locationAuthorized = locationService.isAuthorized
    locationDenied = locationService.isLocationDenied
    gate.update(locationAuthorized: locationAuthorized)
  }

  private func scheduleFlush() {
    guard flushTask == nil, consentStore.load() else { return }
    flushTask = Task { [hub] in
      try? await Task.sleep(for: Self.flushDelay)
      guard !Task.isCancelled else { return }
      await hub.flushNow()
      flushTask = nil
      await refresh()
    }
  }
}
