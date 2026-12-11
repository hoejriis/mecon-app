import CoreLocation
import Foundation
import MC1Services
import MECONReaderAPI
import Observation

/// The app's coverage contribution: the mode and its consent, the phone's recent location fixes, the outbox
/// and what the coverage page shows. Only Passive mode exists; nothing is uploaded until a credential can be issued.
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
  /// The outbox could not be opened or its key stored, so consent was not recorded.
  private(set) var setupFailed = false
  /// Consent is off but the outbox could not be purged.
  private(set) var purgeFailed = false
  private(set) var locationAuthorized = false

  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let consentStore: any CoverageConsentStore
  @ObservationIgnored private let locationService: LocationService
  @ObservationIgnored private let gate: CoverageGate
  @ObservationIgnored private let fixes = CoverageFixStore()
  @ObservationIgnored private let ledger = CoverageIntakeLedger()
  @ObservationIgnored private let hub: CoverageUploadHub
  @ObservationIgnored private var flushTask: Task<Void, Never>?

  /// How long after the first queued observation a flush is attempted.
  static let flushDelay: Duration = .seconds(5)

  init(
    locationService: LocationService, defaults: UserDefaults = .standard,
    consentStore: (any CoverageConsentStore)? = nil, hub: CoverageUploadHub? = nil
  ) {
    let consentStore = consentStore ?? UserDefaultsCoverageConsentStore(defaults: defaults)
    self.defaults = defaults
    self.consentStore = consentStore
    self.locationService = locationService
    self.hub = hub ?? CoverageUploadHub.live(defaults: defaults, consentStore: consentStore)
    let storedConsent = consentStore.load()
    // Passive without its consent is Off; Active is not available, so it never persists as a working mode.
    var startMode = CoverageMode.load(from: defaults)
    if startMode != .passive || !storedConsent { startMode = .off }
    startMode.save(to: defaults)
    mode = startMode
    consent = storedConsent
    gate = CoverageGate(mode: startMode, consent: storedConsent)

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

  /// Records the user's consent to Passive mode and starts using the phone's location. Call only after the user accepted.
  func grantPassive() async {
    do {
      try await hub.grantConsent()
    } catch {
      setupFailed = true
      return
    }
    setupFailed = false
    mode = .passive
    mode.save(to: defaults)
    consent = true
    gate.update(mode: .passive, consent: true, locationAuthorized: locationService.isAuthorized)
    locationService.startContinuousUpdates()
    await refresh()
  }

  /// Switches coverage off: consent is withdrawn first, then the outbox and its key are purged.
  func turnOff() async {
    guard mode != .off || consentStore.load() else { return }
    mode = .off
    mode.save(to: defaults)
    consent = false
    gate.update(mode: .off, consent: false)
    consentStore.save(false)
    flushTask?.cancel()
    flushTask = nil
    locationService.stopContinuousUpdates()
    fixes.removeAll()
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
    consent = consentStore.load()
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

  private func ingest(_ locations: [CLLocation]) {
    for location in locations where location.horizontalAccuracy >= 0 {
      fixes.add(CoverageFix(
        lat: location.coordinate.latitude, lon: location.coordinate.longitude,
        horizontalAccuracyM: location.horizontalAccuracy,
        takenAtMs: Int64((location.timestamp.timeIntervalSince1970 * 1000).rounded())
      ))
    }
    syncLocationAuthorization()
  }

  private func syncLocationAuthorization() {
    locationAuthorized = locationService.isAuthorized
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
