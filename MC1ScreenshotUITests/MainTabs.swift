import XCTest

/// Finds the main tabs on both idioms. iPhone shows a tab bar. iPad shows the tabs at the top or in a sidebar, as plain
/// buttons outside any tab bar, with the symbol name as their identifier.
@MainActor
extension XCUIApplication {
  /// Waits until the main tabs are on screen.
  func waitForMainTabs(timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if tabBars.firstMatch.exists || buttons["message.fill"].exists || buttons["Chats"].exists {
        return true
      }
      Thread.sleep(forTimeInterval: 0.5)
    }
    return false
  }

  /// The button for a main tab, wherever the idiom puts it.
  func mainTab(_ title: String, symbol: String) -> XCUIElement {
    let candidates = [
      tabBars.buttons[title].firstMatch,
      buttons[symbol].firstMatch,
      buttons[title].firstMatch
    ]
    return candidates.first { $0.exists } ?? candidates[0]
  }
}
