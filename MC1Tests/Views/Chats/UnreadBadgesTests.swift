@testable import MC1
import Testing

@Suite("UnreadBadges")
struct UnreadBadgesTests {
  @Test
  func `Counts up to 999 show exactly`() {
    #expect(UnreadBadges.countText(0) == "0")
    #expect(UnreadBadges.countText(1) == "1")
    #expect(UnreadBadges.countText(999) == "999")
  }

  @Test
  func `Counts above 999 show as a limit`() {
    #expect(UnreadBadges.countText(1000) == "999+")
    #expect(UnreadBadges.countText(5000) == "999+")
  }
}
