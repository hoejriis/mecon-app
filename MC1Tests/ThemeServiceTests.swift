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
  func `missing selectedThemeID uses the MeshContinuum theme in memory and does NOT write back`() {
    let defaults = freshDefaults()
    let service = ThemeService(defaults: defaults)
    #expect(service.current.id == Theme.meshContinuum.id)
    #expect(defaults.object(forKey: PersistenceKeys.selectedThemeID) == nil)
  }

  @Test
  func `a stored System theme choice stays System, not the fresh-install theme`() {
    let defaults = freshDefaults()
    defaults.set(Theme.default.id, forKey: PersistenceKeys.selectedThemeID)
    let service = ThemeService(defaults: defaults)
    #expect(service.current.id == Theme.default.id)
  }

  @Test
  func `unknown selectedThemeID falls back to default and overwrites the stored value`() {
    let defaults = freshDefaults()
    defaults.set("ghost-theme", forKey: PersistenceKeys.selectedThemeID)
    let service = ThemeService(defaults: defaults)
    #expect(service.current.id == Theme.default.id)
    #expect(defaults.string(forKey: PersistenceKeys.selectedThemeID) == Theme.default.id)
  }

  @Test
  func `cold start retains a persisted non-default theme`() {
    let defaults = freshDefaults()
    defaults.set(Theme.ember.id, forKey: PersistenceKeys.selectedThemeID)
    let service = ThemeService(defaults: defaults)
    #expect(service.current.id == Theme.ember.id)
    // Valid registry ID — not overwritten on init.
    #expect(defaults.string(forKey: PersistenceKeys.selectedThemeID) == Theme.ember.id)
  }

  @Test
  func `every registry theme can be selected and is persisted`() {
    let defaults = freshDefaults()
    let service = ThemeService(defaults: defaults)
    for theme in ThemeRegistry.allThemes {
      service.setCurrent(theme)
      #expect(service.current.id == theme.id)
      #expect(defaults.string(forKey: PersistenceKeys.selectedThemeID) == theme.id)
    }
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
  func `effectiveColorScheme: default theme defers to the preference`() {
    let service = ThemeService(defaults: freshDefaults())
    service.setColorSchemePreference(.system)
    #expect(service.effectiveColorScheme == nil)
    service.setColorSchemePreference(.light)
    #expect(service.effectiveColorScheme == .light)
    service.setColorSchemePreference(.dark)
    #expect(service.effectiveColorScheme == .dark)
  }

  @Test
  func `effectiveColorScheme: Ember forces .dark regardless of the preference`() {
    let defaults = freshDefaults()
    defaults.set(Theme.ember.id, forKey: PersistenceKeys.selectedThemeID)
    let service = ThemeService(defaults: defaults)
    service.setColorSchemePreference(.light)
    #expect(service.effectiveColorScheme == .dark)
    service.setColorSchemePreference(.system)
    #expect(service.effectiveColorScheme == .dark)
  }

  @Test
  func `refreshFromUserDefaults adopts an externally written theme and scheme`() {
    let defaults = freshDefaults()
    let service = ThemeService(defaults: defaults)
    defaults.set(Theme.fern.id, forKey: PersistenceKeys.selectedThemeID)
    defaults.set("dark", forKey: PersistenceKeys.appColorSchemePreference)
    service.refreshFromUserDefaults()
    #expect(service.current.id == Theme.fern.id)
    #expect(service.colorSchemePreference == .dark)
  }

  @Test
  func `refreshFromUserDefaults overwrites an unknown selectedThemeID with the default`() {
    // Seed after init so the unknown-value path is exercised in refresh, not init. This is
    // the mid-session backup-import shape: BackupUserDefaults.restore writes the foreign
    // value into defaults, then notifyDataRestored calls refreshFromUserDefaults.
    let defaults = freshDefaults()
    let service = ThemeService(defaults: defaults)
    defaults.set("future-build-theme-id", forKey: PersistenceKeys.selectedThemeID)

    service.refreshFromUserDefaults()

    #expect(service.current.id == Theme.default.id)
    #expect(defaults.string(forKey: PersistenceKeys.selectedThemeID) == Theme.default.id)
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
  func `restore-origin downgrade: an unknown backed-up theme ID falls back to default on init`() {
    let defaults = freshDefaults()
    var prefs = BackupUserDefaults()
    prefs.selectedThemeID = "theme-from-a-future-build"
    prefs.restore(to: defaults)
    let service = ThemeService(defaults: defaults)
    #expect(service.current.id == Theme.default.id)
    #expect(defaults.string(forKey: PersistenceKeys.selectedThemeID) == Theme.default.id)
  }
}
