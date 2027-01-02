import SwiftUI

/// The rows of Settings › About for this app's own source and license.
struct MeconAboutRows: View {
  private static let sourceURL = URL(string: "https://git.deimos.dk/hoejriis/mecon-app")!

  var body: some View {
    Link(destination: Self.sourceURL) {
      HStack {
        TintedLabel(L10n.Settings.About.source, systemImage: "curlybraces")
        Spacer()
        Image(systemName: "arrow.up.right")
          .font(.caption)
          .foregroundStyle(.tertiary)
      }
    }
    .foregroundStyle(.primary)
    .meconIdentifier(.aboutSource)

    SettingsDetailRow(detail: .license) {
      TintedLabel(L10n.Settings.About.license, systemImage: "doc.text")
    }
    .meconIdentifier(.aboutLicense)
  }
}

/// What the app is based on, and its license, under those rows.
struct MeconAboutBasis: View {
  var body: some View {
    Text(L10n.Settings.About.basis)
      .meconIdentifier(.aboutBasis)
  }
}
