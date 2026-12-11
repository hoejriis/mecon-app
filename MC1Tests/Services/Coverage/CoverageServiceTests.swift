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

  @Test
  func `active never persists as a working mode`() {
    let store = defaults()
    CoverageMode.active.save(to: store)
    let service = service(defaults: store, consent: InMemoryCoverageConsentStore(granted: true))
    #expect(service.mode == .off)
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
}
