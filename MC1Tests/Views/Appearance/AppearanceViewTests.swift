@testable import MC1
@testable import MC1Services
import SwiftUI
import Testing
import UIKit

@Suite("Appearance view", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct AppearanceViewTests {
  private static let viewport = CGRect(x: 0, y: 0, width: 393, height: 852)
  private let preferences = IsolatedUserDefaults()

  private var defaults: UserDefaults {
    preferences.defaults
  }

  private struct HostView: View {
    let appState: AppState

    var body: some View {
      NavigationStack {
        AppearanceView()
      }
      .environment(\.appState, appState)
      .environment(\.appTheme, appState.themeService.current)
      .environment(\.locale, Locale(identifier: "en_US"))
      .environment(\.accessibilityEnabled, true)
    }
  }

  @Test
  func `the page offers the light and dark picker and no theme choice`() async throws {
    let appState = AppState(defaults: defaults)
    defer { appState.shutdown() }

    let host = try HostedWindow(frame: Self.viewport, root: HostView(appState: appState))
    defer { host.close() }
    host.layout()

    let nodes = accessibilityNodes(in: host.window)
    let segmentLabels = [
      L10n.Settings.Appearance.Scheme.system,
      L10n.Settings.Appearance.Scheme.light,
      L10n.Settings.Appearance.Scheme.dark
    ]
    for label in segmentLabels {
      #expect(nodes.contains { $0.accessibilityTraits.contains(.button) && $0.accessibilityLabel == label })
    }
    #expect(!nodes.contains { ($0.accessibilityLabel ?? "").contains(L10n.Settings.Appearance.Themes.sectionTitle) })

    let darkSegment = try #require(nodes.first {
      $0.accessibilityTraits.contains(.button) && $0.accessibilityLabel == L10n.Settings.Appearance.Scheme.dark
    })
    #expect(darkSegment.accessibilityActivate())
    try await waitUntil("dark preference is stored") {
      appState.themeService.colorSchemePreference == .dark
    }
    #expect(appState.themeService.current.id == Theme.meshContinuum.id)
  }
}
