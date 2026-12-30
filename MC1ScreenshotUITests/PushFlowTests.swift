import XCTest

/// Pushes into the running app from `scripts/push_flow.sh`: a visible one with `simctl push`,
/// and a refresh the app hands to its own delegate. The test cannot run `simctl` itself, so the
/// two take turns through files in the script's folder.
/// Skipped without the script, so the screenshot workflow is unaffected.
@MainActor
final class PushFlowTests: XCTestCase {
  private static let timeout: TimeInterval = 30
  /// The script waits up to a minute for the handler's outcome line.
  private static let pushTimeout: TimeInterval = 90

  override func setUp() {
    continueAfterFailure = false
  }

  func testPushRefreshesTheConversation() throws {
    guard let folder = ProcessInfo.processInfo.environment["PUSH_FLOW_DIR"] else {
      throw XCTSkip("run with scripts/push_flow.sh")
    }
    let files = URL(filePath: folder)
    let app = XCUIApplication()
    app.launchArguments = [
      "-screenshotMode", "--push-flow", folder, "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
    ]
    app.launch()

    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    // By position, not by title: the prompt is in the simulator's language, and Allow is the second button.
    let allow = springboard.alerts.buttons.element(boundBy: 1)
    XCTAssertTrue(allow.waitForExistence(timeout: Self.timeout), "no notification permission prompt")
    allow.tap()

    let row = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS 'Maya Okafor' AND label CONTAINS '(Backend)'")).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: Self.timeout), "no Backend conversation in Chats")
    row.tap()
    let before = message(app, "Are we still meeting")
    XCTAssertTrue(before.waitForExistence(timeout: Self.timeout), "the conversation showed no history")
    let arrived = message(app, "Arrived with a push.")
    XCTAssertFalse(arrived.exists, "the new message is there before the push")

    // In the foreground a live account ignores a push, so it goes to the background.
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(
      app.wait(for: .runningBackground, timeout: Self.timeout) || app.state == .runningBackgroundSuspended,
      "the app did not leave the foreground"
    )
    try Data().write(to: files.appending(path: "ready"))

    let banner = springboard.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS 'New message'")).firstMatch
    XCTAssertTrue(banner.waitForExistence(timeout: Self.pushTimeout), "the visible push showed no banner")

    let pushed = files.appending(path: "pushed")
    let deadline = Date().addingTimeInterval(Self.pushTimeout)
    while !FileManager.default.fileExists(atPath: pushed.path), Date() < deadline {
      Thread.sleep(forTimeInterval: 0.5)
    }
    let log = try String(contentsOf: pushed, encoding: .utf8)
    XCTAssertTrue(
      log.contains("push fetch result=refreshed conversation=conv_demo_1"),
      "no refreshed outcome line; the push lines were:\n\(log)"
    )

    app.activate()
    XCTAssertTrue(arrived.waitForExistence(timeout: Self.timeout), "the conversation did not show the new message")
  }

  private func message(_ app: XCUIApplication, _ text: String) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
  }
}
