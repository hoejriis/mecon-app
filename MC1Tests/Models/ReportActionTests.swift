import Foundation
@testable import MC1
import Testing

struct ReportActionTests {
  private struct BlockFailure: Error {}

  @Test
  func `reason list is exactly the five`() {
    #expect(ReportReason.allCases.map(\.rawValue) == ["spam", "abuse", "harassment", "illegal", "other"])
  }

  @Test
  func `radio target decides blocked only`() {
    #expect(ReportAction.outcome(for: .radio) == .blockedOnly)
  }

  @Test
  func `backend with reports capability decides reported and blocked`() {
    #expect(ReportAction.outcome(for: .backend(supportsReports: true)) == .reportedAndBlocked)
  }

  @Test
  func `backend without reports capability decides blocked unsupported`() {
    #expect(ReportAction.outcome(for: .backend(supportsReports: false)) == .blockedBackendUnsupported)
  }

  @Test
  func `radio perform blocks once and returns blocked only`() async throws {
    var blockCount = 0
    let outcome = try await ReportAction.performRadio { blockCount += 1 }
    #expect(outcome == .blockedOnly)
    #expect(blockCount == 1)
  }

  @Test
  func `radio perform propagates a block failure`() async {
    await #expect(throws: BlockFailure.self) {
      _ = try await ReportAction.performRadio { throw BlockFailure() }
    }
  }

  @Test
  func `note longer than the cap is truncated to the cap`() {
    let long = String(repeating: "a", count: ReportAction.maxNoteLength + 250)
    let note = ReportAction.normalizedNote(long)
    #expect(note?.count == ReportAction.maxNoteLength)
  }

  @Test
  func `note at the cap is kept whole`() {
    let exact = String(repeating: "b", count: ReportAction.maxNoteLength)
    #expect(ReportAction.normalizedNote(exact) == exact)
  }

  @Test
  func `cap counts characters not scalars`() {
    let emoji = String(repeating: "👍🏽", count: ReportAction.maxNoteLength + 5)
    #expect(ReportAction.normalizedNote(emoji)?.count == ReportAction.maxNoteLength)
  }

  @Test
  func `blank note becomes nil and surrounding space is trimmed`() {
    #expect(ReportAction.normalizedNote("  \n ") == nil)
    #expect(ReportAction.normalizedNote("  spam link \n") == "spam link")
  }

  @Test
  func `submission carries the reason and normalised note`() {
    let submission = ReportAction.submission(reason: .harassment, note: " hi ")
    #expect(submission == ReportSubmission(reason: .harassment, note: "hi"))
  }
}
