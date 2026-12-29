import MC1Services
import MECONReaderAPI
import SwiftUI

/// Settings page for coverage: the mode, its consent, what waits to be sent and what was not used.
struct CoverageView: View {
  @Environment(\.appState) private var appState
  @Environment(\.appTheme) private var theme
  @Environment(\.openURL) private var openURL
  @State private var consentMode: CoverageMode?

  private var coverage: CoverageService {
    appState.coverage
  }

  var body: some View {
    List {
      modeSection
      if coverage.mode == .passive {
        requirementsSection
      }
      if coverage.mode == .active {
        activeTestSection
      }
      statusSection
      if coverage.consent {
        if coverage.mode == .passive {
          skippedSection
        }
        withdrawSection
      }
    }
    .themedCanvas(theme)
    .navigationTitle(L10n.Settings.Coverage.title)
    .navigationBarTitleDisplayMode(.inline)
    .sheet(item: $consentMode) { mode in
      CoverageConsentSheet(
        mode: mode,
        onAccept: {
          consentMode = nil
          Task {
            if mode == .active { await coverage.grantActive() } else { await coverage.grantPassive() }
          }
        },
        onCancel: { consentMode = nil }
      )
    }
    .task {
      coverage.configureActiveTest(session: { [appState] in appState.services?.session })
      coverage.requestLocationIfModeOn()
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
      modeRow(.active, title: L10n.Settings.Coverage.Mode.active, detail: L10n.Settings.Coverage.Mode.Active.detail)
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
    .accessibilityAddTraits(coverage.mode == mode ? .isSelected : [])
    .meconIdentifier(.coverageMode, item: mode.rawValue)
  }

  private func select(_ mode: CoverageMode) {
    switch mode {
    case .off:
      Task { await coverage.turnOff() }
    case .passive, .active:
      guard coverage.mode != mode else { return }
      if coverage.hasConsent(for: mode) {
        Task { await coverage.switchMode(to: mode) }
      } else {
        consentMode = mode
      }
    }
  }

  @ViewBuilder
  private var requirementsSection: some View {
    let captureOff = !appState.connectionManager.isReceptionCaptureEnabled
    let locationOff = coverage.locationDenied
    if captureOff || locationOff {
      Section {
        if captureOff {
          Label(L10n.Settings.Coverage.Requirement.capture, systemImage: "exclamationmark.triangle")
            .meconIdentifier(.coverageRequirementCapture)
        }
        if locationOff {
          Label(L10n.Settings.Coverage.Requirement.location, systemImage: "location.slash")
            .meconIdentifier(.coverageRequirementLocation)
          openSettingsButton
        }
      }
      .themedRowBackground(theme)
    }
  }

  private var activeTestSection: some View {
    Section {
      TimelineView(.periodic(from: .now, by: 1)) { context in
        activeTestControls(at: context.date)
      }
    } header: {
      Text(L10n.Settings.Coverage.Active.header)
    } footer: {
      Text(L10n.Settings.Coverage.Active.footer)
    }
    .themedRowBackground(theme)
  }

  @ViewBuilder
  private func activeTestControls(at date: Date) -> some View {
    let test = coverage.activeTest
    let missing = test.missingRequirements()
    let wait = test.secondsUntilNextTest(at: date)
    Button {
      Task { await test.start() }
    } label: {
      Text(test.isRunning
        ? L10n.Settings.Coverage.Active.running
        : (wait > 0 ? L10n.Settings.Coverage.Active.wait(wait) : L10n.Settings.Coverage.Active.run))
    }
    .disabled(!test.canStart(at: date))
    .meconIdentifier(.coverageTestRun)
    ForEach(missing, id: \.self) { requirement in
      Label(Self.title(for: requirement), systemImage: "exclamationmark.triangle")
        .meconIdentifier(.coverageTestMissing, item: "\(requirement)")
      if requirement == .location { openSettingsButton }
    }
    if case let .finished(outcome) = test.state {
      Text(Self.title(for: outcome))
        .font(.footnote)
        .foregroundStyle(.secondary)
        .meconIdentifier(.coverageTestResult)
    }
  }

  private var openSettingsButton: some View {
    Button(L10n.Onboarding.Permissions.LocationAlert.openSettings) {
      if let url = URL(string: UIApplication.openSettingsURLString) {
        openURL(url)
      }
    }
    .font(.subheadline)
    .meconIdentifier(.coverageOpenSettings)
  }

  static func title(for requirement: CoverageActiveTest.Requirement) -> String {
    switch requirement {
    case .consent: L10n.Settings.Coverage.Active.Missing.consent
    case .companion: L10n.Settings.Coverage.Active.Missing.companion
    case .location: L10n.Settings.Coverage.Active.Missing.location
    }
  }

  static func title(for outcome: CoverageActiveTest.Outcome) -> String {
    switch outcome {
    case let .heard(nodes, queued): L10n.Settings.Coverage.Active.Result.heard(nodes, queued)
    case .noneHeard: L10n.Settings.Coverage.Active.Result.noneHeard
    case .skipped(.noFix): L10n.Settings.Coverage.Active.Result.noFix
    case .skipped(.invalid): L10n.Settings.Coverage.Active.Result.invalid
    case .notStored: L10n.Settings.Coverage.Active.Result.notStored
    case .failed: L10n.Settings.Coverage.Active.Result.failed
    }
  }

  private var statusSection: some View {
    Section {
      LabeledContent(
        L10n.Settings.Coverage.Status.consent,
        value: coverage.consent ? L10n.Settings.Coverage.Status.Consent.given : L10n.Settings.Coverage.Status.Consent.none
      )
      .meconIdentifier(.coverageConsent)
      LabeledContent(L10n.Settings.Coverage.Status.queued, value: coverage.queued.formatted())
        .meconIdentifier(.coverageQueued)
      if coverage.failedCount > 0 {
        LabeledContent(L10n.Settings.Coverage.Status.failed, value: coverage.failedCount.formatted())
          .meconIdentifier(.coverageFailed)
      }
      LabeledContent(L10n.Settings.Coverage.Credential.label, value: Self.title(for: coverage.credentials.status))
        .meconIdentifier(.coverageCredential)
      if let failure = coverage.credentials.failure {
        Text(Self.title(for: failure))
          .foregroundStyle(.red)
          .meconIdentifier(.coverageCredentialFailure)
      }
      if coverage.consent, coverage.credentials.canIssue, coverage.credentials.status != .held, coverage.credentials.status != .pendingRevoke {
        Button(L10n.Settings.Coverage.Credential.retry) {
          Task { await coverage.retryCredential() }
        }
        .meconIdentifier(.coverageCredentialRetry)
      }
      if coverage.noCredential {
        Text(L10n.Settings.Coverage.Status.noCredential)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .meconIdentifier(.coverageNoCredential)
      }
      if coverage.setupFailed {
        Text(L10n.Settings.Coverage.Status.setupFailed)
          .foregroundStyle(.red)
          .meconIdentifier(.coverageSetupFailed)
      }
      if coverage.purgeFailed {
        Text(L10n.Settings.Coverage.Status.purgeFailed)
          .foregroundStyle(.red)
          .meconIdentifier(.coveragePurgeFailed)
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
          .meconIdentifier(.coverageSkipped, item: "\(reason)")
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
      .meconIdentifier(.coverageWithdraw)
    }
    .themedRowBackground(theme)
  }

  static func title(for status: CoverageCredentialCoordinator.Status) -> String {
    switch status {
    case .none: L10n.Settings.Coverage.Credential.none
    case .held: L10n.Settings.Coverage.Credential.held
    case .revoked: L10n.Settings.Coverage.Credential.revoked
    case .pendingRevoke: L10n.Settings.Coverage.Credential.pendingRevoke
    }
  }

  static func title(for failure: CoverageCredentialCoordinator.Failure) -> String {
    switch failure {
    case .unavailable: L10n.Settings.Coverage.Credential.Failed.unavailable
    case .issue: L10n.Settings.Coverage.Credential.Failed.issue
    case .store: L10n.Settings.Coverage.Credential.Failed.store
    case .consent: L10n.Settings.Coverage.Credential.Failed.consent
    case .withdraw: L10n.Settings.Coverage.Credential.Failed.withdraw
    case .revoke: L10n.Settings.Coverage.Credential.Failed.revoke
    }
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

/// What a mode sends, what it never sends and where it goes, with a button that agrees and one that does not.
struct CoverageConsentSheet: View {
  let mode: CoverageMode
  let onAccept: () -> Void
  let onCancel: () -> Void

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text(mode == .active ? L10n.Settings.Coverage.Consent.Active.sends : L10n.Settings.Coverage.Consent.sends)
            .meconIdentifier(.coverageConsentText)
          Text(mode == .active ? L10n.Settings.Coverage.Consent.Active.never : L10n.Settings.Coverage.Consent.never)
          Text(L10n.Settings.Coverage.Consent.where)
          Text(L10n.Settings.Coverage.Consent.withdraw)
        }
      }
      .navigationTitle(mode == .active ? L10n.Settings.Coverage.Consent.Active.title : L10n.Settings.Coverage.Consent.title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.Settings.Coverage.Consent.cancel, action: onCancel)
            .meconIdentifier(.coverageConsentCancel)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(L10n.Settings.Coverage.Consent.accept, action: onAccept)
            .meconIdentifier(.coverageConsentAccept)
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
