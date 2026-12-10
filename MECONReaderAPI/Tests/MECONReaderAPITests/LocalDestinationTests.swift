import Foundation
@testable import MECONReaderAPI
import Testing

/// Synthetic keys and names only.
struct LocalDestinationTests {
  static func contact(_ id: String = "cnt_synthetic", prefix: String) throws -> Contact {
    try JSONDecoder().decode(Contact.self, from: jsonData([
      "id": id, "display_name": "Synthetic peer", "public_key_prefix": prefix, "last_heard_at": NSNull(),
    ] as [String: Any]))
  }

  static func channel(_ id: String = "chan_synthetic", name: String = "Synthetic", hash: String?,
                      visibility: String = "private") throws -> Channel {
    try JSONDecoder().decode(Channel.self, from: jsonData([
      "id": id, "name": name, "visibility": visibility, "hash": hash as Any? ?? NSNull(),
    ] as [String: Any]))
  }

  /// A 32-byte key that starts with `bytes`.
  static func key(_ bytes: [UInt8]) -> Data {
    Data(bytes + Array(repeating: 0x5A, count: 32 - bytes.count))
  }

  static func slot(_ slot: UInt8, _ name: String, _ hash: UInt8) -> DeviceChannelSlot {
    DeviceChannelSlot(slot: slot, name: name, hash: hash)
  }

  // MARK: Contacts

  @Test func `a contact maps to the one device contact its prefix matches`() throws {
    let wanted = Self.key([0xAB, 0xCD, 0xEF, 0x01])
    let keys = [Self.key([0xAB, 0xCD, 0xE0]), wanted, Self.key([0x12, 0x34, 0x56])]
    try expectEqual(LocalMapping.map(contact: Self.contact(prefix: "abcdef01"), deviceContactKeys: keys),
                    .mapped(.contact(publicKey: wanted)))
  }

  @Test func `a prefix two device contacts share is refused as ambiguous`() throws {
    let keys = [Self.key([0xAB, 0xCD, 0xEF, 0x01]), Self.key([0xAB, 0xCD, 0xEF, 0x02])]
    try expectEqual(LocalMapping.map(contact: Self.contact(prefix: "abcdef"), deviceContactKeys: keys),
                    .refused(.contactAmbiguous(count: 2)))
  }

  @Test func `a contact the device does not hold is refused`() throws {
    let keys = [Self.key([0xAB, 0xCD, 0xEE])]
    try expectEqual(LocalMapping.map(contact: Self.contact(prefix: "abcdef"), deviceContactKeys: keys),
                    .refused(.contactNotOnDevice))
    try expectEqual(LocalMapping.map(contact: Self.contact(prefix: "abcdef"), deviceContactKeys: []),
                    .refused(.contactNotOnDevice))
  }

  @Test func `a prefix shorter than three bytes is refused even with one match`() throws {
    let keys = [Self.key([0xAB, 0xCD, 0xEF])]
    try expectEqual(LocalMapping.map(contact: Self.contact(prefix: "abcd"), deviceContactKeys: keys),
                    .refused(.prefixTooShort))
    try expectEqual(LocalMapping.map(contact: Self.contact(prefix: "abcdef"), deviceContactKeys: keys),
                    .mapped(.contact(publicKey: Self.key([0xAB, 0xCD, 0xEF]))))
  }

  // MARK: Channels

  @Test func `a channel maps to the one slot with its hash and name`() throws {
    let slots = [Self.slot(0, "Public", 0x11), Self.slot(3, "Synthetic", 0x5F), Self.slot(5, "Other", 0x60)]
    try expectEqual(LocalMapping.map(channel: Self.channel(hash: "5f"), deviceChannels: slots),
                    .mapped(.channel(slot: 3)))
  }

  @Test func `two slots with the hash are refused, even when only one has the name`() throws {
    let slots = [Self.slot(2, "Synthetic", 0x5F), Self.slot(6, "Unrelated", 0x5F)]
    try expectEqual(LocalMapping.map(channel: Self.channel(hash: "5f"), deviceChannels: slots),
                    .refused(.channelAmbiguous(count: 2)))
  }

  @Test func `a hash no slot has is refused, whatever the names`() throws {
    let slots = [Self.slot(1, "Synthetic", 0x5E)]
    try expectEqual(LocalMapping.map(channel: Self.channel(hash: "5f"), deviceChannels: slots),
                    .refused(.channelNotOnDevice))
  }

  @Test func `one slot with the hash and another name is refused`() throws {
    let slots = [Self.slot(1, "Something else", 0x5F)]
    try expectEqual(LocalMapping.map(channel: Self.channel(hash: "5f"), deviceChannels: slots),
                    .refused(.channelNameMismatch))
  }

  @Test func `without the Backend's hash there is no local channel send and no slot is guessed`() throws {
    let slots = [Self.slot(0, "Synthetic", 0x5F)]
    try expectEqual(LocalMapping.map(channel: Self.channel(hash: nil), deviceChannels: slots),
                    .refused(.channelHashUnknown))
  }

  // MARK: Targets

  @Test func `a target maps through the Backend list entry with its id`() throws {
    let contacts = try [Self.contact("cnt_other", prefix: "999999"), Self.contact("cnt_peer", prefix: "abcdef")]
    let channels = try [Self.channel("chan_a", name: "Synthetic", hash: "5f")]
    let keys = [Self.key([0x99, 0x99, 0x99]), Self.key([0xAB, 0xCD, 0xEF])]
    let slots = [Self.slot(4, "Synthetic", 0x5F)]
    let map = { (target: Target) in
      LocalMapping.map(target, contacts: contacts, channels: channels, deviceContactKeys: keys, deviceChannels: slots)
    }
    expectEqual(map(Target(kind: .contact, id: "cnt_peer")), .mapped(.contact(publicKey: Self.key([0xAB, 0xCD, 0xEF]))))
    expectEqual(map(Target(kind: .channel, id: "chan_a")), .mapped(.channel(slot: 4)))
    expectEqual(map(Target(kind: .contact, id: "cnt_missing")), .refused(.targetUnknown))
    expectEqual(map(Target(kind: .channel, id: "chan_missing")), .refused(.targetUnknown))
    // A channel id is never looked up among contacts, nor the other way round.
    expectEqual(map(Target(kind: .channel, id: "cnt_peer")), .refused(.targetUnknown))
  }

  @Test func `the contract's channel fixture carries the hash the mapping compares`() throws {
    let page = try JSONDecoder().decode(Page<Channel>.self, from: Contract.fixture("channels-list"))
    let quiet = try unwrap(page.items.first { $0.visibility == .private })
    expectEqual(LocalMapping.map(channel: quiet, deviceChannels: [Self.slot(7, quiet.name, 0x5F)]),
                .mapped(.channel(slot: 7)))
  }
}
