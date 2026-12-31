import Foundation

/// Where `L10n` reads its strings (`bundle` in `swiftgen.yml`), so that the upstream tables stay
/// as upstream has them: MECON's own strings are in `Mecon*.strings`, and an upstream string that
/// MECON words differently has its text in `MeconIdentity.strings` under `<table>.<key>`.
enum MeconStrings {
  static let overrides = "MeconIdentity"

  private final class Token {}
  private static let bundle = Bundle(for: Token.self)

  static func localizedString(forKey key: String, value: String?, table: String?) -> String {
    localizedString(forKey: key, value: value, table: table, in: bundle)
  }

  static func localizedString(forKey key: String, value: String?, table: String?, in bundle: Bundle) -> String {
    let missing = "\u{0}"
    let own = bundle.localizedString(forKey: "\(table ?? "Localizable").\(key)", value: missing, table: overrides)
    return own == missing ? bundle.localizedString(forKey: key, value: value, table: table) : own
  }
}
