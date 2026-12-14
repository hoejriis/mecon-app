import Foundation

/// Switches for timing-sensitive checks that were unreliable on shared hosted CI simulators.
/// Each is listed with its reason in docs/Testing.md. A run sets one through xcodebuild's
/// `TEST_RUNNER_` environment prefix; the App Tests workflow sets only the animation-frame switch.
enum HostedCI {
  /// `MC1_SKIP_SEARCH_PRESERVATION=1`: skip typing a search query in the Settings
  /// navigation tests and expecting it to survive tab switches, resizes and disconnects.
  static var skipsSearchPreservation: Bool {
    ProcessInfo.processInfo.environment["MC1_SKIP_SEARCH_PRESERVATION"] == "1"
  }

  /// `MC1_SKIP_ANIMATION_FRAME_CHECKS=1`: skip the suites that sample intermediate
  /// animation frames (keyboard transitions, the animated bottom inset).
  static var skipsAnimationFrameChecks: Bool {
    ProcessInfo.processInfo.environment["MC1_SKIP_ANIMATION_FRAME_CHECKS"] == "1"
  }
}
