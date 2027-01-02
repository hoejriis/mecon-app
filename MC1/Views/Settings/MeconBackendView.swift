import MECONReaderAPI
import SwiftUI

/// Settings page for the optional MECON Backend: how the app connects (joining a Deployment
/// from an invitation, or one self-hosted endpoint), and sign-in by e-mailed link.
struct MeconBackendView: View {
  enum Mode: Hashable {
    case join
    case single
  }

  @Environment(\.appTheme) private var theme
  @State private var model: MeconBackendModel
  @State private var join: DeploymentJoin
  @State private var mode: Mode = .join
  @State private var scanning = false
  @State private var endpointText = ""
  @State private var email = ""
  @State private var code = ""

  /// - Parameters:
  ///   - model: the app's shared model; tests pass their own.
  ///   - join: the join flow over `model`; by default the app's own for the shared model.
  init(model: MeconBackendModel = .shared, join: DeploymentJoin? = nil) {
    _model = State(initialValue: model)
    _join = State(initialValue: join ?? (model === MeconBackendModel.shared ? .shared : DeploymentJoin(model: model)))
    _mode = State(initialValue: Self.mode(for: model))
  }

  /// The mode that shows the model's current account: single for a typed endpoint, else join.
  private static func mode(for model: MeconBackendModel) -> Mode {
    model.discovery == nil && model.endpoint != nil ? .single : .join
  }

  var body: some View {
    List {
      // One section, so the account and its conversations stay near the top of the page.
      Section {
        Picker(L10n.Settings.MeconBackend.Mode.header, selection: $mode) {
          Text(L10n.Settings.MeconBackend.Mode.join).tag(Mode.join)
          Text(L10n.Settings.MeconBackend.Mode.single).tag(Mode.single)
        }
        .pickerStyle(.menu)
        // Leave the Deployment first; a typed endpoint never mixes with a joined one.
        .disabled(join.phase != .idle)
        .meconIdentifier(.backendMode)
        switch mode {
        case .join: joinRows
        case .single: endpointRows
        }
      } header: {
        Text(L10n.Settings.MeconBackend.Mode.header)
      } footer: {
        Text(connectionFooter)
      }
      .themedRowBackground(theme)

      if showsAccount {
        Section {
          accountRows
        } header: {
          Text(L10n.Settings.MeconBackend.Account.header)
        }
        .themedRowBackground(theme)
      }

      if showsAccount {
        MeconBackendOffersSection(model: model)
        conversationSections
      }

      if let errorText = model.errorText {
        Section {
          Text(errorText)
            .foregroundStyle(.red)
            .meconIdentifier(.backendError)
        }
        .themedRowBackground(theme)
      }
    }
    .themedCanvas(theme)
    .navigationTitle(L10n.Settings.MeconBackend.title)
    .navigationBarTitleDisplayMode(.inline)
    .sheet(isPresented: $scanning) {
      InvitationScannerView { payload in
        scanning = false
        Task { await join.join(text: payload) }
      } onCancel: {
        scanning = false
      }
    }
    .onChange(of: join.phase) { _, phase in
      // A universal link can join while the page shows the single endpoint.
      if phase != .idle { mode = .join }
    }
    .task(id: model.offersScope) {
      await model.loadOffers()
    }
    .task {
      await model.loadIfNeeded()
      // Show the loaded account at once; resuming a joined Deployment can take a while.
      if endpointText.isEmpty { endpointText = model.endpoint?.absoluteString ?? "" }
      mode = Self.mode(for: model)
      await join.resumeIfEnrolled()
      mode = Self.mode(for: model)
    }
  }

  /// The account of the mode shown: the joined Deployment's, or the typed endpoint's.
  private var showsAccount: Bool {
    model.endpoint != nil && (mode == .join) == (model.discovery != nil)
  }

  /// What the two choices mean until there is an account; then what the chosen one does.
  private var connectionFooter: String {
    guard model.endpoint != nil || join.phase != .idle else { return L10n.Settings.MeconBackend.Mode.footer }
    return mode == .join ? L10n.Settings.MeconBackend.Join.footer : L10n.Settings.MeconBackend.Endpoint.footer
  }

  @ViewBuilder
  private var joinRows: some View {
    switch join.phase {
    case .idle:
      Button(L10n.Settings.MeconBackend.Join.scan, systemImage: "qrcode.viewfinder") {
        scanning = true
      }
      .meconIdentifier(.backendScan)
      Button(L10n.Settings.MeconBackend.Join.paste, systemImage: "doc.on.clipboard") {
        let text = UIPasteboard.general.string ?? ""
        Task { await join.join(text: text) }
      }
      .meconIdentifier(.backendPaste)
    case .joining:
      Text(L10n.Settings.MeconBackend.Join.joining).foregroundStyle(.secondary)
        .meconIdentifier(.backendJoining)
    case let .joined(deployment):
      Text(L10n.Settings.MeconBackend.Join.joined(deployment))
        .font(.footnote.monospaced())
        .meconIdentifier(.backendJoined)
      if let endpoint = model.discovery?.endpoint {
        Text(L10n.Settings.MeconBackend.Join.endpoint(endpoint.origin)).foregroundStyle(.secondary)
          .meconIdentifier(.backendJoinedEndpoint)
      } else {
        Text(L10n.Settings.MeconBackend.Join.searching).foregroundStyle(.secondary)
          .meconIdentifier(.backendSearching)
      }
      Button(L10n.Settings.MeconBackend.Join.leave, role: .destructive) {
        Task { await join.leave() }
      }
      .meconIdentifier(.backendLeave)
    }
    if let errorText = join.errorText {
      Text(errorText).foregroundStyle(.red)
        .meconIdentifier(.backendJoinError)
    }
  }

  @ViewBuilder
  private var endpointRows: some View {
    TextField(L10n.Settings.MeconBackend.Endpoint.placeholder, text: $endpointText)
      .keyboardType(.URL)
      .textContentType(.URL)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .meconIdentifier(.backendEndpoint)
    Button(L10n.Settings.MeconBackend.Endpoint.save) {
      Task { await model.useEndpoint(endpointText) }
    }
    .disabled(endpointText.isEmpty || model.isBusy || endpointText == model.endpoint?.absoluteString)
    .meconIdentifier(.backendEndpointSave)
    if model.endpoint != nil {
      Button(L10n.Settings.MeconBackend.Endpoint.remove, role: .destructive) {
        Task {
          await model.removeEndpoint()
          endpointText = ""
        }
      }
      .meconIdentifier(.backendEndpointRemove)
    }
  }

  @ViewBuilder
  private var conversationSections: some View {
    if case .signedIn = model.state {
      Section {
        syncRow
        if let snapshot = model.snapshot {
          if snapshot.conversations.isEmpty {
            Text(L10n.Settings.MeconBackend.Conversations.empty)
              .foregroundStyle(.secondary)
              .meconIdentifier(.backendNoConversations)
          }
          ForEach(Self.byRecentActivity(snapshot.conversations)) { conversation in
            NavigationLink {
              MeconConversationView(model: model, conversationID: conversation.id)
            } label: {
              conversationRow(conversation)
            }
            .meconIdentifier(.backendConversation)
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
              .meconIdentifier(.backendIdentity)
          }
        } header: {
          Text(L10n.Settings.MeconBackend.Identities.header)
        }
        .themedRowBackground(theme)

        Section {
          ForEach(snapshot.identities) { identity in
            NavigationLink {
              MeconBackendContactsView(model: model, identityID: identity.id)
            } label: {
              writesLink(L10n.Settings.MeconBackend.Writes.contacts, identity: identity)
            }
            .meconIdentifier(.backendContacts)
            NavigationLink {
              MeconBackendChannelsView(model: model, identityID: identity.id)
            } label: {
              writesLink(L10n.Settings.MeconBackend.Writes.channels, identity: identity)
            }
            .meconIdentifier(.backendChannels)
          }
        } header: {
          Text(L10n.Settings.MeconBackend.Writes.header)
        } footer: {
          Text(model.offersWrites ? L10n.Settings.MeconBackend.Writes.footer : L10n.Settings.MeconBackend.Writes.notOffered)
        }
        .themedRowBackground(theme)
      }

      if let snapshot = model.snapshot, !snapshot.devices.isEmpty {
        Section {
          ForEach(snapshot.devices, id: \.id) { device in
            LabeledContent(device.label, value: device.role.text)
              .meconIdentifier(.backendDevice, item: device.id)
          }
        } header: {
          Text(L10n.Settings.MeconBackend.Devices.header)
        }
        .themedRowBackground(theme)
      }
    }
  }

  @ViewBuilder
  private var accountRows: some View {
    if model.isOffline {
      Text(L10n.Settings.MeconBackend.Sync.offline)
        .foregroundStyle(.secondary)
        .meconIdentifier(.backendOffline)
    }
    switch model.state {
    case let .signedIn(session):
      Text(L10n.Settings.MeconBackend.signedIn(session.user.displayName))
        .meconIdentifier(.backendSignedIn)
      Button(L10n.Settings.MeconBackend.signOut, role: .destructive) {
        Task { await model.signOut() }
      }
      .meconIdentifier(.backendSignOut)
    case let .awaitingApproval(expiresAt):
      Text(L10n.Settings.MeconBackend.awaiting(expiresAt.formatted(date: .omitted, time: .shortened)))
        .meconIdentifier(.backendAwaitingApproval)
      Button(L10n.Settings.MeconBackend.cancel) {
        model.cancelSignIn()
      }
      .meconIdentifier(.backendApprovalCancel)
    case let .awaitingCode(expiresAt, attemptsLeft):
      Text(L10n.Settings.MeconBackend.Code.prompt(expiresAt.formatted(date: .omitted, time: .shortened)))
        .meconIdentifier(.backendCodePrompt)
      TextField(L10n.Settings.MeconBackend.Code.placeholder, text: $code)
        .textContentType(.oneTimeCode)
        .textInputAutocapitalization(.characters)
        .autocorrectionDisabled()
        .meconIdentifier(.backendCode)
        .font(.body.monospaced())
        .onSubmit { confirmCode() }
      if let attemptsLeft, model.errorText == nil {
        Text(L10n.Settings.MeconBackend.Code.attemptsLeft(attemptsLeft))
          .foregroundStyle(.secondary)
          .meconIdentifier(.backendCodeAttemptsLeft)
      } else {
        Text(L10n.Settings.MeconBackend.Code.hint)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Button(L10n.Settings.MeconBackend.Code.confirm) { confirmCode() }
        .disabled(MeconBackendModel.normalizedCode(code) == nil || model.isBusy)
        .meconIdentifier(.backendCodeConfirm)
      Button(L10n.Settings.MeconBackend.cancel) {
        code = ""
        model.cancelSignIn()
        Task { await model.signOut() }
      }
      .meconIdentifier(.backendCodeCancel)
    case .noEndpoint, .signedOut, .ended:
      if case let .ended(reason) = model.state {
        Text(Self.message(for: reason))
          .foregroundStyle(.secondary)
          .meconIdentifier(.backendEnded)
      }
      TextField(L10n.Settings.MeconBackend.Email.placeholder, text: $email)
        .keyboardType(.emailAddress)
        .textContentType(.emailAddress)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .meconIdentifier(.backendEmail)
      Button(L10n.Settings.MeconBackend.signIn) {
        model.signIn(email: email)
      }
      .disabled(email.isEmpty || model.isBusy)
      .meconIdentifier(.backendSignIn)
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
      syncText(L10n.Settings.MeconBackend.Sync.connecting)
    case .loading:
      syncText(L10n.Settings.MeconBackend.Sync.loading)
    case .live:
      syncText(L10n.Settings.MeconBackend.Sync.live)
    case .reconnecting:
      syncText(L10n.Settings.MeconBackend.Sync.reconnecting)
    case .reloading:
      syncText(L10n.Settings.MeconBackend.Sync.reloading)
    case .ended:
      syncText(L10n.Settings.MeconBackend.Sync.stopped)
      Button(L10n.Settings.MeconBackend.Sync.retry) {
        Task { await model.retrySync() }
      }
      .meconIdentifier(.backendSyncRetry)
    }
  }

  private func syncText(_ text: String) -> some View {
    Text(text)
      .foregroundStyle(.secondary)
      .meconIdentifier(.backendSync)
  }

  private func writesLink(_ title: String, identity: Identity) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
      Text(identity.displayName)
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private func conversationRow(_ conversation: MECONReaderAPI.Conversation) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(conversation.title)
      HStack {
        Text(conversation.lastActivityAt.date.formatted(date: .abbreviated, time: .shortened))
        if conversation.unreadCount > 0 {
          Text(Self.unreadText(conversation))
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

  /// A conversation's unread count; a count the Backend capped reads as "N+ unread".
  static func unreadText(_ conversation: MECONReaderAPI.Conversation) -> String {
    let strings = L10n.Settings.MeconBackend.Conversations.self
    return conversation.unreadCountCapped ? strings.unreadCapped(conversation.unreadCount) : strings.unread(conversation.unreadCount)
  }

  private static func message(for reason: ReaderAccount.EndReason) -> String {
    switch reason {
    case .sessionExpired: L10n.Settings.MeconBackend.Ended.sessionExpired
    case .revoked: L10n.Settings.MeconBackend.Ended.revoked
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
