import Foundation

/// Switches for checks that are unreliable on the hosted CI simulator. Each is listed with
/// its reason in docs/Testing.md. The App Tests workflow sets them through xcodebuild's
/// `TEST_RUNNER_` environment prefix; a local run leaves them off.
enum HostedCI {
  /// `MC1_SKIP_SEARCH_PRESERVATION=1`: skip typing a search query in the Settings
  /// navigation tests and expecting it to survive tab switches, resizes and disconnects.
  /// Issue #36 tracks whether the query is really lost.
  static var skipsSearchPreservation: Bool {
    ProcessInfo.processInfo.environment["MC1_SKIP_SEARCH_PRESERVATION"] == "1"
  }

  /// `MC1_SKIP_ANIMATION_FRAME_CHECKS=1`: skip the suites that sample intermediate
  /// animation frames (keyboard transitions, the animated bottom inset). Hosted CI is the
  /// only CI, so they run nowhere automatically until Issue #40 brings them back.
  static var skipsAnimationFrameChecks: Bool {
    ProcessInfo.processInfo.environment["MC1_SKIP_ANIMATION_FRAME_CHECKS"] == "1"
  }
}
