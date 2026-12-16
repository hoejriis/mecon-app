import Foundation

/// The catalog of built-in themes. Plain enum with `Sendable` static values — no `@MainActor`,
/// since the constants are immutable and require no actor hop to read.
enum ThemeRegistry {
  static let allThemes: [Theme] = [
    .default, .meshContinuum, .ember, .fern, .marine, .olive, .lavender, .spruce, .sakura,
    .solarized, .nord, .catppuccin
  ]

  /// The theme a device with no stored choice starts on. A stored choice always wins, including
  /// the System theme (`Theme.default`), which stays selectable.
  static let freshInstallTheme: Theme = .meshContinuum

  static func theme(forID id: String) -> Theme? {
    allThemes.first { $0.id == id }
  }
}
