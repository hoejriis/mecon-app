import MC1Services
import SwiftUI

/// Settings → Appearance. The app uses a single palette (MeshContinuum); the only choice is
/// light, dark, or following the system.
struct AppearanceView: View {
  @Environment(\.appState) private var appState
  @Environment(\.appTheme) private var theme

  @State private var schemeTrigger = 0

  private var themeService: ThemeService {
    appState.themeService
  }

  var body: some View {
    List {
      Section {
        Picker(L10n.Settings.Appearance.Scheme.header, selection: schemeBinding) {
          ForEach(AppColorSchemePreference.allCases) { preference in
            Text(schemeLabel(preference)).tag(preference)
          }
        }
        .pickerStyle(.segmented)
      } header: {
        Text(L10n.Settings.Appearance.Scheme.header)
      }
      .themedRowBackground(theme)
    }
    .themedCanvas(theme)
    .settingsSubpageDestinations()
    .navigationTitle(L10n.Settings.Appearance.title)
    .navigationBarTitleDisplayMode(.inline)
    .sensoryFeedback(.selection, trigger: schemeTrigger)
  }

  private var schemeBinding: Binding<AppColorSchemePreference> {
    Binding(
      get: { themeService.colorSchemePreference },
      set: { newValue in
        themeService.setColorSchemePreference(newValue)
        schemeTrigger += 1
      }
    )
  }

  private func schemeLabel(_ preference: AppColorSchemePreference) -> String {
    switch preference {
    case .system: L10n.Settings.Appearance.Scheme.system
    case .light: L10n.Settings.Appearance.Scheme.light
    case .dark: L10n.Settings.Appearance.Scheme.dark
    }
  }
}
