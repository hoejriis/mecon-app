import XCTest

/// The owner's acceptance steps that a simulator can check (`docs/Testing.md`), one test per
/// step, each leaving a screenshot named after the Issue it covers. They run in the
/// `MC1Screenshots` scheme from `.github/workflows/screenshots.yml`.
@MainActor
class AcceptanceTestCase: XCTestCase {
  static let timeout: TimeInterval = 30

  override func setUp() {
    continueAfterFailure = false
  }

  func element(_ app: XCUIApplication, _ identifier: MeconIdentifiers, item: String? = nil) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier.id(item: item)).firstMatch
  }

  func openSettingsTab(_ app: XCUIApplication) {
    let tab = app.tabBars.buttons["Settings"].firstMatch
    XCTAssertTrue(tab.waitForExistence(timeout: Self.timeout), "the Settings tab never appeared")
    tab.tap()
  }

  /// Answers a system dialog by the position of its button, since the simulator's language is the
  /// Mac's. Returns false when no dialog appears in time.
  @discardableResult
  func answerSystemAlert(timeout: TimeInterval, button: (Int) -> Int) -> Bool {
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    let alert = springboard.alerts.firstMatch
    guard alert.waitForExistence(timeout: timeout) else { return false }
    let buttons = alert.buttons
    buttons.element(boundBy: button(buttons.count)).tap()
    return true
  }

  func capture(_ app: XCUIApplication, _ name: String) {
    Thread.sleep(forTimeInterval: 2)
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}

/// The step that starts from a fresh install: the app must not have been onboarded, so run this
/// class on its own after uninstalling the app.
@MainActor
final class AcceptanceDemoTests: AcceptanceTestCase {
  /// Issue #96: onboarding, the three-tap demo unlock, then the demo chats.
  func testIssue96DemoUnlockListsDemoChats() {
    addUIInterruptionMonitor(withDescription: "System permission prompt") { alert in
      // The first button declines; the demo needs no permission.
      alert.buttons.element(boundBy: 0).tap()
      return true
    }
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    app.launch()

    let pairRadio = app.buttons["Pair a radio"]
    XCTAssertTrue(
      pairRadio.waitForExistence(timeout: Self.timeout),
      "no welcome screen: this test needs a fresh install (uninstall the app first)"
    )
    pairRadio.tap()
    XCTAssertTrue(
      app.staticTexts["A couple of permissions"].waitForExistence(timeout: Self.timeout),
      "the permissions screen never appeared"
    )
    // The screen's own Continue is the widest; the permission cards' are small.
    let continues = app.buttons.matching(NSPredicate(format: "label == %@", "Continue")).allElementsBoundByIndex
    continues.max { $0.frame.width < $1.frame.width }?.tap()

    let title = app.staticTexts["Pair your device"].firstMatch
    XCTAssertTrue(title.waitForExistence(timeout: Self.timeout), "the device scan screen never appeared")
    title.tap(withNumberOfTaps: 3, numberOfTouches: 1)
    let alert = app.alerts["Demo Mode Unlocked"]
    XCTAssertTrue(alert.waitForExistence(timeout: Self.timeout), "three taps did not unlock demo mode")
    capture(app, "acceptance-96-demo-unlocked")
    alert.buttons["OK"].tap()

    // A simulator build always labels this button "Connect Simulator" (see the skipped test below).
    let connect = app.buttons["Connect Simulator"]
    XCTAssertTrue(connect.waitForExistence(timeout: Self.timeout), "no connect button after the unlock")
    capture(app, "acceptance-96-connect-button")
    connect.tap()

    let skip = app.buttons["Skip for now"].firstMatch
    XCTAssertTrue(skip.waitForExistence(timeout: Self.timeout), "the region step never appeared")
    skip.tap()
    let chats = app.tabBars.buttons["Chats"].firstMatch
    XCTAssertTrue(chats.waitForExistence(timeout: Self.timeout), "the main tab bar never appeared")
    chats.tap()
    for name in ["Alice Chen", "Bob Martinez"] {
      XCTAssertTrue(
        app.staticTexts[name].firstMatch.waitForExistence(timeout: Self.timeout), "no demo chat with \(name)"
      )
    }
    capture(app, "acceptance-96-demo-chats")

    // The unlock itself: the simulator's connect button works without it, the Demo Mode switch
    // in Settings exists only after it.
    openSettingsTab(app)
    let demoMode = app.switches["Enabled"].firstMatch
    var swipes = 0
    while !(demoMode.exists && demoMode.isHittable), swipes < 12 {
      app.swipeUp()
      swipes += 1
    }
    // Once more, so the row is clear of the tab bar in the screenshot.
    app.swipeUp()
    XCTAssertTrue(demoMode.exists, "no Demo Mode switch in Settings")
    XCTAssertEqual(demoMode.value as? String, "1", "Demo Mode is not switched on")
    capture(app, "acceptance-96-demo-mode-on")
  }

  /// Issue #96: the button reads "Continue in Demo Mode" after the unlock.
  func testIssue96ContinueInDemoModeLabel() throws {
    throw XCTSkip("""
    "Continue in Demo Mode" is compiled for devices only: a simulator build shows "Connect Simulator" \
    (DeviceScanView.primaryCTA). Check the label on a device.
    """)
  }
}

/// The steps that run on an onboarded app. They may run in any order.
@MainActor
final class AcceptanceTests: AcceptanceTestCase {
  /// Launches with the synthetic signed-in Backend and the simulated radio (`-screenshotMode`).
  private func launchDemo(_ extra: [String] = []) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = [
      "-screenshotMode", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-lastShownWhatsNewVersion", "999.0.0"
    ] + extra
    app.launch()
    XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: Self.timeout), "the tab bar never appeared")
    // A notification prompt may cover the first screen; its first button declines.
    answerSystemAlert(timeout: 3) { _ in 0 }
    return app
  }

  // MARK: - Build identity

  /// The Settings footer line every owner step starts from: version (build, commit), the Reader
  /// API contract, and the Backend's host with its state.
  func testBuildIdentityLineNamesTheBuildContractAndBackend() {
    let app = launchDemo()
    openSettingsTab(app)
    let line = element(app, .settingsBuildIdentity)
    var swipes = 0
    while !(line.exists && line.isHittable), swipes < 12 {
      app.swipeUp()
      swipes += 1
    }
    XCTAssertTrue(line.exists, "no build identity line in Settings")
    let shape = #"^\d+\.\d+\.\d+ \(\d+, ([0-9a-f]{8}|dev)\) · contract \S+ · example\.org \(signed in\)$"#
    XCTAssertNotNil(line.label.range(of: shape, options: .regularExpression), "unexpected line: \(line.label)")
    capture(app, "acceptance-build-identity")
  }

  // MARK: - Issue #145

  /// Backend connected, no radio: the header says both, and no text says the radio reconnects.
  /// Every tab has the Backend's button, and it opens Settings > MECON Backend.
  func testIssue145BackendConnectedWithNoRadio() {
    let app = launchDemo(["-screenshotNoRadio"])
    waitForBackend(app, "Connected")
    let pill = headerElement(app, "Radio: Disconnected")
    XCTAssertTrue(pill.waitForExistence(timeout: Self.timeout), "no pill says the radio is not connected")
    XCTAssertTrue(radioButton(app, "Disconnected").exists, "the radio button does not read as disconnected")
    let reconnecting = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'reconnecting'"))
    XCTAssertEqual(reconnecting.count, 0, "the header still says reconnecting")
    capture(app, "acceptance-145-backend-only")

    for name in ["Nodes", "Map", "Tools", "Settings"] {
      app.tabBars.buttons[name].firstMatch.tap()
      // Map asks for the location; its last button declines.
      if name == "Map" { answerSystemAlert(timeout: 3) { $0 - 1 } }
      waitForBackend(app, "Connected")
    }
    capture(app, "acceptance-145-backend-only-settings")
    element(app, .headerBackend).tap()
    XCTAssertTrue(
      app.navigationBars["MECON Backend"].waitForExistence(timeout: Self.timeout),
      "the Backend button did not open Settings > MECON Backend"
    )
  }

  /// Both connected: no pill stays, and each button says so.
  func testIssue145BothConnected() {
    let app = launchDemo()
    waitForBackend(app, "Connected")
    XCTAssertTrue(radioButton(app, "Ready").waitForExistence(timeout: Self.timeout), "the radio is not ready")
    let pills = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label BEGINSWITH 'Radio: ' OR label BEGINSWITH 'Backend: '")).firstMatch
    XCTAssertTrue(pills.waitForNonExistence(timeout: Self.timeout), "a status pill stayed: \(pills.label)")
    capture(app, "acceptance-145-both-connected")
  }

  /// Neither: the Backend's button turns to offline, and the pill still names the radio.
  func testIssue145NeitherConnected() {
    try? FileManager.default.removeItem(at: offlineFile)
    let app = launchDemo(["-screenshotNoRadio", "-screenshotOfflineFile", offlineFile.path])
    waitForBackend(app, "Connected")
    XCTAssertNoThrow(try Data().write(to: offlineFile))
    waitForBackend(app, "Offline", timeout: 60)
    XCTAssertTrue(
      headerElement(app, "Radio: Disconnected").waitForExistence(timeout: Self.timeout),
      "no pill says the radio is not connected"
    )
    capture(app, "acceptance-145-neither-connected")
  }

  /// Waits for the header's Backend button to say `state`.
  private func waitForBackend(_ app: XCUIApplication, _ state: String, timeout: TimeInterval = AcceptanceTestCase.timeout) {
    let button = element(app, .headerBackend)
    XCTAssertTrue(button.waitForExistence(timeout: timeout), "no Backend button in the header")
    let says = expectation(for: NSPredicate(format: "label == %@", "MECON Backend, \(state)"), evaluatedWith: button)
    wait(for: [says], timeout: timeout)
  }

  /// The header's radio button, when it says `state`.
  private func radioButton(_ app: XCUIApplication, _ state: String) -> XCUIElement {
    app.descendants(matching: .any).matching(
      NSPredicate(format: "label BEGINSWITH 'Bluetooth connection status' AND label ENDSWITH %@", state)
    ).firstMatch
  }

  private func headerElement(_ app: XCUIApplication, _ label: String) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
  }

  // MARK: - Issue #50

  /// Settings > Coverage: choosing Active and accepting asks for location; once allowed, the test
  /// can be run. The run itself needs a radio and is not pressed.
  func testIssue50ActiveCoverageAllowsRunningATest() {
    XCUIApplication().resetAuthorizationStatus(for: .location)
    let app = launchDemo()
    openSettingsTab(app)
    let row = app.staticTexts["Coverage"].firstMatch
    var swipes = 0
    while !(row.exists && row.isHittable), swipes < 8 {
      app.swipeUp()
      swipes += 1
    }
    XCTAssertTrue(row.exists, "no Coverage row in Settings")
    row.tap()

    // Turning it off first withdraws a consent left by an earlier run, so the consent is asked.
    let off = element(app, .coverageMode, item: "off")
    XCTAssertTrue(off.waitForExistence(timeout: Self.timeout), "the Coverage page never appeared")
    off.tap()
    element(app, .coverageMode, item: "active").tap()
    let accept = element(app, .coverageConsentAccept)
    XCTAssertTrue(accept.waitForExistence(timeout: Self.timeout), "Active did not ask for consent")
    capture(app, "acceptance-50-active-consent")
    accept.tap()

    // Allow While Using is the second button from the end (before Don't Allow).
    XCTAssertTrue(answerSystemAlert(timeout: Self.timeout) { $0 - 2 }, "iOS did not ask for location")

    let run = element(app, .coverageTestRun)
    XCTAssertTrue(run.waitForExistence(timeout: Self.timeout), "no Run Coverage Test button")
    let enabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: run)
    wait(for: [enabled], timeout: Self.timeout)
    capture(app, "acceptance-50-test-can-run")
  }

  // MARK: - Issue #2

  /// The app takes an invitation link: it shows Settings > MECON Backend and joins. The link's
  /// bootstrap host does not exist, so the join ends with the "could not be reached" message.
  /// Whether iOS hands a tapped `mecon.cloud/join` link to the app is not checked here: that
  /// needs a signed build with its associated domain.
  func testIssue2InvitationLinkOpensTheJoinScreen() throws {
    let app = XCUIApplication()
    app.launchArguments = [
      "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
      "-hasCompletedOnboarding", "YES", "-lastShownWhatsNewVersion", "999.0.0"
    ]
    app.launch()
    XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: Self.timeout), "the tab bar never appeared")
    answerSystemAlert(timeout: 3) { _ in 0 }

    let deployment = "dep_" + String(repeating: "0", count: 32)
    let link = "https://mecon.cloud/join#v=1&d=\(deployment)&o=https%3A%2F%2Finvite.example.invalid"
    try app.open(XCTUnwrap(URL(string: link)))

    XCTAssertTrue(
      app.navigationBars["MECON Backend"].waitForExistence(timeout: Self.timeout),
      "the link did not open Settings > MECON Backend"
    )
    let error = element(app, .backendJoinError)
    XCTAssertTrue(error.waitForExistence(timeout: Self.timeout), "the link did not start a join")
    XCTAssertEqual(error.label, "The Deployment could not be reached. Check the connection and try again.")
    capture(app, "acceptance-2-invitation-link")
  }

  // MARK: - Issues #14 and #49

  private static let draftText = "Unsent draft"

  /// While this file exists the synthetic Backend is unreachable (`ScreenshotBackend`). It works
  /// because a simulator's app and its UI test runner both see the host's file system: the path
  /// would mean nothing to an app on a device.
  private let offlineFile = URL(filePath: NSTemporaryDirectory()).appending(path: "acceptance-offline")

  override func tearDown() {
    try? FileManager.default.removeItem(at: offlineFile)
    super.tearDown()
  }

  /// Offline while the app stays open: once the Backend stops answering, offline mode starts
  /// by itself, since every failed reconnect after a live stream counts (`EventStreamRunner`).
  func testIssue14OfflineModeStartsWhileTheAppStaysOpen() {
    try? FileManager.default.removeItem(at: offlineFile)
    let app = launchDemo(["-screenshotOfflineFile", offlineFile.path])
    openBackendConversation(app)
    XCTAssertTrue(
      element(app, .composerSend).waitForExistence(timeout: Self.timeout), "no Send button while online"
    )
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertNoThrow(try Data().write(to: offlineFile))
    XCTAssertTrue(
      element(app, .offlineShellUnlock).waitForExistence(timeout: 45), "offline mode did not start"
    )
    capture(app, "acceptance-14-offline-while-open")
  }

  /// Offline: the Backend conversation shows the offline banner, and a typed draft is kept, not
  /// sent, with the reason shown.
  func testIssue14OfflineConversationKeepsAnUnsentDraft() {
    let app = launchWithConversationOnline()
    goOffline(app)

    XCTAssertTrue(element(app, .offlineChatBanner).exists, "no offline banner")
    // The note's lock image carries the identifier too: take the text.
    let note = app.staticTexts.matching(identifier: MeconIdentifiers.offlineComposerNote.rawValue).firstMatch
    XCTAssertTrue(note.waitForExistence(timeout: Self.timeout), "no reason why the text cannot be sent")
    typeDraft(element(app, .offlineComposerText))
    let reason = expectation(for: NSPredicate(format: "label CONTAINS 'kept as a draft'"), evaluatedWith: note)
    wait(for: [reason], timeout: Self.timeout)
    XCTAssertFalse(element(app, .offlineComposerSend).exists, "a Send button is offered offline")
    capture(app, "acceptance-14-offline-unsent-draft")
  }

  /// Back online: the banner clears, Send returns, and the draft is still there, unsent.
  func testIssue49ComingBackOnlineRestoresSend() {
    let app = launchWithConversationOnline()
    goOffline(app)
    typeDraft(element(app, .offlineComposerText))
    // Until the composer has decided, no Send button exists either way: wait for its reason.
    let note = app.staticTexts.matching(identifier: MeconIdentifiers.offlineComposerNote.rawValue).firstMatch
    let reason = expectation(for: NSPredicate(format: "label CONTAINS 'kept as a draft'"), evaluatedWith: note)
    wait(for: [reason], timeout: Self.timeout)
    XCTAssertFalse(element(app, .offlineComposerSend).exists, "a Send button is offered offline")
    capture(app, "acceptance-49-offline")

    XCTAssertNoThrow(try FileManager.default.removeItem(at: offlineFile))
    // A simulator has no network path that goes and returns, so the app is told the other way it
    // has of noticing: coming back to the screen.
    leaveAndReturn(app)
    let banner = element(app, .offlineChatBanner)
    XCTAssertTrue(banner.waitForNonExistence(timeout: Self.timeout), "the offline banner did not clear")
    let send = element(app, .composerSend)
    XCTAssertTrue(send.waitForExistence(timeout: Self.timeout), "Send did not return")
    XCTAssertTrue(send.isEnabled, "Send is not enabled for the kept draft")
    XCTAssertEqual(element(app, .composerText).value as? String, Self.draftText, "the draft was not kept")
    capture(app, "acceptance-49-back-online")
  }

  private func launchWithConversationOnline() -> XCUIApplication {
    try? FileManager.default.removeItem(at: offlineFile)
    let app = launchDemo(["-screenshotOfflineFile", offlineFile.path])
    openBackendConversation(app)
    XCTAssertTrue(
      element(app, .composerSend).waitForExistence(timeout: Self.timeout), "no Send button while online"
    )
    return app
  }

  private func openBackendConversation(_ app: XCUIApplication) {
    let chat = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS 'Maya Okafor'")).firstMatch
    XCTAssertTrue(chat.waitForExistence(timeout: Self.timeout), "no MECON Backend conversation in Chats")
    chat.tap()
  }

  /// Takes the Backend away, leaves the app and returns to it (which restarts the sync at once),
  /// unlocks the kept conversations from Chats and opens one again.
  private func goOffline(_ app: XCUIApplication) {
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertNoThrow(try Data().write(to: offlineFile))
    // Time for the open stream to drop.
    Thread.sleep(forTimeInterval: 2)
    leaveAndReturn(app)
    let unlock = element(app, .offlineShellUnlock)
    XCTAssertTrue(unlock.waitForExistence(timeout: 60), "Chats never showed the Backend as offline")
    unlock.tap()
    XCTAssertTrue(
      element(app, .chatsOffline).waitForExistence(timeout: Self.timeout), "no offline heading in Chats"
    )
    openBackendConversation(app)
    XCTAssertTrue(
      element(app, .offlineChatBanner).waitForExistence(timeout: Self.timeout), "no offline banner"
    )
  }

  private func leaveAndReturn(_ app: XCUIApplication) {
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(app.wait(for: .runningBackground, timeout: Self.timeout), "the app did not leave the screen")
    app.activate()
  }

  private func typeDraft(_ field: XCUIElement) {
    XCTAssertTrue(field.waitForExistence(timeout: Self.timeout), "no composer field offline")
    field.tap()
    field.typeText(Self.draftText)
    XCTAssertEqual(field.value as? String, Self.draftText, "the draft was not typed")
  }
}
