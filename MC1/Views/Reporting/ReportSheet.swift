import MC1Services
import OSLog
import SwiftUI

private let logger = Logger(subsystem: "com.mc1", category: "ReportSheet")

/// Sheet for reporting a sender in a radio conversation. Confirming blocks the sender through
/// `block` and then shows what happened. Nothing is sent anywhere.
struct ReportSheet: View {
  @Environment(\.appState) private var appState
  @Environment(\.dismiss) private var dismiss

  let senderName: String
  /// Whether the sheet asks for a reason and a note. A radio report has nowhere to send them, so
  /// radio conversations leave this off; a Backend report turns it on.
  var collectsDetails = false
  /// Set for a channel sender, who is blocked by name: the sheet then explains the name matching and
  /// offers the same-name contacts of this radio, as Block Sender does.
  var nameMatchRadioID: UUID?
  /// Blocks the sender with the existing block mechanism, plus the chosen same-name contacts.
  /// Throws when the block failed.
  let block: @MainActor (_ alsoBlocking: Set<UUID>) async throws -> Void

  @State private var reason: ReportReason = .spam
  @State private var note = ""
  @State private var isSubmitting = false
  @State private var outcome: ReportOutcome?
  @State private var errorMessage: String?
  @State private var matchingContacts: [ContactDTO] = []
  @State private var selectedContactIDs: Set<UUID> = []

  var body: some View {
    NavigationStack {
      Group {
        if let outcome {
          confirmation(for: outcome)
        } else {
          form
        }
      }
      .navigationTitle(L10n.Chats.Chats.Report.title(senderName))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if outcome == nil {
          ToolbarItem(placement: .cancellationAction) {
            Button(L10n.Chats.Chats.Report.cancel) { dismiss() }
              .disabled(isSubmitting)
          }
          ToolbarItem(placement: .destructiveAction) {
            Button(L10n.Chats.Chats.Report.confirm, role: .destructive) { submit() }
              .disabled(isSubmitting)
          }
        }
      }
      .task { await loadMatchingContacts() }
      .alert(
        L10n.Chats.Chats.Report.Error.title,
        isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
      ) {
        Button(L10n.Chats.Chats.Report.done, role: .cancel) {}
      } message: {
        Text(errorMessage ?? "")
      }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
    .interactiveDismissDisabled(isSubmitting)
  }

  private var form: some View {
    Form {
      if collectsDetails {
        details
      } else {
        Section {} footer: {
          Text(L10n.Chats.Chats.Report.Radio.footer)
        }
      }
      if nameMatchRadioID != nil {
        nameMatching
      }
    }
  }

  private var nameMatching: some View {
    Section {
      Text(L10n.Chats.Chats.BlockSender.limitation)
        .font(.subheadline)
        .foregroundStyle(.secondary)
      if !matchingContacts.isEmpty {
        ContactMatchSection(
          contacts: matchingContacts,
          selectedIDs: $selectedContactIDs,
          userLocation: appState.bestAvailableLocation
        )
      }
    }
  }

  private func loadMatchingContacts() async {
    guard let radioID = nameMatchRadioID, let store = appState.offlineDataStore else { return }
    do {
      let allContacts = try await store.fetchContacts(radioID: radioID)
      matchingContacts = ReportAction.sameNameContacts(in: allContacts, senderName: senderName)
    } catch {
      logger.error("Failed to fetch contacts for matching: \(error)")
    }
  }

  @ViewBuilder
  private var details: some View {
    Section(L10n.Chats.Chats.Report.Reason.header) {
      Picker(L10n.Chats.Chats.Report.Reason.header, selection: $reason) {
        ForEach(ReportReason.allCases, id: \.self) { reason in
          Text(reason.title).tag(reason)
        }
      }
      .pickerStyle(.inline)
      .labelsHidden()
    }

    Section {
      TextField(L10n.Chats.Chats.Report.Note.header, text: $note, axis: .vertical)
        .lineLimit(3...8)
        .onChange(of: note) { _, newValue in
          if newValue.count > ReportAction.maxNoteLength {
            note = String(newValue.prefix(ReportAction.maxNoteLength))
          }
        }
    } header: {
      Text(L10n.Chats.Chats.Report.Note.header)
    } footer: {
      VStack(alignment: .leading, spacing: 8) {
        Text(L10n.Chats.Chats.Report.Note.counter(note.count, ReportAction.maxNoteLength))
      }
    }
  }

  private func confirmation(for outcome: ReportOutcome) -> some View {
    VStack(spacing: 16) {
      Image(systemName: "hand.raised.fill")
        .font(.largeTitle)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Text(L10n.Chats.Chats.Report.Blocked.title)
        .font(.headline)
      Text(L10n.Chats.Chats.Report.Blocked.message(senderName))
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Button(L10n.Chats.Chats.Report.done) { dismiss() }
        .buttonStyle(.borderedProminent)
    }
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func submit() {
    guard !isSubmitting else { return }
    isSubmitting = true
    Task {
      defer { isSubmitting = false }
      do {
        let contactIDs = ReportAction.contactIDsToBlock(selected: selectedContactIDs, offered: matchingContacts)
        // Main-actor typed like the block it wraps, so it may cross into `performRadio` under Swift 6.
        let blockChosen: @MainActor () async throws -> Void = { [block] in try await block(contactIDs) }
        outcome = try await ReportAction.performRadio(block: blockChosen)
      } catch {
        errorMessage = error.userFacingMessage
      }
    }
  }
}

private extension ReportReason {
  var title: String {
    switch self {
    case .spam: L10n.Chats.Chats.Report.Reason.spam
    case .abuse: L10n.Chats.Chats.Report.Reason.abuse
    case .harassment: L10n.Chats.Chats.Report.Reason.harassment
    case .illegal: L10n.Chats.Chats.Report.Reason.illegal
    case .other: L10n.Chats.Chats.Report.Reason.other
    }
  }
}
