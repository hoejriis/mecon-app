import MECONReaderAPI
import SwiftUI

/// Settings page for the optional MECON Backend: the endpoint, and sign-in by e-mailed link.
struct MeconBackendView: View {
  @Environment(\.appTheme) private var theme
  @State private var model = MeconBackendModel.shared
  @State private var endpointText = ""
  @State private var email = ""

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

  private static func message(for reason: ReaderAccount.EndReason) -> String {
    switch reason {
    case .sessionExpired: L10n.Settings.MeconBackend.Ended.sessionExpired
    case .approvalLost: L10n.Settings.MeconBackend.Ended.approvalLost
    case .linkExpired: L10n.Settings.MeconBackend.Ended.linkExpired
    case .accessDenied: L10n.Settings.MeconBackend.Ended.accessDenied
    }
  }
}

#Preview {
  NavigationStack {
    MeconBackendView()
  }
}
