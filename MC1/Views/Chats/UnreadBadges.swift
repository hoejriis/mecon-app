import MC1Services
import SwiftUI

struct UnreadBadges: View {
  @Environment(\.appTheme) private var theme

  let unreadCount: Int
  /// The source capped `unreadCount` (a MECON Backend may): the true count is higher.
  var unreadCountCapped = false
  var unreadMentionCount: Int = 0
  var notificationLevel: NotificationLevel = .all

  /// The largest count shown exactly; anything above reads as a limit.
  nonisolated static let maxExactCount = 999

  /// The badge text: the exact count up to `maxExactCount`, else the capped text. A count its
  /// source capped reads as "N+", since the true count is higher.
  nonisolated static func countText(_ count: Int, capped: Bool = false) -> String {
    if count > maxExactCount { return L10n.Chats.Chats.Unread.capped }
    return capped ? L10n.Chats.Chats.Unread.atLeast(count) : count.formatted(.number)
  }

  /// The fills and text colour of the badges for a notification level. An active badge is the
  /// theme's accent with the theme's outgoing-text colour on it, the pair `ci/theme-contrast.py`
  /// and `ThemeContrastTests` hold to 4.5:1 in light, dark and increased contrast; a muted one
  /// is the secondary colour.
  struct Palette: Equatable {
    let unreadFill: Color
    let mentionFill: Color
    let text: Color

    nonisolated static func palette(for theme: Theme, notificationLevel: NotificationLevel) -> Palette {
      Palette(
        unreadFill: notificationLevel == .all ? theme.accentColor : .secondary,
        mentionFill: notificationLevel == .muted ? .secondary : theme.accentColor,
        text: theme.outgoingTextColor
      )
    }
  }

  private var palette: Palette {
    Palette.palette(for: theme, notificationLevel: notificationLevel)
  }

  var body: some View {
    HStack(spacing: 4) {
      if unreadMentionCount > 0 {
        Text("@")
          .font(.caption.bold())
          .foregroundStyle(palette.text)
          .frame(width: 18, height: 18)
          .background(palette.mentionFill, in: .circle)
      }

      if unreadCount > 0 {
        Text(Self.countText(unreadCount, capped: unreadCountCapped))
          .font(.caption2)
          .bold()
          .foregroundStyle(palette.text)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(palette.unreadFill, in: .capsule)
      }
    }
  }
}
