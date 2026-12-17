import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// The Leave control on a Backend channel row is visible without a swipe, for private
/// channels only. The row and its swipe shortcut both ask `offersLeave`; this suite has no
/// view-inspection harness, so it tests that rule and the control's identifier.
@Suite("MECON Backend channel Leave control")
struct MeconBackendChannelLeaveTests {
  private func channel(_ visibility: String) throws -> MECONReaderAPI.Channel {
    let json = #"{"id":"chan_x","name":"X","visibility":"\#(visibility)"}"#
    return try JSONDecoder().decode(MECONReaderAPI.Channel.self, from: Data(json.utf8))
  }

  @Test
  func `a private channel offers a visible Leave when writable`() throws {
    #expect(try MeconBackendChannelsView.offersLeave(channel("private"), writable: true))
    #expect(MeconBackendChannelsView.leaveButtonIdentifier(channelID: "chan_x") == "mecon-backend-channel-leave-chan_x")
  }

  @Test
  func `a public channel offers no Leave`() throws {
    #expect(try !MeconBackendChannelsView.offersLeave(channel("public"), writable: true))
  }

  @Test
  func `a private channel offers no Leave when the identity cannot write`() throws {
    #expect(try !MeconBackendChannelsView.offersLeave(channel("private"), writable: false))
  }
}
