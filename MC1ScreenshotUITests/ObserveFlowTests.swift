import XCTest

/// The UI flows `scripts/observe.sh` runs, one test per flow (`backend-signin` is
/// `testBackendSignin`). Each drives the app against the test Backend the script started,
/// saves screenshots into the script's output folder and ends with a diagnostics export.
/// Skipped unless the script's environment is set, so the screenshot workflow is unaffected.
@MainActor
final class ObserveFlowTests: XCTestCase {
  private static let timeout: TimeInterval = 30
  private var screenshots = URL(filePath: "/")
  private var step = 0

  override func setUp() {
    continueAfterFailure = false
    addUIInterruptionMonitor(withDescription: "System permission prompt") { alert in
      for label in ["Don’t Allow", "Don't Allow", "Not Now", "Cancel", "OK"] where alert.buttons[label].exists {
        alert.buttons[label].tap()
        return true
      }
      return false
    }
  }

  func testBackendSignin() throws {
    let environment = ProcessInfo.processInfo.environment
    guard let url = environment["MECON_READER_JOURNEY_URL"], let ca = environment["MECON_READER_JOURNEY_CA"],
          let codes = environment["MECON_READER_JOURNEY_CODES"], let folder = environment["OBSERVE_SCREENSHOTS"]
    else { throw XCTSkip("run with scripts/observe.sh") }
    screenshots = URL(filePath: folder)
    let email = "alice@\(environment["MECON_READER_JOURNEY_DOMAIN"] ?? "example.org")"

    let app = XCUIApplication()
    app.launchArguments = [
      "--mecon-backend", url, "--mecon-backend-ca", ca,
      "-collectDebugLogs", "YES", "-hasCompletedOnboarding", "YES", "-lastShownWhatsNewVersion", "999.0.0",
      "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
    ]
    app.launch()

    openSettings(app, row: "MECON Backend")
    let field = element(app, .backendEmail)
    XCTAssertTrue(field.waitForExistence(timeout: Self.timeout), "the sign-in field never appeared")
    capture(app, "backend-signed-out")
    field.tap()
    field.typeText(email)
    element(app, .backendSignIn).tap()

    let codeField = element(app, .backendCode)
    XCTAssertTrue(codeField.waitForExistence(timeout: Self.timeout), "the code field never appeared")
    let file = URL(filePath: codes).appending(path: email)
    var code = ""
    let deadline = Date().addingTimeInterval(Self.timeout)
    while code.isEmpty, Date() < deadline {
      code = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if code.isEmpty { Thread.sleep(forTimeInterval: 0.3) }
    }
    XCTAssertFalse(code.isEmpty, "the test Backend relayed no code")
    codeField.tap()
    codeField.typeText(code + "\n")

    XCTAssertTrue(
      element(app, .backendSignedIn).waitForExistence(timeout: Self.timeout), "the app did not sign in"
    )
    let conversation = element(app, .backendConversation)
    var swipes = 0
    while !conversation.waitForExistence(timeout: 5), swipes < 6 {
      app.swipeUp()
      swipes += 1
    }
    XCTAssertTrue(conversation.exists, "no conversation was listed")
    capture(app, "backend-signed-in")

    exportDiagnostics(app)
  }

  // MARK: - Steps

  private func element(_ app: XCUIApplication, _ identifier: MeconIdentifiers) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier.rawValue).firstMatch
  }

  private func openSettings(_ app: XCUIApplication, row: String) {
    let tab = app.tabBars.buttons["Settings"]
    XCTAssertTrue(tab.waitForExistence(timeout: Self.timeout), "the tab bar never appeared")
    tab.tap()
    let target = app.staticTexts[row].firstMatch
    var swipes = 0
    while !(target.exists && target.isHittable), swipes < 10 {
      app.swipeUp()
      swipes += 1
    }
    XCTAssertTrue(target.exists, "no \(row) row in Settings")
    target.tap()
  }

  /// Writes the app's own export into its temporary directory, where the script collects it.
  private func exportDiagnostics(_ app: XCUIApplication) {
    // Back to the Settings list, which may be scrolled past the row.
    app.navigationBars.buttons.firstMatch.tap()
    openSettings(app, row: "Feedback")
    let export = app.buttons["Export Debug Logs"]
    var swipes = 0
    while !(export.exists && export.isHittable), swipes < 5 {
      app.swipeUp()
      swipes += 1
    }
    XCTAssertTrue(export.waitForExistence(timeout: Self.timeout), "no Export Debug Logs button")
    export.tap()
    // The share sheet appears once the file is written.
    let sheet = app.otherElements["ActivityListView"]
    XCTAssertTrue(sheet.waitForExistence(timeout: Self.timeout), "the export was not offered for sharing")
    capture(app, "diagnostics-export")
  }

  private func capture(_ app: XCUIApplication, _ name: String) {
    step += 1
    let file = screenshots.appending(path: String(format: "%02d-%@.png", step, name))
    XCTAssertNoThrow(try app.screenshot().pngRepresentation.write(to: file))
  }
}
