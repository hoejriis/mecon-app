import Foundation
import MECONReaderAPI

/// What the owner of a build is running, as one line: "version (build, sha) · contract X · host".
/// Shown in the Settings footer and written into the diagnostics export, so an acceptance step
/// can start by confirming it.
struct BuildIdentity: Equatable {
  /// The Info.plist key the TestFlight build stamps with the tagged commit (`MECON_COMMIT`).
  static let commitKey = "MECONCommit"

  var version: String
  var build: String
  var commit: String
  var contract: String
  /// The configured Backend's host with its account state, for example "mecon.cloud (signed in)";
  /// nil when no Backend is configured.
  var host: String?

  /// - Parameter commit: as read from Info.plist; anything but a hex SHA reads as "dev".
  init(version: String, build: String, commit: String?, contract: String = ReaderContract.version, host: String?) {
    self.version = version
    self.build = build
    let sha = commit ?? ""
    self.commit = sha.count >= 4 && sha.allSatisfy(\.isHexDigit) ? String(sha.prefix(8)) : "dev"
    self.contract = contract
    self.host = host
  }

  var line: String {
    "\(version) (\(build), \(commit)) · contract \(contract) · \(host ?? "no Backend")"
  }

  @MainActor
  static func current(model: MeconBackendModel, bundle: Bundle = .main) -> BuildIdentity {
    let host = backend(host: model.endpoint?.host, state: model.state, isOffline: model.isOffline)
    return BuildIdentity(
      version: bundle.appVersion,
      build: bundle.appBuild,
      commit: bundle.object(forInfoDictionaryKey: commitKey) as? String,
      host: host
    )
  }

  /// The Backend part of the line. A configured Backend is always named, with its state, so a
  /// stored session opened offline does not read as "no Backend".
  static func backend(host: String?, state: ReaderAccount.State, isOffline: Bool) -> String? {
    guard let host, !host.isEmpty else { return nil }
    let label = switch state {
    case .noEndpoint: "not configured"
    case .signedIn: isOffline ? "offline" : "signed in"
    case .awaitingApproval, .awaitingCode: "signing in"
    case .signedOut, .ended: isOffline ? "offline" : "signed out"
    }
    return "\(host) (\(label))"
  }
}
