import SwiftUI

/// About and links section
struct AboutSection: View {
  @Environment(\.appTheme) private var theme
  let isSidebar: Bool

  var body: some View {
    Section {
      SettingsDetailRow(detail: .feedback) {
        TintedLabel(L10n.Settings.Feedback.title, systemImage: "exclamationmark.bubble")
      }

      MeconAboutRows()

      Link(destination: URL(string: "https://git.deimos.dk/hoejriis/mecon-app/src/branch/main/docs/PRIVACY.md")!) {
        HStack {
          TintedLabel(L10n.Settings.About.privacyPolicy, systemImage: "hand.raised")
          Spacer()
          Image(systemName: "arrow.up.right")
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
      }
      .foregroundStyle(.primary)
    } header: {
      Text(L10n.Settings.About.header)
    } footer: {
      MeconAboutBasis()
    }
    .themedRowBackground(theme, flatten: isSidebar)

    Section {
      Link(destination: URL(string: "https://meshcore.io")!) {
        HStack {
          TintedLabel(L10n.Settings.About.website, systemImage: "globe")
          Spacer()
          Image(systemName: "arrow.up.right")
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
      }
      .foregroundStyle(.primary)

      Link(destination: URL(string: "https://map.meshcore.io/")!) {
        HStack {
          TintedLabel(L10n.Settings.About.onlineMap, systemImage: "map")
          Spacer()
          Image(systemName: "arrow.up.right")
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
      }
      .foregroundStyle(.primary)

      Link(destination: URL(string: "https://github.com/MeshCore-One/MeshCoreOne")!) {
        HStack {
          TintedLabel(L10n.Settings.About.github, systemImage: "chevron.left.forwardslash.chevron.right")
          Spacer()
          Image(systemName: "arrow.up.right")
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
      }
      .foregroundStyle(.primary)
    } header: {
      Text(L10n.Settings.About.upstreamHeader)
    }
    .themedRowBackground(theme, flatten: isSidebar)
  }
}
