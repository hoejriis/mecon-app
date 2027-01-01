import Foundation
import MECONReaderAPI

/// A Backend error reduced to what may be shared: its type, the contract's error code and the
/// request id. Never its message or any associated text.
struct BackendErrorSummary: Equatable {
  var kind: String
  var code: String?
  var requestID: String?
  var at: Date

  init(_ error: ReaderAPIError, at: Date = .now) {
    let (kind, body): (String, APIErrorBody?) = switch error {
    case let .unauthenticated(body): ("unauthenticated", body)
    case let .forbidden(body): ("forbidden", body)
    case let .notFound(body): ("not_found", body)
    case let .gone(body): ("gone", body)
    case let .conflict(body): ("conflict", body)
    case let .invalidRequest(body): ("invalid_request", body)
    case let .overBudget(_, _, body): ("over_budget", body)
    case let .rateLimited(_, body): ("rate_limited", body)
    case let .server(status, body): ("server_\(status)", body)
    case let .unexpectedStatus(status, body): ("unexpected_status_\(status)", body)
    case .decoding: ("decoding", nil)
    case .unsupportedOperation: ("unsupported_operation", nil)
    case .invalidArgument: ("invalid_argument", nil)
    case .timeout: ("timeout", nil)
    case .transport: ("transport", nil)
    case .insecureBaseURL: ("insecure_base_url", nil)
    case let .limitExceeded(limit): ("limit_exceeded_\(limit.rawValue)", nil)
    }
    self.kind = kind
    // The Backend's strings are not trusted: only identifier-shaped values are kept.
    code = body.flatMap { MeconDiagnostics.identifier($0.code) }
    requestID = body.flatMap { MeconDiagnostics.identifier($0.requestID) }
    self.at = at
  }

  init(end: SyncEnd, at: Date = .now) {
    switch end {
    case let .failed(error):
      self.init(error, at: at)
    case .signedOut:
      self.init(kind: "signed_out", at: at)
    case .revoked:
      self.init(kind: "revoked", at: at)
    case .accountChanged:
      self.init(kind: "account_changed", at: at)
    }
  }

  private init(kind: String, at: Date) {
    self.kind = kind
    self.at = at
  }
}

/// The "Backend" section of the diagnostics export. It holds states, counts and identifiers only:
/// no message text, names, addresses, tokens or cookies.
@MainActor
enum MeconDiagnostics {
  /// The section for the app's own account and coverage service.
  static func section(appState: AppState) async -> String {
    let model = MeconBackendModel.shared
    await model.loadIfNeeded()
    // Another caller's restore may still be reading the session (at most 5 s): until it ends,
    // the section would say "no Backend".
    for _ in 0..<50 where !model.hasRestored {
      try? await Task.sleep(for: .milliseconds(100))
    }
    // The export reads the log after this section: the lines still on their way are saved first.
    await MeconLog.sink.flush()
    // The coverage service's state as it stands: an export must not start an upload.
    return section(model: model, coverage: appState.coverage)
  }

  static func section(model: MeconBackendModel, coverage: CoverageService?, bundle: Bundle = .main) -> String {
    var lines = [
      "=== Backend ===",
      "Build: \(BuildIdentity.current(model: model, bundle: bundle).line)",
      "Endpoint host: \(model.endpoint?.host ?? "none")",
      "State: \(describe(model.state))",
      "Offline: \(model.isOffline)",
      "Sync: \(describe(model.syncStatus))",
      "Contract (app): \(ReaderContract.version)",
    ]
    if let capabilities = model.capabilities {
      lines.append("Contract (Backend): \(identifier(capabilities.contractVersion) ?? "unreadable")")
      // Only the names this app knows: the Backend's other keys are not copied.
      let states = Capability.allCases.map { "\($0.rawValue)=\(capabilities.state($0).rawValue)" }
      lines.append("Capabilities: \(states.joined(separator: ", "))")
    } else {
      lines.append("Capabilities: unavailable")
    }
    lines.append("Push registration: \(model.nativePush.diagnosticState)")
    if let coverage {
      lines.append(
        "Coverage: mode=\(coverage.mode.rawValue), consent=\(coverage.consent), "
          + "location=\(coverage.locationAuthorized), no credential=\(coverage.noCredential), "
          + "setup failed=\(coverage.setupFailed), purge failed=\(coverage.purgeFailed)"
      )
      lines.append("Coverage outbox: queued=\(coverage.queued), failed=\(coverage.failedCount)")
    } else {
      lines.append("Coverage: unavailable")
    }
    lines.append("Sends: total=\(model.outgoing.count), open=\(model.outgoing.count(where: \.isOpen)), "
      + "offline in progress=\(model.offlineSending.count)")
    lines.append("Writes: total=\(model.writes.count), open=\(model.writes.count(where: \.isOpen))")
    lines.append("Last sync error: \(describe(model.lastSyncError))")
    let work = MeconWorkLog.current.entries
    lines.append("Recent requests and sync steps (oldest first): \(work.count)")
    lines += work.map(\.line)
    return lines.joined(separator: "\n")
  }

  /// `value` when it looks like an identifier (a code, a request id, a version), else nil.
  nonisolated static func identifier(_ value: String) -> String? {
    LogIdentifier.filter(value)
  }

  private static func describe(_ error: BackendErrorSummary?) -> String {
    guard let error else { return "none" }
    return "type=\(error.kind), code=\(error.code ?? "none"), request id=\(error.requestID ?? "none"), "
      + "at=\(timestamp(error.at))"
  }

  static func describe(_ state: ReaderAccount.State) -> String {
    switch state {
    case .noEndpoint: "no endpoint"
    case .signedOut: "signed out"
    case .awaitingApproval: "awaiting approval"
    case .awaitingCode: "awaiting code"
    case .signedIn: "signed in"
    case let .ended(reason):
      switch reason {
      case .sessionExpired: "ended: session expired"
      case .revoked: "ended: revoked"
      case .approvalLost: "ended: approval lost"
      case .linkExpired: "ended: link expired"
      case .codeAttemptsExhausted: "ended: code attempts exhausted"
      case let .accessDenied(code): "ended: access denied (\(code.flatMap(identifier) ?? "no code"))"
      }
    }
  }

  private static func describe(_ status: SyncStatus?) -> String {
    switch status {
    case nil: "none"
    case .connecting: "connecting"
    case .loading: "loading"
    case let .live(since): "live since \(timestamp(since))"
    case let .reconnecting(attempt, lastSyncedAt):
      "reconnecting (attempt \(attempt), last synced \(lastSyncedAt.map(timestamp) ?? "never"))"
    case .reloading: "reloading"
    case let .ended(end): "ended: \(BackendErrorSummary(end: end).kind)"
    }
  }

  private static func timestamp(_ date: Date) -> String {
    date.formatted(.iso8601)
  }
}
