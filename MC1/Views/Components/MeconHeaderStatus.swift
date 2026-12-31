import SwiftUI

/// The Backend's state beside the radio's indicator; absent when no Backend is set up. It comes and
/// goes as a whole toolbar item, never as a branch inside one (see `BLEStatusIndicatorView.body`).
@MainActor
@ToolbarContentBuilder
func meconBackendToolbarItem(placement: ToolbarItemPlacement) -> some ToolbarContent {
  if let state = MeconBackendModel.shared.headerState {
    ToolbarItem(placement: placement) {
      MeconBackendIndicatorView(state: state)
    }
  }
}

/// The header's Backend button: its state by symbol, colour and VoiceOver label. Opens Settings › MECON Backend.
private struct MeconBackendIndicatorView: View {
  @Environment(\.appState) private var appState
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase

  let state: BackendHeaderState

  var body: some View {
    let title = L10n.Settings.BleStatus.accessibilityValue(L10n.Settings.MeconBackend.title, state.text)
    Button {
      appState.navigation.navigateToSetting(.meconBackend)
    } label: {
      Label {
        Text(title)
      } icon: {
        Image(systemName: symbol)
          .foregroundStyle(color)
          .symbolEffect(.pulse, isActive: isBusy && !reduceMotion && scenePhase == .active)
      }
      .labelStyle(.iconOnly)
      .tint(color)
    }
    .accessibilityLabel(title)
    .accessibilityHint(L10n.Settings.MeconBackend.Header.hint)
    .meconIdentifier(.headerBackend)
  }

  private var isBusy: Bool {
    state == .connecting || state == .reconnecting
  }

  private var symbol: String {
    switch state {
    case .connected: "cloud.fill"
    case .connecting, .reconnecting, .signedOut: "cloud"
    case .offline, .stopped: "cloud.slash"
    }
  }

  private var color: Color {
    switch state {
    case .connected: AppColors.Radio.ready
    case .connecting, .reconnecting: AppColors.Radio.connecting
    case .offline, .signedOut: .secondary
    case .stopped: .orange
    }
  }
}

/// The Backend's own pill, under the radio's, while its connection is being opened again. The other
/// states last, so the header's Backend button shows them and no pill stays over the screen.
struct MeconBackendPill: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let isShown = MeconBackendModel.shared.headerState == .reconnecting
    Group {
      if isShown {
        SyncingPillView(state: .reconnecting, source: .backend)
          .meconIdentifier(.headerBackendPill)
          .transition(.opacity)
      }
    }
    .animation(reduceMotion ? nil : .default, value: isShown)
  }
}
