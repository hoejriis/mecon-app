import SwiftUI

/// Capsule count badge overlaid on the scroll buttons, in the theme's accent with the
/// theme's outgoing-text colour on it (the same pair as the chat list's `UnreadBadges`).
struct UnreadBadge: View {
  @Environment(\.appTheme) private var theme

  let count: Int

  /// Counts above this render as an overflow glyph rather than the exact number.
  static let badgeOverflowThreshold = 99

  var body: some View {
    if count > 0 {
      Text(count > Self.badgeOverflowThreshold ? L10n.Chats.Chats.ScrollButton.Badge.overflow : "\(count)")
        .font(.caption2.bold())
        .foregroundStyle(theme.outgoingTextColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(theme.accentColor, in: .capsule)
        .offset(x: 8, y: -8)
    }
  }
}
