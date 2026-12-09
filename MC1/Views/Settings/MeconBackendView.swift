import MECONReaderAPI
import SwiftUI

/// Settings page for the optional MECON Backend: the endpoint, and sign-in by e-mailed link.
struct MeconBackendView: View {
  @Environment(\.appTheme) private var theme
  @State private var model: MeconBackendModel
  @State private var endpointText = ""
  @State private var email = ""
  @State private var code = ""

  /// - Parameter model: the app's shared model; tests pass their own.
  init(model: MeconBackendModel = .shared) {
    _model = State(initialValue: model)
  }

  var body: some View {
    List {
      Section {
        TextField(L10n.Settings.MeconBackend.Endpoint.placeholder, text: $endpointText)
          .keyboardType(.URL)
          .textContentType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        Button(L10n.Settings.MeconBackend.Endpoint.save) {
          Task { await model.useEndpoint(endpointText) }
        }
        .disabled(endpointText.isEmpty || model.isBusy || endpointText == model.endpoint?.absoluteString)
        if model.endpoint != nil {
          Button(L10n.Settings.MeconBackend.Endpoint.remove, role: .destructive) {
            Task {
              await model.removeEndpoint()
              endpointText = ""
            }
          }
        }
      } header: {
        Text(L10n.Settings.MeconBackend.Endpoint.header)
      } footer: {
        Text(L10n.Settings.MeconBackend.Endpoint.footer)
      }
      .themedRowBackground(theme)

      if model.endpoint != nil {
        Section {
          accountRows
        } header: {
          Text(L10n.Settings.MeconBackend.Account.header)
        }
        .themedRowBackground(theme)
      }

      if case .signedIn = model.state {
        Section {
          syncRow
          if let snapshot = model.snapshot {
            if snapshot.conversations.isEmpty {
              Text(L10n.Settings.MeconBackend.Conversations.empty)
                .foregroundStyle(.secondary)
            }
            ForEach(Self.byRecentActivity(snapshot.conversations)) { conversation in
              NavigationLink {
                MeconConversationView(model: model, conversationID: conversation.id)
              } label: {
                conversationRow(conversation)
              }
            }
          }
        } header: {
          Text(L10n.Settings.MeconBackend.Conversations.header)
        } footer: {
          Text(L10n.Settings.MeconBackend.Conversations.footer)
        }
        .themedRowBackground(theme)

        if let snapshot = model.snapshot, !snapshot.identities.isEmpty {
          Section {
            ForEach(snapshot.identities) { identity in
              LabeledContent(identity.displayName, value: Self.label(for: snapshot.role(of: identity)))
            }
          } header: {
            Text(L10n.Settings.MeconBackend.Identities.header)
          }
          .themedRowBackground(theme)
        }
      }

      if let errorText = model.errorText {
        Section {
          Text(errorText)
            .foregroundStyle(.red)
        }
        .themedRowBackground(theme)
      }
    }
    .themedCanvas(theme)
    .navigationTitle(L10n.Settings.MeconBackend.title)
    .navigationBarTitleDisplayMode(.inline)
    .task {
      await model.loadIfNeeded()
      if endpointText.isEmpty { endpointText = model.endpoint?.absoluteString ?? "" }
    }
  }

  @ViewBuilder
  private var accountRows: some View {
    switch model.state {
    case let .signedIn(session):
      Text(L10n.Settings.MeconBackend.signedIn(session.user.displayName))
      Button(L10n.Settings.MeconBackend.signOut, role: .destructive) {
        Task { await model.signOut() }
      }
    case let .awaitingApproval(expiresAt):
      Text(L10n.Settings.MeconBackend.awaiting(expiresAt.formatted(date: .omitted, time: .shortened)))
      Button(L10n.Settings.MeconBackend.cancel) {
        model.cancelSignIn()
      }
    case let .awaitingCode(expiresAt, attemptsLeft):
      Text(L10n.Settings.MeconBackend.Code.prompt(expiresAt.formatted(date: .omitted, time: .shortened)))
      TextField(L10n.Settings.MeconBackend.Code.placeholder, text: $code)
        .textContentType(.oneTimeCode)
        .textInputAutocapitalization(.characters)
        .autocorrectionDisabled()
        .font(.body.monospaced())
        .onSubmit { confirmCode() }
      if let attemptsLeft, model.errorText == nil {
        Text(L10n.Settings.MeconBackend.Code.attemptsLeft(attemptsLeft))
          .foregroundStyle(.secondary)
      } else {
        Text(L10n.Settings.MeconBackend.Code.hint)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Button(L10n.Settings.MeconBackend.Code.confirm) { confirmCode() }
        .disabled(MeconBackendModel.normalizedCode(code) == nil || model.isBusy)
      Button(L10n.Settings.MeconBackend.cancel) {
        code = ""
        model.cancelSignIn()
        Task { await model.signOut() }
      }
    case .noEndpoint, .signedOut, .ended:
      if case let .ended(reason) = model.state {
        Text(Self.message(for: reason))
          .foregroundStyle(.secondary)
      }
      TextField(L10n.Settings.MeconBackend.Email.placeholder, text: $email)
        .keyboardType(.emailAddress)
        .textContentType(.emailAddress)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      Button(L10n.Settings.MeconBackend.signIn) {
        model.signIn(email: email)
      }
      .disabled(email.isEmpty || model.isBusy)
    }
  }

  private func confirmCode() {
    guard MeconBackendModel.normalizedCode(code) != nil else { return }
    let typed = code
    Task {
      await model.confirm(code: typed)
      if case .signedIn = model.state { code = "" }
    }
  }

  @ViewBuilder
  private var syncRow: some View {
    switch model.syncStatus {
    case .connecting, nil:
      Text(L10n.Settings.MeconBackend.Sync.connecting).foregroundStyle(.secondary)
    case .live:
      Text(L10n.Settings.MeconBackend.Sync.live).foregroundStyle(.secondary)
    case .reconnecting:
      Text(L10n.Settings.MeconBackend.Sync.reconnecting).foregroundStyle(.secondary)
    case .reloading:
      Text(L10n.Settings.MeconBackend.Sync.reloading).foregroundStyle(.secondary)
    case .ended:
      Text(L10n.Settings.MeconBackend.Sync.stopped).foregroundStyle(.secondary)
      Button(L10n.Settings.MeconBackend.Sync.retry) {
        Task { await model.retrySync() }
      }
    }
  }

  private func conversationRow(_ conversation: MECONReaderAPI.Conversation) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(conversation.title)
      HStack {
        Text(conversation.lastActivityAt.date.formatted(date: .abbreviated, time: .shortened))
        if conversation.unreadCount > 0 {
          Text(L10n.Settings.MeconBackend.Conversations.unread(conversation.unreadCount))
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
    }
  }

  private static func byRecentActivity(_ conversations: [MECONReaderAPI.Conversation]) -> [MECONReaderAPI.Conversation] {
    conversations.sorted { $0.lastActivityAt.date > $1.lastActivityAt.date }
  }

  private static func label(for role: IdentityRole) -> String {
    switch role {
    case .primary: L10n.Settings.MeconBackend.Role.primary
    case .alternate: L10n.Settings.MeconBackend.Role.alternate
    case .receiveOnly: L10n.Settings.MeconBackend.Role.receiveOnly
    case .deviceAbsent: L10n.Settings.MeconBackend.Role.deviceAbsent
    }
  }

  private static func message(for reason: ReaderAccount.EndReason) -> String {
    switch reason {
    case .sessionExpired: L10n.Settings.MeconBackend.Ended.sessionExpired
    case .approvalLost: L10n.Settings.MeconBackend.Ended.approvalLost
    case .linkExpired: L10n.Settings.MeconBackend.Ended.linkExpired
    case .accessDenied: L10n.Settings.MeconBackend.Ended.accessDenied
    case .codeAttemptsExhausted: L10n.Settings.MeconBackend.Ended.codeAttemptsExhausted
    }
  }
}

#Preview {
  NavigationStack {
    MeconBackendView()
  }
}
