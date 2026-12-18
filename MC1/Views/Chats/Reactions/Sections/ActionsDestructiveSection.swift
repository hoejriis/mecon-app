import SwiftUI

struct ActionsDestructiveSection: View {
  private enum Metrics {
    static let rowDividerLeadingInset: CGFloat = 46
  }

  let availability: MessageActionAvailability
  let onSelectAction: (MessageAction) -> Void

  var body: some View {
    if availability.canReport || availability.canBlockSender || availability.canDelete {
      ActionsGroupedCard {
        if availability.canReport {
          ActionButton(
            title: L10n.Chats.Chats.Report.action,
            icon: "exclamationmark.bubble",
            isDestructive: true,
            action: { onSelectAction(.report) }
          )
        }

        if availability.canReport, availability.canBlockSender || availability.canDelete {
          Divider()
            .padding(.leading, Metrics.rowDividerLeadingInset)
        }

        if availability.canBlockSender {
          ActionButton(
            title: L10n.Chats.Chats.Message.Action.blockSender,
            icon: "hand.raised",
            isDestructive: true,
            action: { onSelectAction(.blockSender) }
          )
        }

        if availability.canBlockSender, availability.canDelete {
          Divider()
            .padding(.leading, Metrics.rowDividerLeadingInset)
        }

        if availability.canDelete {
          ActionButton(
            title: L10n.Chats.Chats.Message.Action.delete,
            icon: "trash",
            isDestructive: true,
            action: { onSelectAction(.delete) }
          )
        }
      }
    }
  }
}
