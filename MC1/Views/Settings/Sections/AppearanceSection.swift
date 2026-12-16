import SwiftUI

/// Settings → Appearance row (light/dark preference). Placed near the top, with other
/// display-style settings.
struct AppearanceSection: View {
  var body: some View {
    SettingsDetailRow(detail: .appearance) {
      TintedLabel(L10n.Settings.Appearance.title, systemImage: "paintpalette")
    }
  }
}
