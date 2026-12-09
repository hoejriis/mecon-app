import Foundation

/// Switches for checks that are unreliable on the hosted CI simulator. Each is listed with
/// its reason in docs/Testing.md. The App Tests workflow sets them through xcodebuild's
/// `TEST_RUNNER_` environment prefix; a local run leaves them off.
enum HostedCI {
  /// `MC1_SKIP_SEARCH_PRESERVATION=1`: skip typing a search query in the Settings
  /// navigation tests and expecting it to survive tab switches, resizes and disconnects.
  static var skipsSearchPreservation: Bool {
    ProcessInfo.processInfo.environment["MC1_SKIP_SEARCH_PRESERVATION"] == "1"
  }
}
