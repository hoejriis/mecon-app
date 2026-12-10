import MC1Services
import MECONReaderAPI
import SwiftUI

/// The composer of a MECON Backend conversation. It sends only as the conversation's own
/// identity, and only after showing the path the send takes. With the chat send
/// extensions it shows the byte budget and the region scope; it never widens the scope
/// without asking.
struct BackendComposer: View {
  private typealias Strings = L10n.Chats.Chats.Backend.Send
  @Environment(\.appState) private var appState
  let model: MeconBackendModel
  let conversation: MECONReaderAPI.Conversation

  @State private var text = ""
  @State private var scopeID: String?
  @State private var options: SendOptions?
  @State private var optionsFailed = false
  @State private var widerScope: RegionScope?

  private var identity: Identity? {
    model.snapshot?.identities.first { $0.id == conversation.identityID }
  }

  private var route: BackendSendRoute {
    let capabilities = model.capabilities
    return BackendSendRoute.decide(
      identity: identity,
      canSend: capabilities?.isAvailable(.send) == true,
      hasExtensions: capabilities?.isAvailable(.sendExtensions) == true,
      options: options,
      companionPublicKey: appState.connectedDevice?.publicKey
    )
  }

  /// Reload the options when the identity, the target or the chosen scope changes.
  private var optionsKey: String {
    [conversation.identityID, conversation.target.kind.rawValue, conversation.target.id, scopeID ?? ""]
      .joined(separator: "\u{0}")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      switch route {
      case let .backend(options):
        composer(options)
      case .direct:
        note(Strings.Route.direct, systemImage: "antenna.radiowaves.left.and.right")
      case .pending:
        note(optionsFailed ? Strings.optionsError : Strings.Route.pending, systemImage: "hourglass")
      case let .unavailable(reason):
        note(Self.text(for: reason), systemImage: "lock")
      }
    }
    .task(id: optionsKey) { await loadOptions() }
    .confirmationDialog(Strings.Wider.title, isPresented: isAskingWider, titleVisibility: .visible,
                        presenting: widerScope) { scope in
      Button(Strings.Wider.confirm(scope.label)) { scopeID = scope.id }
    } message: { scope in
      Text(Strings.Wider.message(scope.label))
    }
  }

  private var isAskingWider: Binding<Bool> {
    Binding(get: { widerScope != nil }, set: { if !$0 { widerScope = nil } })
  }

  private func composer(_ options: SendOptions?) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Label(Strings.Route.backend, systemImage: "cloud")
        Spacer()
        if let options, options.scopes.count > 1 {
          scopeMenu(options)
        } else if let scope = options?.scopes.first(where: { $0.id == options?.scopeID }) ?? options?.defaultScope {
          Text(Strings.scope(scope.label))
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)

      HStack(alignment: .bottom, spacing: 8) {
        TextField(Strings.placeholder, text: $text, axis: .vertical)
          .lineLimit(1...5)
          .textFieldStyle(.roundedBorder)
        Button(Strings.button, systemImage: "arrow.up.circle.fill") { send(options) }
          .labelStyle(.iconOnly)
          .font(.title2)
          .disabled(!canSend(options))
      }

      bytes(options)
        .font(.caption2)
        .monospacedDigit()
    }
  }

  @ViewBuilder
  private func bytes(_ options: SendOptions?) -> some View {
    if let budget = options?.budget {
      let left = budget.remaining(for: text)
      Text(Strings.bytesLeft(left))
        .foregroundStyle(left < 0 ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
    } else {
      Text(Strings.bytesUsed(text.utf8.count))
        .foregroundStyle(.secondary)
    }
  }

  private func scopeMenu(_ options: SendOptions) -> some View {
    let current = options.scopes.first { $0.id == options.scopeID } ?? options.defaultScope
    return Menu(Strings.scope(current?.label ?? "")) {
      ForEach(options.scopes.sorted { $0.breadth < $1.breadth }, id: \.id) { scope in
        Button(scope.label) {
          // Narrower or the default: at once. Wider: only after the user confirms.
          if scope.widerThanDefault { widerScope = scope } else { scopeID = scope.id }
        }
      }
    }
  }

  private func canSend(_ options: SendOptions?) -> Bool {
    guard !text.isEmpty else { return false }
    guard let budget = options?.budget else { return true }
    return budget.fits(text)
  }

  private func send(_ options: SendOptions?) {
    guard canSend(options) else { return }
    // The scope the options were read for, never another one.
    model.send(text: text, conversationID: conversation.id, scopeID: options?.scopeID)
    text = ""
  }

  private func loadOptions() async {
    optionsFailed = false
    do {
      options = try await model.sendOptions(conversationID: conversation.id, scopeID: scopeID)
    } catch is CancellationError {
      return
    } catch {
      options = nil
      optionsFailed = true
    }
  }

  private func note(_ text: String, systemImage: String) -> some View {
    Label(text, systemImage: systemImage)
      .font(.footnote)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity)
  }

  static func text(for reason: BackendSendRoute.Reason) -> String {
    switch reason {
    case .noIdentity: Strings.Unavailable.noIdentity
    case .notOffered: Strings.Unavailable.notOffered
    case .receiveOnly: Strings.Unavailable.receiveOnly
    case .deviceAbsent: Strings.Unavailable.deviceAbsent
    case let .backendUnavailable(code?): Strings.Unavailable.backendReason(code)
    case .backendUnavailable(nil): Strings.Unavailable.backend
    }
  }
}

/// How one send's state reads.
extension BackendOutgoing {
  private typealias Strings = L10n.Chats.Chats.Backend.Send

  var statusText: String {
    switch phase {
    case .submitting: return Strings.Status.submitting
    case .notConfirmed: return Strings.Status.notConfirmed
    case let .refused(refusal): return Self.text(for: refusal)
    case let .accepted(attempt):
      switch attempt.status.shown(for: targetKind) {
      case .queued: return Strings.Status.queued
      case .dutyHeld: return Strings.Status.held
      case .transmitted: return Strings.Status.transmitted
      case .acked: return Strings.Status.acked
      case .timedOut: return Strings.Status.timedOut
      case .failed:
        guard let code = attempt.statusEvidence.reasonCode else { return Strings.Status.failed }
        return "\(Strings.Status.failed) (\(code))"
      case .unknown: return Strings.Status.unknown
      }
    }
  }

  static func text(for refusal: Refusal) -> String {
    switch refusal {
    case let .overBudget(used?, max?): Strings.Refused.tooLongBytes(used, max)
    case .overBudget: Strings.Refused.tooLong
    case .notAllowed: Strings.Refused.notAllowed
    case .rateLimited: Strings.Refused.rateLimited
    case .conflict: Strings.Refused.conflict
    case .signedOut: Strings.Refused.signedOut
    case .other: Strings.Refused.other
    }
  }
}
