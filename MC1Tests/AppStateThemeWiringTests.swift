import Foundation
@testable import MC1
@testable import MC1Services
import Testing

@MainActor
@Suite("AppState theme wiring", .serialized)
struct AppStateThemeWiringTests {
  private let preferences = IsolatedUserDefaults()

  private var defaults: UserDefaults {
    preferences.defaults
  }

  @Test
  func `AppState exposes a themeService using the MeshContinuum theme on a fresh install`() {
    let appState = AppState(defaults: defaults)
    defer { appState.shutdown() }
    #expect(appState.themeService.current.id == Theme.meshContinuum.id)
  }

  @Test
  func `AppState ignores a previously stored other theme id`() {
    defaults.set("ember", forKey: PersistenceKeys.selectedThemeID)
    let appState = AppState(defaults: defaults)
    defer { appState.shutdown() }
    #expect(appState.themeService.current.id == Theme.meshContinuum.id)
    #expect(defaults.object(forKey: PersistenceKeys.selectedThemeID) == nil, "the stale id is removed at launch")
  }

  @Test
  func `notifyDataRestored keeps MeshContinuum when a restore brings back another theme id`() async {
    let appState = AppState(defaults: defaults)
    defer { appState.shutdown() }

    defaults.set("ember", forKey: PersistenceKeys.selectedThemeID)
    await appState.notifyDataRestored().value
    #expect(appState.themeService.current.id == Theme.meshContinuum.id)
    #expect(defaults.object(forKey: PersistenceKeys.selectedThemeID) == nil, "the restored id is removed")
  }
}
