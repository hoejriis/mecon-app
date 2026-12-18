@testable import MC1
import MC1Services
import SwiftUI
import Testing

@Suite("Unread badge palette")
struct UnreadBadgesPaletteTests {
  private let theme = Theme.meshContinuum

  @Test
  func `an all-notifications badge is the theme accent with the theme text colour`() {
    let palette = UnreadBadges.Palette.palette(for: theme, notificationLevel: .all)
    #expect(palette.unreadFill == theme.accentColor)
    #expect(palette.mentionFill == theme.accentColor)
    #expect(palette.text == theme.outgoingTextColor)
  }

  @Test
  func `a mentions-only conversation keeps the mention badge accent and mutes the count`() {
    let palette = UnreadBadges.Palette.palette(for: theme, notificationLevel: .mentionsOnly)
    #expect(palette.unreadFill == .secondary)
    #expect(palette.mentionFill == theme.accentColor)
  }

  @Test
  func `a muted conversation shows both badges in the secondary colour`() {
    let palette = UnreadBadges.Palette.palette(for: theme, notificationLevel: .muted)
    #expect(palette.unreadFill == .secondary)
    #expect(palette.mentionFill == .secondary)
  }
}
