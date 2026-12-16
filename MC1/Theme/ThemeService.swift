import MC1Services
import SwiftUI

/// Owns the app's theme and the global color-scheme preference. The theme is always
/// `Theme.meshContinuum`; only light/dark is user-selectable. A theme id stored by an older
/// build (or restored from a backup) is ignored and the stale key is removed.
/// `defaults` is injectable (defaulting to `.standard`) so the service is unit-testable in
/// isolation — matching `BackupUserDefaults`'s existing `defaults:` parameter convention.
@Observable
@MainActor
final class ThemeService {
  let current: Theme = .meshContinuum
  private(set) var colorSchemePreference: AppColorSchemePreference
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    defaults.removeObject(forKey: PersistenceKeys.selectedThemeID)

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

  func setColorSchemePreference(_ preference: AppColorSchemePreference) {
    colorSchemePreference = preference
    defaults.set(preference.rawValue, forKey: PersistenceKeys.appColorSchemePreference)
  }

  /// The user's global light/dark preference; `nil` follows the system.
  var effectiveColorScheme: ColorScheme? {
    current.preferredColorScheme ?? colorSchemePreference.colorScheme
  }

  /// Re-reads the scheme key so a mid-session backup import (`AppState.notifyDataRestored`)
  /// takes effect without a cold launch. An unknown stored value is corrected with a write-back,
  /// mirroring `init`'s ladder. A restored theme id is dropped.
  func refreshFromUserDefaults() {
    defaults.removeObject(forKey: PersistenceKeys.selectedThemeID)

    let resolvedScheme = resolveSchemePreferenceFromDefaults()
    if resolvedScheme != colorSchemePreference { colorSchemePreference = resolvedScheme }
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
