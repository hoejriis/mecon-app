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
  func `AppState exposes a themeService defaulting to the MeshContinuum theme on a fresh install`() {
    let appState = AppState(defaults: defaults)
    defer { appState.shutdown() }
    #expect(appState.themeService.current.id == Theme.meshContinuum.id)
  }

  @Test
  func `notifyDataRestored adopts a restored theme`() async {
    let appState = AppState(defaults: defaults)
    defer { appState.shutdown() }
    #expect(appState.themeService.current.id == Theme.meshContinuum.id)

    defaults.set(Theme.ember.id, forKey: PersistenceKeys.selectedThemeID)
    await appState.notifyDataRestored().value
    #expect(appState.themeService.current.id == Theme.ember.id)
  }

  @Test
  func `separate AppState preferences keep restored themes isolated`() async {
    let otherPreferences = IsolatedUserDefaults()
    defaults.set(Theme.ember.id, forKey: PersistenceKeys.selectedThemeID)
    otherPreferences.defaults.set(Theme.marine.id, forKey: PersistenceKeys.selectedThemeID)
    let appState = AppState(defaults: defaults)
    let otherAppState = AppState(defaults: otherPreferences.defaults)
    defer {
      appState.shutdown()
      otherAppState.shutdown()
    }

    #expect(appState.themeService.current.id == Theme.ember.id)
    #expect(otherAppState.themeService.current.id == Theme.marine.id)
    defaults.set(Theme.fern.id, forKey: PersistenceKeys.selectedThemeID)
    await appState.notifyDataRestored().value
    #expect(appState.themeService.current.id == Theme.fern.id)
    #expect(otherAppState.themeService.current.id == Theme.marine.id)
    #expect(otherPreferences.defaults.string(forKey: PersistenceKeys.selectedThemeID) == Theme.marine.id)
  }
}
