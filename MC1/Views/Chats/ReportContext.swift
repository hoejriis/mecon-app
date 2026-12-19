import Foundation

/// Context for presenting the report sheet from a received message.
struct ReportContext: Identifiable {
  enum Target: Equatable {
    /// A direct message: block this contact.
    case contact(UUID)
    /// A channel message: block the sender by name.
    case channelSender
  }

  let id = UUID()
  let senderName: String
  let radioID: UUID
  let target: Target
}
