import Foundation
import MC1Services

/// Why a sender is being reported. The list is closed: a report carries one of these.
enum ReportReason: String, CaseIterable, Sendable {
  case spam
  case abuse
  case harassment
  case illegal
  case other
}

/// Where the reported content came from, as far as reporting is concerned.
enum ReportTarget: Equatable, Sendable {
  /// A radio conversation (direct or channel). There is no server to send a report to.
  case radio
  /// A Backend conversation. `supportsReports` mirrors the server's `reports` capability.
  case backend(supportsReports: Bool)
}

/// What a completed report did, which decides the confirmation the user sees.
enum ReportOutcome: Equatable, Sendable {
  /// The sender was blocked; with no server to report to, nothing is sent or kept (radio).
  case blockedOnly
  /// The report was delivered to the Backend and the sender was blocked.
  case reportedAndBlocked
  /// The sender was blocked, but the Backend cannot take reports.
  case blockedBackendUnsupported
}

/// A report as entered by the user, with the note already normalised.
struct ReportSubmission: Equatable, Sendable {
  let reason: ReportReason
  let note: String?
}

/// Decision logic for the Report action. It has no network access: the Backend cases only
/// describe the outcome so a later change can add the delivery step behind `outcome(for:)`.
enum ReportAction {
  static let maxNoteLength = 1000

  /// Trims the note and caps it at `maxNoteLength` characters. Returns nil when nothing is left.
  static func normalizedNote(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return String(trimmed.prefix(maxNoteLength))
  }

  static func submission(reason: ReportReason, note: String) -> ReportSubmission {
    ReportSubmission(reason: reason, note: normalizedNote(note))
  }

  static func outcome(for target: ReportTarget) -> ReportOutcome {
    switch target {
    case .radio:
      .blockedOnly
    case let .backend(supportsReports):
      supportsReports ? .reportedAndBlocked : .blockedBackendUnsupported
    }
  }

  /// Contacts a channel report offers to block as well: same name as the sender, not yet blocked.
  static func sameNameContacts(in contacts: [ContactDTO], senderName: String) -> [ContactDTO] {
    SenderContactMatcher.filter(contacts: contacts, senderName: senderName, excludeBlocked: true)
  }

  /// The selected contact IDs that were actually offered, so a stale selection never blocks anyone else.
  static func contactIDsToBlock(selected: Set<UUID>, offered: [ContactDTO]) -> Set<UUID> {
    selected.intersection(offered.map(\.id))
  }

  /// Blocks the sender first and returns the outcome only once the block succeeded.
  /// Only the radio path is implemented; Backend targets are not wired to any delivery yet.
  static func performRadio(block: () async throws -> Void) async throws -> ReportOutcome {
    try await block()
    return outcome(for: .radio)
  }
}
