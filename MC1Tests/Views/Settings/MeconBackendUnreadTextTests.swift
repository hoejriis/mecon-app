import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

@Suite("MECON Backend settings: unread text")
struct MeconBackendUnreadTextTests {
  private func conversation(unread: Int, capped: Bool?) throws -> MECONReaderAPI.Conversation {
    var object: [String: Any] = [
      "id": "conv_synthetic_1", "identity_id": "idn_synthetic_1",
      "target": ["kind": "channel", "id": "chn_synthetic_1"], "title": "Public (synthetic)",
      "unread_count": unread, "last_activity_at": "2030-01-01T00:00:00Z",
    ]
    if let capped { object["unread_count_capped"] = capped }
    return try JSONDecoder().decode(MECONReaderAPI.Conversation.self, from: JSONSerialization.data(withJSONObject: object))
  }

  /// The count as the strings format it: `%d` with the current locale, so 1000 reads "1,000" in English, "1.000" in Danish.
  private func count(_ n: Int) -> String {
    String(format: "%d", locale: Locale.current, n)
  }

  @Test
  func `an exact count reads as N unread`() throws {
    #expect(try MeconBackendView.unreadText(conversation(unread: 1000, capped: nil)) == "\(count(1000)) unread")
    #expect(try MeconBackendView.unreadText(conversation(unread: 12, capped: false)) == "12 unread")
  }

  @Test
  func `a capped count reads as N+ unread`() throws {
    #expect(try MeconBackendView.unreadText(conversation(unread: 1000, capped: true)) == "\(count(1000))+ unread")
    #expect(try MeconBackendView.unreadText(conversation(unread: 100, capped: true)) == "100+ unread")
  }
}
