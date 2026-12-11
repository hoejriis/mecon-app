import MC1Services
import MECONReaderAPI
import SwiftUI

/// Settings page for coverage: the mode, its consent, what waits to be sent and what was not used.
struct CoverageView: View {
  @Environment(\.appState) private var appState
  @Environment(\.appTheme) private var theme
  @State private var showingConsent = false

  private var coverage: CoverageService {
    appState.coverage
  }

  var body: some View {
    List {
      modeSection
      if coverage.mode == .passive {
        requirementsSection
      }
      statusSection
      if coverage.consent {
        skippedSection
        withdrawSection
      }
    }
    .themedCanvas(theme)
    .navigationTitle(L10n.Settings.Coverage.title)
    .navigationBarTitleDisplayMode(.inline)
    .sheet(isPresented: $showingConsent) {
      CoverageConsentSheet(
        onAccept: {
          showingConsent = false
          Task { await coverage.grantPassive() }
        },
        onCancel: { showingConsent = false }
      )
    }
    .task {
      while !Task.isCancelled {
        await coverage.refresh()
        try? await Task.sleep(for: .seconds(2))
      }
    }
  }

  private var modeSection: some View {
    Section {
      modeRow(.off, title: L10n.Settings.Coverage.Mode.off, detail: nil)
      modeRow(.passive, title: L10n.Settings.Coverage.Mode.passive, detail: L10n.Settings.Coverage.Mode.Passive.detail)
      modeRow(.active, title: L10n.Settings.Coverage.Mode.active, detail: L10n.Settings.Coverage.Mode.Active.unavailable)
    } header: {
      Text(L10n.Settings.Coverage.Mode.header)
    } footer: {
      Text(L10n.Settings.Coverage.Mode.footer)
    }
    .themedRowBackground(theme)
  }

  private func modeRow(_ mode: CoverageMode, title: String, detail: String?) -> some View {
    Button {
      select(mode)
    } label: {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .foregroundStyle(.primary)
          if let detail {
            Text(detail)
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        Spacer()
        if coverage.mode == mode {
          Image(systemName: "checkmark")
            .foregroundStyle(.tint)
        }
      }
    }
    .disabled(!mode.isAvailable)
    .accessibilityAddTraits(coverage.mode == mode ? .isSelected : [])
  }

  private func select(_ mode: CoverageMode) {
    switch mode {
    case .off:
      Task { await coverage.turnOff() }
    case .passive:
      if coverage.mode != .passive { showingConsent = true }
    case .active:
      break
    }
  }

  @ViewBuilder
  private var requirementsSection: some View {
    let captureOff = !appState.connectionManager.isReceptionCaptureEnabled
    let locationOff = !coverage.locationAuthorized
    if captureOff || locationOff {
      Section {
        if captureOff {
          Label(L10n.Settings.Coverage.Requirement.capture, systemImage: "exclamationmark.triangle")
        }
        if locationOff {
          Label(L10n.Settings.Coverage.Requirement.location, systemImage: "location.slash")
        }
      }
      .themedRowBackground(theme)
    }
  }

  private var statusSection: some View {
    Section {
      LabeledContent(
        L10n.Settings.Coverage.Status.consent,
        value: coverage.consent ? L10n.Settings.Coverage.Status.Consent.given : L10n.Settings.Coverage.Status.Consent.none
      )
      LabeledContent(L10n.Settings.Coverage.Status.queued, value: coverage.queued.formatted())
      if coverage.failedCount > 0 {
        LabeledContent(L10n.Settings.Coverage.Status.failed, value: coverage.failedCount.formatted())
      }
      if coverage.noCredential {
        Text(L10n.Settings.Coverage.Status.noCredential)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      if coverage.setupFailed {
        Text(L10n.Settings.Coverage.Status.setupFailed)
          .foregroundStyle(.red)
      }
      if coverage.purgeFailed {
        Text(L10n.Settings.Coverage.Status.purgeFailed)
          .foregroundStyle(.red)
      }
    } header: {
      Text(L10n.Settings.Coverage.Status.header)
    }
    .themedRowBackground(theme)
  }

  private var skippedSection: some View {
    Section {
      ForEach(CoverageRxSkip.allCases, id: \.self) { reason in
        LabeledContent(Self.title(for: reason), value: coverage.skipCounts[reason].formatted())
      }
    } header: {
      Text(L10n.Settings.Coverage.Skipped.header)
    } footer: {
      Text(L10n.Settings.Coverage.Skipped.footer)
    }
    .themedRowBackground(theme)
  }

  private var withdrawSection: some View {
    Section {
      Button(L10n.Settings.Coverage.Withdraw.button, role: .destructive) {
        Task { await coverage.turnOff() }
      }
    }
    .themedRowBackground(theme)
  }

  static func title(for reason: CoverageRxSkip) -> String {
    switch reason {
    case .notParsed: L10n.Settings.Coverage.Skipped.notParsed
    case .notFlood: L10n.Settings.Coverage.Skipped.notFlood
    case .noHops: L10n.Settings.Coverage.Skipped.noHops
    case .badHopSize: L10n.Settings.Coverage.Skipped.badHopSize
    case .deviceKeyRefused: L10n.Settings.Coverage.Skipped.deviceKeyRefused
    case .noFix: L10n.Settings.Coverage.Skipped.noFix
    case .invalid: L10n.Settings.Coverage.Skipped.invalid
    }
  }
}

/// What Passive mode sends, what it never sends and where it goes, with a button that agrees and one that does not.
struct CoverageConsentSheet: View {
  let onAccept: () -> Void
  let onCancel: () -> Void

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text(L10n.Settings.Coverage.Consent.sends)
          Text(L10n.Settings.Coverage.Consent.never)
          Text(L10n.Settings.Coverage.Consent.where)
          Text(L10n.Settings.Coverage.Consent.withdraw)
        }
      }
      .navigationTitle(L10n.Settings.Coverage.Consent.title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.Settings.Coverage.Consent.cancel, action: onCancel)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(L10n.Settings.Coverage.Consent.accept, action: onAccept)
        }
      }
    }
  }
}

#Preview {
  NavigationStack {
    CoverageView()
  }
  .environment(\.appState, AppState())
}
