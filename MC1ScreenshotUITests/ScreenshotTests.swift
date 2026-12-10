import XCTest

/// Captures the demo screenshots for the project's public page. It launches the app in
/// `-screenshotMode`, which serves the simulator's synthetic demo data (no real names, keys,
/// places or messages), and attaches one PNG per screen and appearance with a stable name.
///
/// It lives in its own target, outside the `MC1` scheme's test list, so the App Test Suite never
/// runs it. Run it with `.github/workflows/screenshots.yml` (scheme `MC1Screenshots`).
@MainActor
final class ScreenshotTests: XCTestCase {
  private static let timeout: TimeInterval = 30
  /// Time for map tiles and list animations to settle before the capture.
  private static let settle: TimeInterval = 6

  override func setUp() {
    continueAfterFailure = false
  }

  func testCaptureLight() throws {
    try captureAll(appearance: .light, suffix: "light")
  }

  func testCaptureDark() throws {
    try captureAll(appearance: .dark, suffix: "dark")
  }

  private func captureAll(appearance: XCUIDevice.Appearance, suffix: String) throws {
    XCUIDevice.shared.appearance = appearance
    let app = XCUIApplication()
    // The launch argument sets the app's appearance directly; XCUIDevice.appearance alone left
    // the app in light mode on the hosted simulator.
    let style = appearance == .dark ? "Dark" : "Light"
    app.launchArguments = [
      "-screenshotMode", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-AppleInterfaceStyle", style
    ]
    // Permission prompts (notifications, location, Bluetooth) would cover the screen.
    addUIInterruptionMonitor(withDescription: "System alert") { alert in
      for label in ["Allow While Using App", "Allow", "OK", "Don’t Allow", "Don't Allow"] where alert.buttons[label].exists {
        alert.buttons[label].tap()
        return true
      }
      return false
    }
    app.launch()

    let tabBar = app.tabBars.firstMatch
    XCTAssertTrue(tabBar.waitForExistence(timeout: Self.timeout), "tab bar never appeared")

    // Chats list.
    tabBar.buttons["Chats"].tap()
    let alice = app.staticTexts["Alice Chen"].firstMatch
    XCTAssertTrue(alice.waitForExistence(timeout: Self.timeout), "demo conversations never appeared")
    capture(app, name: "chats-\(suffix)")

    // A conversation with the composer.
    alice.tap()
    let composer = app.textViews.firstMatch
    XCTAssertTrue(composer.waitForExistence(timeout: Self.timeout), "composer never appeared")
    capture(app, name: "conversation-\(suffix)")
    app.navigationBars.buttons.firstMatch.tap()

    // Map.
    tabBar.buttons["Map"].tap()
    capture(app, name: "map-\(suffix)")

    // Settings, then the MECON Backend page.
    tabBar.buttons["Settings"].tap()
    let backend = app.staticTexts["MECON Backend"].firstMatch
    var swipes = 0
    while !backend.exists || !backend.isHittable, swipes < 8 {
      app.swipeUp()
      swipes += 1
    }
    XCTAssertTrue(backend.waitForExistence(timeout: Self.timeout), "MECON Backend row not found")
    backend.tap()
    XCTAssertTrue(app.navigationBars["MECON Backend"].waitForExistence(timeout: Self.timeout))
    capture(app, name: "backend-\(suffix)")
  }

  private func capture(_ app: XCUIApplication, name: String) {
    Thread.sleep(forTimeInterval: Self.settle)
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
