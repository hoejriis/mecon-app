import MC1Services
import SwiftUI

/// Settings page for the local reception capture: the setting, its counts, and clearing what is stored.
struct ReceptionCaptureView: View {
  @Environment(\.appState) private var appState
  @Environment(\.appTheme) private var theme
  @State private var summary: ReceptionCaptureSummary?
  @State private var showingClearConfirmation = false
  @State private var isClearing = false
  @State private var clearFailed = false

  var body: some View {
    List {
      Section {
        Toggle(L10n.Settings.ReceptionCapture.toggle, isOn: enabledBinding)
      } footer: {
        Text(L10n.Settings.ReceptionCapture.footer)
      }
      .themedRowBackground(theme)

      Section {
        LabeledContent(L10n.Settings.ReceptionCapture.Status.captured, value: count(\.capturedCount))
        LabeledContent(L10n.Settings.ReceptionCapture.Status.dropped, value: count(\.droppedCount))
        LabeledContent(L10n.Settings.ReceptionCapture.Status.stored, value: count(\.storedCount))
        LabeledContent(L10n.Settings.ReceptionCapture.Status.source, value: sourceText)
        if summary?.observationsActive == true {
          LabeledContent(L10n.Settings.ReceptionCapture.Status.radioDropped, value: count(\.radioDroppedCount))
        }
        LabeledContent(L10n.Settings.ReceptionCapture.Status.deviceKey, value: deviceKeyText)
        if let failures = summary?.signatureFailureCount, failures > 0 {
          LabeledContent(L10n.Settings.ReceptionCapture.Status.signatureFailures, value: failures.formatted())
        }
      } header: {
        Text(L10n.Settings.ReceptionCapture.Status.header)
      }
      .themedRowBackground(theme)

      Section {
        Button(L10n.Settings.ReceptionCapture.Clear.button, role: .destructive) {
          showingClearConfirmation = true
        }
        .disabled(isClearing)
        .confirmationDialog(
          L10n.Settings.ReceptionCapture.Clear.confirmTitle,
          isPresented: $showingClearConfirmation,
          titleVisibility: .visible
        ) {
          Button(L10n.Settings.ReceptionCapture.Clear.confirm, role: .destructive) {
            clear()
          }
          Button(L10n.Localizable.Common.cancel, role: .cancel) {}
        } message: {
          Text(L10n.Settings.ReceptionCapture.Clear.confirmMessage)
        }
        if clearFailed {
          Text(L10n.Settings.ReceptionCapture.Clear.failed)
            .foregroundStyle(.red)
        }
      }
      .themedRowBackground(theme)
    }
    .themedCanvas(theme)
    .navigationTitle(L10n.Settings.ReceptionCapture.title)
    .navigationBarTitleDisplayMode(.inline)
    .task {
      while !Task.isCancelled {
        await refresh()
        try? await Task.sleep(for: .seconds(2))
      }
    }
  }

  private var enabledBinding: Binding<Bool> {
    Binding(
      get: { appState.connectionManager.isReceptionCaptureEnabled },
      set: { newValue in
        Task {
          await appState.connectionManager.setReceptionCaptureEnabled(newValue)
          await refresh()
        }
      }
    )
  }

  private func count(_ keyPath: KeyPath<ReceptionCaptureSummary, Int>) -> String {
    summary.map { $0[keyPath: keyPath].formatted() } ?? "–"
  }

  private var sourceText: String {
    guard let summary else { return "–" }
    return summary.observationsActive
      ? L10n.Settings.ReceptionCapture.Status.Source.observations
      : L10n.Settings.ReceptionCapture.Status.Source.rxLog
  }

  private var deviceKeyText: String {
    guard let summary else { return "–" }
    return summary.deviceKeyProof == .proven
      ? L10n.Settings.ReceptionCapture.Status.DeviceKey.proven
      : L10n.Settings.ReceptionCapture.Status.DeviceKey.notProven
  }

  private func refresh() async {
    summary = await appState.connectionManager.receptionCaptureSummary()
  }

  private func clear() {
    isClearing = true
    Task {
      do {
        try await appState.connectionManager.clearCapturedReceptions()
        clearFailed = false
      } catch {
        clearFailed = true
      }
      isClearing = false
      await refresh()
    }
  }
}

#Preview {
  NavigationStack {
    ReceptionCaptureView()
  }
  .environment(\.appState, AppState())
}
