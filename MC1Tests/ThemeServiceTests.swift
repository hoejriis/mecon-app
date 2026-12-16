@testable import MC1
@testable import MC1Services
import SwiftUI
import Testing

@MainActor
@Suite("ThemeService pure")
struct ThemeServicePureTests {
  private func freshDefaults() -> UserDefaults {
    UserDefaults(suiteName: "test.\(UUID().uuidString)")!
  }

  @Test
  func `a fresh install uses the MeshContinuum theme and stores no theme id`() {
    let defaults = freshDefaults()
    let service = ThemeService(defaults: defaults)
    #expect(service.current.id == Theme.meshContinuum.id)
    #expect(defaults.object(forKey: PersistenceKeys.selectedThemeID) == nil)
  }

  @Test(arguments: ["default", "ember", "fern", "marine", "ghost-theme", "meshcontinuum"])
  func `a theme id stored by an older build is ignored and the stale key is removed`(storedID: String) {
    let defaults = freshDefaults()
    defaults.set(storedID, forKey: PersistenceKeys.selectedThemeID)
    let service = ThemeService(defaults: defaults)
    #expect(service.current.id == Theme.meshContinuum.id)
    #expect(defaults.object(forKey: PersistenceKeys.selectedThemeID) == nil)
  }

  @Test
  func `the stored theme key keeps its historical name`() {
    #expect(PersistenceKeys.selectedThemeID == "selectedThemeID")
  }

  @Test
  func `missing appColorSchemePreference uses .system without writing back`() {
    let defaults = freshDefaults()
    let service = ThemeService(defaults: defaults)
    #expect(service.colorSchemePreference == .system)
    #expect(defaults.object(forKey: PersistenceKeys.appColorSchemePreference) == nil)
  }

  @Test
  func `unknown appColorSchemePreference falls back to .system and overwrites`() {
    let defaults = freshDefaults()
    defaults.set("auto", forKey: PersistenceKeys.appColorSchemePreference)
    let service = ThemeService(defaults: defaults)
    #expect(service.colorSchemePreference == .system)
    #expect(defaults.string(forKey: PersistenceKeys.appColorSchemePreference)
      == AppColorSchemePreference.system.rawValue)
  }

  @Test
  func `setColorSchemePreference persists the raw value and updates state`() {
    let defaults = freshDefaults()
    let service = ThemeService(defaults: defaults)
    service.setColorSchemePreference(.dark)
    #expect(service.colorSchemePreference == .dark)
    #expect(defaults.string(forKey: PersistenceKeys.appColorSchemePreference) == "dark")
  }

  @Test
  func `effectiveColorScheme follows the preference`() {
    let service = ThemeService(defaults: freshDefaults())
    service.setColorSchemePreference(.system)
    #expect(service.effectiveColorScheme == nil)
    service.setColorSchemePreference(.light)
    #expect(service.effectiveColorScheme == .light)
    service.setColorSchemePreference(.dark)
    #expect(service.effectiveColorScheme == .dark)
  }

  @Test
  func `refreshFromUserDefaults adopts an externally written scheme and drops a restored theme id`() {
    let defaults = freshDefaults()
    let service = ThemeService(defaults: defaults)
    defaults.set("fern", forKey: PersistenceKeys.selectedThemeID)
    defaults.set("dark", forKey: PersistenceKeys.appColorSchemePreference)
    service.refreshFromUserDefaults()
    #expect(service.current.id == Theme.meshContinuum.id)
    #expect(defaults.object(forKey: PersistenceKeys.selectedThemeID) == nil)
    #expect(service.colorSchemePreference == .dark)
  }

  @Test
  func `refreshFromUserDefaults overwrites an unknown color-scheme preference with .system`() {
    let defaults = freshDefaults()
    let service = ThemeService(defaults: defaults)
    defaults.set("auto", forKey: PersistenceKeys.appColorSchemePreference)

    service.refreshFromUserDefaults()

    #expect(service.colorSchemePreference == .system)
    #expect(defaults.string(forKey: PersistenceKeys.appColorSchemePreference)
      == AppColorSchemePreference.system.rawValue)
  }

  @Test
  func `restore-origin downgrade: an unknown backed-up scheme falls back to .system on init`() {
    let defaults = freshDefaults()
    var prefs = BackupUserDefaults()
    prefs.appColorSchemePreference = "auto" // a future raw value this build doesn't know
    prefs.restore(to: defaults) // write-if-missing writes "auto"
    let service = ThemeService(defaults: defaults)
    #expect(service.colorSchemePreference == .system)
    #expect(defaults.string(forKey: PersistenceKeys.appColorSchemePreference)
      == AppColorSchemePreference.system.rawValue)
  }

  @Test
  func `restore-origin: a backed-up non-MeshContinuum theme id is ignored on init`() {
    let defaults = freshDefaults()
    var prefs = BackupUserDefaults()
    prefs.selectedThemeID = "ember"
    prefs.restore(to: defaults)
    let service = ThemeService(defaults: defaults)
    #expect(service.current.id == Theme.meshContinuum.id)
    #expect(defaults.object(forKey: PersistenceKeys.selectedThemeID) == nil)
  }
}
