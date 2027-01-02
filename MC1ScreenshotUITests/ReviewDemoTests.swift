import XCTest

/// Walks the App Review path from a fresh install: onboarding, the three-tap demo unlock on the
/// device scan screen, the simulated radio, and on to a Chats list with a conversation. It does
/// NOT pass `-screenshotMode` (a Debug-only switch), so it runs the same in a Release build.
/// A screenshot is attached at each step so a person can follow the flow.
///
/// Run it with `.github/workflows/review-demo.yml` (scheme `MC1Screenshots`, Release).
@MainActor
final class ReviewDemoTests: XCTestCase {
  private static let timeout: TimeInterval = 30
  private var stepNumber = 0

  override func setUp() {
    continueAfterFailure = false
    // System permission prompts (location, notifications, Bluetooth) are declined: the demo
    // needs none of them. The monitor only fires while the test taps or queries the app.
    addUIInterruptionMonitor(withDescription: "System permission prompt") { alert in
      let decline = alert.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch
      if decline.exists {
        decline.tap()
        return true
      }
      let fallback = alert.buttons.matching(NSPredicate(format: "label IN {'Not Now', 'Cancel', 'OK'}")).firstMatch
      if fallback.exists {
        fallback.tap()
        return true
      }
      return false
    }
  }

  func testReviewerDemoPath() {
    let app = XCUIApplication()
    // Only the language is pinned, so the labels below match. No -screenshotMode.
    app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    app.launch()

    // 1. Welcome.
    let pairRadio = app.buttons["Pair a radio"]
    XCTAssertTrue(pairRadio.waitForExistence(timeout: Self.timeout), "the welcome screen never appeared")
    capture(app, "welcome")
    pairRadio.tap()

    // 2. Permissions (both optional): Continue goes straight on without asking.
    let permissionsTitle = app.staticTexts["A couple of permissions"]
    XCTAssertTrue(permissionsTitle.waitForExistence(timeout: Self.timeout), "the permissions screen never appeared")
    capture(app, "permissions")
    // Each permission card has its own "Continue" (it asks for that permission); the screen's
    // own Continue, which only moves on, is the last one.
    // The buttons carry no identifier, so match the label. The query's order is not the screen's,
    // so pick the screen's own Continue by its shape: it spans the width, the cards' are small.
    let continues = app.buttons.matching(NSPredicate(format: "label == %@", "Continue")).allElementsBoundByIndex
    XCTAssertEqual(continues.count, 3, "expected a Continue on each permission card and the screen's own")
    let screenContinue = continues.max { $0.frame.width < $1.frame.width }
    XCTAssertGreaterThan(screenContinue?.frame.width ?? 0, 200, "no full-width Continue on the permissions screen")
    screenContinue?.tap()

    // 3. Pair your device: the title is the element that takes the three taps (a header text).
    let scanTitle = app.staticTexts["Pair your device"].firstMatch
    XCTAssertTrue(scanTitle.waitForExistence(timeout: Self.timeout), "the device scan screen never appeared")
    capture(app, "device-scan")
    // One triple tap: three separate tap() calls are too far apart for TapGesture(count: 3).
    scanTitle.tap(withNumberOfTaps: 3, numberOfTouches: 1)

    // 4. "Demo Mode Unlocked" alert.
    let alert = app.alerts["Demo Mode Unlocked"]
    XCTAssertTrue(alert.waitForExistence(timeout: Self.timeout), "the Demo Mode Unlocked alert never appeared")
    capture(app, "demo-unlocked-alert")
    alert.buttons["OK"].tap()

    // 5. Connect the simulated radio. A device build shows "Continue in Demo Mode"; a simulator
    // build shows "Connect Simulator" for the same action (DeviceScanView.primaryCTA).
    let demoButton = app.buttons["Continue in Demo Mode"]
    let simulatorButton = app.buttons["Connect Simulator"]
    let deadline = Date().addingTimeInterval(Self.timeout)
    while !demoButton.exists, !simulatorButton.exists, Date() < deadline {
      Thread.sleep(forTimeInterval: 0.5)
    }
    capture(app, "device-scan-demo-enabled")
    let connect = demoButton.exists ? demoButton : simulatorButton
    XCTAssertTrue(connect.exists, "no demo or simulator connect button on the device scan screen")
    connect.tap()

    // 6. Connecting goes straight to the region step (no location, so the manual picker): Skip.
    let skip = app.buttons["Skip for now"].firstMatch
    XCTAssertTrue(skip.waitForExistence(timeout: Self.timeout), "the region step never appeared")
    capture(app, "region")
    skip.tap()

    // 7. Chats list with at least one conversation. "Alice Chen" is the demo radio's first chat.
    XCTAssertTrue(app.waitForMainTabs(timeout: Self.timeout), "the main tabs never appeared")
    app.mainTab("Chats", symbol: "message.fill").tap()
    let alice = app.staticTexts["Alice Chen"].firstMatch
    XCTAssertTrue(alice.waitForExistence(timeout: Self.timeout), "no demo conversation in the Chats list")
    capture(app, "chats")

    // 8. Open the conversation.
    alice.tap()
    XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: Self.timeout), "composer never appeared")
    capture(app, "conversation")

    // 9. Settings shows the Demo Mode section, switched on: the unlock really happened (on a
    // simulator the connect button reads "Connect Simulator" whether or not it did).
    // On iPhone the open conversation hides the tab bar: go back to the Chats list first. On iPad it fills the column beside
    // the list and the tabs stay, so there is nothing to go back to.
    if app.windows.firstMatch.horizontalSizeClass == .compact {
      let back = app.buttons["BackButton"].firstMatch
      XCTAssertTrue(back.waitForExistence(timeout: Self.timeout), "no back button in the conversation")
      back.tap()
    }
    XCTAssertTrue(app.waitForMainTabs(timeout: Self.timeout), "the main tabs never came back after the conversation")
    app.mainTab("Settings", symbol: "gear").tap()
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: Self.timeout), "the Settings page never appeared")
    let demoToggle = app.switches["Enabled"].firstMatch
    var swipes = 0
    // The list itself is swiped: on iPad it is a column at the side, and a swipe in the middle of the screen misses it.
    let list = app.collectionViews.firstMatch
    while !demoToggle.exists, swipes < 12 {
      (list.exists ? list : app).swipeUp()
      swipes += 1
    }
    XCTAssertTrue(demoToggle.exists, "no Demo Mode switch in Settings")
    XCTAssertEqual(demoToggle.value as? String, "1", "Demo Mode is not switched on")
    capture(app, "settings-demo-mode")
  }

  private func capture(_ app: XCUIApplication, _ name: String) {
    Thread.sleep(forTimeInterval: 1)
    stepNumber += 1
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = "\(String(format: "%02d", stepNumber))-\(name)"
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
