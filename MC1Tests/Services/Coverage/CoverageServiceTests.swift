import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

@Suite("Coverage service")
@MainActor
struct CoverageServiceTests {
  private struct SetupFailure: Error {}

  private func defaults() -> UserDefaults {
    let name = "coverage-service-tests-\(UUID().uuidString)"
    let store = UserDefaults(suiteName: name)!
    store.removePersistentDomain(forName: name)
    return store
  }

  /// A hub whose controller can never be made, as when the Keychain or the outbox file is unusable.
  private func failingHub() -> CoverageUploadHub {
    CoverageUploadHub { throw SetupFailure() }
  }

  private func service(
    defaults: UserDefaults, consent: InMemoryCoverageConsentStore = InMemoryCoverageConsentStore()
  ) -> CoverageService {
    CoverageService(
      locationService: LocationService(isInert: true), defaults: defaults, consentStore: consent, hub: failingHub()
    )
  }

  @Test
  func `a new install is off with no consent`() {
    let service = service(defaults: defaults())
    #expect(service.mode == .off)
    #expect(!service.consent)
  }

  @Test
  func `passive without its stored consent starts off`() {
    let store = defaults()
    CoverageMode.passive.save(to: store)
    let service = service(defaults: store)
    #expect(service.mode == .off)
    #expect(CoverageMode.load(from: store) == .off)
  }

  @Test
  func `passive with its stored consent resumes`() {
    let store = defaults()
    CoverageMode.passive.save(to: store)
    let service = service(defaults: store, consent: InMemoryCoverageConsentStore(granted: true))
    #expect(service.mode == .passive)
    #expect(service.consent)
  }

  private func grantedActive(_ store: UserDefaults) {
    CoverageModeConsent(defaults: store).set(.active, granted: true)
    CoverageMode.active.save(to: store)
  }

  @Test
  func `active with its own stored consent resumes`() {
    let store = defaults()
    grantedActive(store)
    let service = service(defaults: store, consent: InMemoryCoverageConsentStore(granted: true))
    #expect(service.mode == .active)
    #expect(service.consent)
  }

  @Test
  func `active without its own consent starts off even when passive was agreed`() {
    let store = defaults()
    CoverageModeConsent(defaults: store).set(.passive, granted: true)
    CoverageMode.active.save(to: store)
    let service = service(defaults: store, consent: InMemoryCoverageConsentStore(granted: true))
    #expect(service.mode == .off)
    #expect(!service.hasConsent(for: .active))
    #expect(service.hasConsent(for: .passive))
  }

  @Test
  func `passive without its own consent starts off even when active was agreed`() {
    let store = defaults()
    let modes = CoverageModeConsent(defaults: store)
    modes.set(.active, granted: true)
    modes.set(.passive, granted: false)
    CoverageMode.passive.save(to: store)
    let service = service(defaults: store, consent: InMemoryCoverageConsentStore(granted: true))
    #expect(service.mode == .off)
    #expect(service.hasConsent(for: .active))
    #expect(!service.hasConsent(for: .passive))
  }

  @Test
  func `a stored mode consent without the upload consent starts off`() {
    let store = defaults()
    grantedActive(store)
    let service = service(defaults: store)
    #expect(service.mode == .off)
    #expect(!service.hasConsent(for: .active))
  }

  @Test
  func `the old single consent counts as passive consent only`() {
    let store = defaults()
    CoverageMode.passive.save(to: store)
    let service = service(defaults: store, consent: InMemoryCoverageConsentStore(granted: true))
    #expect(service.mode == .passive)
    #expect(service.hasConsent(for: .passive))
    #expect(!service.hasConsent(for: .active))
  }

  @Test
  func `switching to a mode without its own consent changes nothing`() async {
    let store = defaults()
    CoverageMode.passive.save(to: store)
    let service = service(defaults: store, consent: InMemoryCoverageConsentStore(granted: true))
    await service.switchMode(to: .active)
    #expect(service.mode == .passive)
    #expect(CoverageMode.load(from: store) == .passive)
  }

  @Test
  func `switching to a consented mode keeps both consents`() async {
    let store = defaults()
    CoverageMode.passive.save(to: store)
    let modes = CoverageModeConsent(defaults: store)
    modes.set(.passive, granted: true)
    modes.set(.active, granted: true)
    let service = service(defaults: store, consent: InMemoryCoverageConsentStore(granted: true))
    await service.switchMode(to: .active)
    #expect(service.mode == .active)
    #expect(CoverageMode.load(from: store) == .active)
    #expect(modes.isGranted(.passive))
    #expect(modes.isGranted(.active))
  }

  @Test
  func `turning active on fails closed when the outbox cannot be opened`() async {
    let store = defaults()
    let service = service(defaults: store)
    await service.grantActive()
    #expect(service.setupFailed)
    #expect(service.mode == .off)
    #expect(!service.consent)
    #expect(!CoverageModeConsent(defaults: store).isGranted(.active))
  }

  @Test
  func `withdrawing clears every mode's consent`() async {
    let store = defaults()
    grantedActive(store)
    CoverageModeConsent(defaults: store).set(.passive, granted: true)
    let consent = InMemoryCoverageConsentStore(granted: true)
    let service = service(defaults: store, consent: consent)
    #expect(service.mode == .active)
    await service.turnOff()
    let modes = CoverageModeConsent(defaults: store)
    #expect(!modes.isGranted(.active))
    #expect(!modes.isGranted(.passive))
    #expect(!consent.load())
    #expect(service.mode == .off)
    #expect(!service.hasConsent(for: .active))
  }

  @Test
  func `turning passive on fails closed when the outbox cannot be opened`() async {
    let store = defaults()
    let service = service(defaults: store)
    await service.grantPassive()
    #expect(service.setupFailed)
    #expect(service.mode == .off)
    #expect(!service.consent)
    #expect(CoverageMode.load(from: store) == .off)
  }

  @Test
  func `switching off records the withdrawal even when the purge fails`() async {
    let store = defaults()
    CoverageMode.passive.save(to: store)
    let consent = InMemoryCoverageConsentStore(granted: true)
    let service = service(defaults: store, consent: consent)
    #expect(service.mode == .passive)

    await service.turnOff()
    #expect(service.mode == .off)
    #expect(!service.consent)
    #expect(!consent.load())
    #expect(CoverageMode.load(from: store) == .off)
    #expect(service.purgeFailed)
  }

  // MARK: Upload credential

  private func boundCoordinator(_ api: FakeCoverageSourceAPI) async -> CoverageCredentialCoordinator {
    let shelf = InMemoryCoverageCredentialShelf()
    let coordinator = CoverageCredentialCoordinator(defaults: defaults()) { InMemoryCoverageCredentialStore(scope: $0, shelf: shelf) }
    await coordinator.accountSignedIn(scope: .host("backend.example", userID: "user-a"), api: api, offered: true)
    return coordinator
  }

  @Test
  func `turning coverage on issues the credential and records consent on the Backend first`() async {
    let api = FakeCoverageSourceAPI()
    let coordinator = await boundCoordinator(api)
    let service = CoverageService(
      locationService: LocationService(isInert: true), defaults: defaults(), consentStore: InMemoryCoverageConsentStore(),
      hub: failingHub(), credentials: coordinator
    )
    await service.grantPassive()
    #expect(api.calls.count == 2)
    #expect(coordinator.status == .held)
  }

  @Test
  func `a failed credential step stops turning coverage on and shows`() async {
    let api = FakeCoverageSourceAPI()
    api.failCreate = true
    let coordinator = await boundCoordinator(api)
    let store = defaults()
    let service = CoverageService(
      locationService: LocationService(isInert: true), defaults: store, consentStore: InMemoryCoverageConsentStore(),
      hub: failingHub(), credentials: coordinator
    )
    await service.grantPassive()
    #expect(service.mode == .off)
    #expect(!service.consent)
    #expect(!service.setupFailed)
    #expect(coordinator.failure == .issue)
    #expect(api.calls.count == 1)
  }

  @Test
  func `signed out, turning coverage on makes no request and proceeds as before`() async {
    let service = service(defaults: defaults())
    await service.grantPassive()
    // The failing hub is what stops it here: the credential step did not.
    #expect(service.setupFailed)
    #expect(service.credentials.failure == nil)
  }

  @Test
  func `turning coverage off withdraws consent, revokes the credential and purges`() async {
    let api = FakeCoverageSourceAPI()
    let coordinator = await boundCoordinator(api)
    _ = await coordinator.enable()
    let store = defaults()
    CoverageMode.passive.save(to: store)
    let service = CoverageService(
      locationService: LocationService(isInert: true), defaults: store, consentStore: InMemoryCoverageConsentStore(granted: true),
      hub: failingHub(), credentials: coordinator
    )
    await service.turnOff()
    let tail = Array(api.calls.suffix(2))
    #expect(tail.count == 2)
    if case .withdraw = tail[0], case .revoke = tail[1] {} else { Issue.record("expected withdraw then revoke: \(tail)") }
    #expect(coordinator.status == .none)
    #expect(!service.consent)
  }
}
