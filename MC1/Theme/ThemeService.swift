import MC1Services
import SwiftUI

/// Owns the selected theme and the global color-scheme preference. Every registry theme is
/// available; there is no purchase gate.
/// `defaults` is injectable (defaulting to `.standard`) so the service is unit-testable in
/// isolation — matching `BackupUserDefaults`'s existing `defaults:` parameter convention.
@Observable
@MainActor
final class ThemeService {
  private(set) var current: Theme
  private(set) var colorSchemePreference: AppColorSchemePreference
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults

    let storedID = defaults.string(forKey: PersistenceKeys.selectedThemeID)
    if let id = storedID, let theme = ThemeRegistry.theme(forID: id) {
      current = theme // adopt as-is; no write-back
    } else if storedID == nil {
      current = ThemeRegistry.freshInstallTheme // missing key: brand theme in memory, no write-back
    } else {
      current = .default // unknown ID: fall back and overwrite the stale value
      defaults.set(Theme.default.id, forKey: PersistenceKeys.selectedThemeID)
    }

    let storedScheme = defaults.string(forKey: PersistenceKeys.appColorSchemePreference)
    if let raw = storedScheme, let preference = AppColorSchemePreference(rawValue: raw) {
      colorSchemePreference = preference
    } else if storedScheme == nil {
      colorSchemePreference = .system // missing key: no write-back
    } else {
      colorSchemePreference = .system // unknown raw value: fall back and overwrite
      defaults.set(AppColorSchemePreference.system.rawValue,
                   forKey: PersistenceKeys.appColorSchemePreference)
    }
  }

  func setCurrent(_ theme: Theme) {
    current = theme
    defaults.set(theme.id, forKey: PersistenceKeys.selectedThemeID)
  }

  func setColorSchemePreference(_ preference: AppColorSchemePreference) {
    colorSchemePreference = preference
    defaults.set(preference.rawValue, forKey: PersistenceKeys.appColorSchemePreference)
  }

  /// Theme-forced override wins; otherwise the user's global preference applies.
  var effectiveColorScheme: ColorScheme? {
    current.preferredColorScheme ?? colorSchemePreference.colorScheme
  }

  /// Re-reads both keys so a mid-session backup import (`AppState.notifyDataRestored`)
  /// takes effect without a cold launch. Unknown stored values are corrected with a
  /// write-back, mirroring `init`'s ladder.
  func refreshFromUserDefaults() {
    let resolvedTheme = resolveThemeFromDefaults()
    if resolvedTheme.id != current.id {
      current = resolvedTheme
      if resolvedTheme.id == Theme.default.id {
        AccessibilityNotification.Announcement(L10n.Settings.Appearance.Accessibility.themeReverted).post()
      }
    }

    let resolvedScheme = resolveSchemePreferenceFromDefaults()
    if resolvedScheme != colorSchemePreference { colorSchemePreference = resolvedScheme }
  }

  private func resolveThemeFromDefaults() -> Theme {
    let storedID = defaults.string(forKey: PersistenceKeys.selectedThemeID)
    if let id = storedID, let theme = ThemeRegistry.theme(forID: id) { return theme }
    if storedID == nil { return ThemeRegistry.freshInstallTheme } // missing key: no write-back
    // Unknown ID (e.g., future-build theme via backup): fall back + corrective overwrite.
    defaults.set(Theme.default.id, forKey: PersistenceKeys.selectedThemeID)
    return .default
  }

  private func resolveSchemePreferenceFromDefaults() -> AppColorSchemePreference {
    let storedScheme = defaults.string(forKey: PersistenceKeys.appColorSchemePreference)
    if let raw = storedScheme, let preference = AppColorSchemePreference(rawValue: raw) {
      return preference
    }
    if storedScheme == nil { return .system } // missing key: no write-back
    // Unknown raw value (e.g., a future-build case via backup): fall back + corrective overwrite.
    defaults.set(AppColorSchemePreference.system.rawValue,
                 forKey: PersistenceKeys.appColorSchemePreference)
    return .system
  }
}
