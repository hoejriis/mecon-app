import Foundation

/// Each mode that sends anything has its own stored consent, so agreeing to Passive says nothing about Active.
/// Withdrawing is not per mode: it clears every mode's consent and purges the outbox (see `CoverageService.turnOff`).
struct CoverageModeConsent: Sendable {
  private let defaults: UserDefaultsBox

  init(defaults: UserDefaults) {
    self.defaults = UserDefaultsBox(defaults)
  }

  static func key(for mode: CoverageMode) -> String? {
    switch mode {
    case .off: nil
    case .passive: "mecon.coverage.consent.passive"
    case .active: "mecon.coverage.consent.active"
    }
  }

  func isGranted(_ mode: CoverageMode) -> Bool {
    guard let key = Self.key(for: mode) else { return false }
    return defaults.value.bool(forKey: key)
  }

  func set(_ mode: CoverageMode, granted: Bool) {
    guard let key = Self.key(for: mode) else { return }
    defaults.value.set(granted, forKey: key)
  }

  func clearAll() {
    for mode in CoverageMode.allCases {
      set(mode, granted: false)
    }
  }

  /// Passive consent was once stored only as the upload consent. Read as Passive's own when Passive was the stored mode.
  func migrateLegacyPassive(storedMode: CoverageMode, uploadConsent: Bool) {
    guard let key = Self.key(for: .passive), defaults.value.object(forKey: key) == nil else { return }
    if storedMode == .passive, uploadConsent { set(.passive, granted: true) }
  }
}

/// `UserDefaults` is documented thread-safe but not `Sendable`.
private struct UserDefaultsBox: @unchecked Sendable {
  let value: UserDefaults
  init(_ value: UserDefaults) {
    self.value = value
  }
}
