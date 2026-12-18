import XCTest

/// Captures the demo screenshots for the project's public page. It launches the app in
/// `-screenshotMode`, which serves the simulator's synthetic demo data (no real names, keys,
/// places or messages) and a synthetic, signed-in MECON Backend on `example.org`, and attaches one
/// PNG per screen and appearance with a stable name.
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
    // The app's own appearance preference (PersistenceKeys.appColorSchemePreference), passed as an
    // argument-domain default. XCUIDevice.appearance and -AppleInterfaceStyle alone left the app in
    // light mode on the hosted simulator.
    let style = appearance == .dark ? "dark" : "light"
    app.launchArguments = [
      "-screenshotMode", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-appColorSchemePreference", style
    ]
    app.launch()

    // iPhone shows a tab bar; iPad may show a top tab bar or a sidebar, whose entries are plain
    // buttons. Each tab is found by its title in the tab bar, else by its symbol name (the
    // accessibility identifier the hierarchy shows) or title anywhere in the app.
    XCTAssertTrue(waitForNavigation(app), "tab bar or sidebar never appeared")

    // Chats list.
    tabButton(app, title: "Chats", symbol: "message.fill").tap()
    let alice = app.staticTexts["Alice Chen"].firstMatch
    XCTAssertTrue(alice.waitForExistence(timeout: Self.timeout), "demo conversations never appeared")
    dismissSystemAlerts()
    // The synthetic Backend's conversations are listed beside the radio's (a "(Backend)" title).
    // The row is one combined accessibility element, so any element type with that label counts.
    // Screenshot mode trims the radio's demo conversations so the list rests at the top with the
    // Backend section on screen: no scrolling, the same on every device.
    let backendChat = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS '(Backend)'")).firstMatch
    XCTAssertTrue(backendChat.waitForExistence(timeout: Self.timeout), "no MECON Backend conversation in the Chats list")
    XCTAssertTrue(backendChat.isHittable, "the MECON Backend conversation is not on screen without scrolling")
    capture(app, name: "chats-\(suffix)")

    // A conversation with the composer.
    alice.tap()
    let composer = app.textViews.firstMatch
    XCTAssertTrue(composer.waitForExistence(timeout: Self.timeout), "composer never appeared")
    capture(app, name: "conversation-\(suffix)")
    // On iPhone the conversation is pushed over the list; on iPad it fills the detail column
    // beside the list, so there is nothing to go back to.
    if app.windows.firstMatch.horizontalSizeClass == .compact {
      app.navigationBars.buttons.firstMatch.tap()
    }

    // Map.
    tabButton(app, title: "Map", symbol: "map.fill").tap()
    dismissSystemAlerts()
    capture(app, name: "map-\(suffix)")

    // Settings, then the MECON Backend page.
    tabButton(app, title: "Settings", symbol: "gear").tap()
    let backend = app.staticTexts["MECON Backend"].firstMatch
    var swipes = 0
    while !backend.exists || !backend.isHittable, swipes < 8 {
      app.swipeUp()
      swipes += 1
    }
    XCTAssertTrue(backend.waitForExistence(timeout: Self.timeout), "MECON Backend row not found")
    backend.tap()
    XCTAssertTrue(app.navigationBars["MECON Backend"].waitForExistence(timeout: Self.timeout))
    // Signed in on the synthetic Backend: the account line and the sign-out button show.
    let signedIn = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Signed in as'")).firstMatch
    XCTAssertTrue(signedIn.waitForExistence(timeout: Self.timeout), "the MECON Backend page is not signed in")
    XCTAssertTrue(app.buttons["Sign Out"].exists, "no Sign Out button on the signed-in MECON Backend page")
    capture(app, name: "backend-\(suffix)")
  }

  /// The navigation (tab bar, or an iPad sidebar of buttons) is on screen.
  private func waitForNavigation(_ app: XCUIApplication) -> Bool {
    let deadline = Date().addingTimeInterval(Self.timeout)
    while Date() < deadline {
      if app.tabBars.firstMatch.exists || app.buttons["message.fill"].exists || app.buttons["Chats"].exists {
        return true
      }
      Thread.sleep(forTimeInterval: 0.5)
    }
    return false
  }

  /// The button for a main tab, wherever the idiom puts it.
  private func tabButton(_ app: XCUIApplication, title: String, symbol: String) -> XCUIElement {
    let candidates = [
      app.tabBars.buttons[title].firstMatch,
      app.buttons[symbol].firstMatch,
      app.buttons[title].firstMatch
    ]
    return candidates.first { $0.exists } ?? candidates[0]
  }

  /// Declines a permission prompt (location, notifications) so it does not cover a screen.
  private func dismissSystemAlerts() {
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    let alert = springboard.alerts.firstMatch
    guard alert.waitForExistence(timeout: 5) else { return }
    let decline = alert.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch
    if decline.exists {
      decline.tap()
    } else {
      alert.buttons.firstMatch.tap()
    }
  }

  private func capture(_ app: XCUIApplication, name: String) {
    Thread.sleep(forTimeInterval: Self.settle)
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
