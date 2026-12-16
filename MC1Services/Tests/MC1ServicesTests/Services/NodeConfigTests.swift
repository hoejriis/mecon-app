import Foundation
@testable import MC1Services
import Testing

@Suite("MeshCoreNodeConfig Decoding")
struct NodeConfigTests {
  // MARK: - Test data

  /// Full config export fixture with synthetic test data.
  private static let fullConfigJSON = Data("""
  {
    "name": "TestNode-2",
    "public_key": "d4f5a6b7c8d9e0f1a2b3c4d5e6f7a8b9",
    "private_key": "1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d",
    "radio_settings": {
      "frequency": 910525,
      "bandwidth": 62500,
      "spreading_factor": 7,
      "coding_rate": 5,
      "tx_power": 22
    },
    "position_settings": {
      "latitude": "0.0",
      "longitude": "0.0"
    },
    "other_settings": {
      "manual_add_contacts": 0,
      "advert_location_policy": 0
    },
    "channels": [
      { "name": "General", "secret": "aa11bb22cc33dd44ee55ff6600778899" },
      { "name": "Alpha", "secret": "11223344556677889900aabbccddeeff" },
      { "name": "#bravo", "secret": "ffeeddccbbaa99887766554433221100" },
      { "name": "Charlie", "secret": "abcdef0123456789abcdef0123456789" },
      { "name": "#delta", "secret": "0123456789abcdef0123456789abcdef" },
      { "name": "Echo", "secret": "deadbeef01234567deadbeef01234567" }
    ],
    "contacts": [
      {
        "type": 3,
        "name": "Base-W (Room)",
        "custom_name": null,
        "public_key": "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6",
        "flags": 0,
        "latitude": "40.7128",
        "longitude": "-74.006",
        "last_advert": 1767392516,
        "last_modified": 1767392535,
        "out_path": null
      },
      {
        "type": 2,
        "name": "Base-NW (Repeater)",
        "custom_name": null,
        "public_key": "f6e5d4c3b2a1f6e5d4c3b2a1f6e5d4c3b2a1f6e5d4c3b2a1f6e5d4c3b2a1f6e5",
        "flags": 0,
        "latitude": "34.0522",
        "longitude": "-118.2437",
        "last_advert": 1768515147,
        "last_modified": 1768515165,
        "out_path": null
      },
      {
        "type": 1,
        "name": "TestNode-1",
        "custom_name": null,
        "public_key": "0102030405060708091011121314151617181920212223242526272829303132",
        "flags": 0,
        "latitude": "0.0",
        "longitude": "0.0",
        "last_advert": 1770439152,
        "last_modified": 1770439154,
        "out_path": ""
      }
    ]
  }
  """.utf8)

  /// Channels-only export fixture.
  private static let channelsOnlyJSON = Data("""
  {
    "channels": [
      { "name": "General", "secret": "aa11bb22cc33dd44ee55ff6600778899" },
      { "name": "Alpha", "secret": "11223344556677889900aabbccddeeff" },
      { "name": "#bravo", "secret": "ffeeddccbbaa99887766554433221100" },
      { "name": "Charlie", "secret": "abcdef0123456789abcdef0123456789" },
      { "name": "#delta", "secret": "0123456789abcdef0123456789abcdef" },
      { "name": "Echo", "secret": "deadbeef01234567deadbeef01234567" }
    ]
  }
  """.utf8)

  /// Contacts-only export fixture.
  private static let contactsOnlyJSON = Data("""
  {
    "contacts": [
      {
        "type": 3,
        "name": "Base-W (Room)",
        "custom_name": null,
        "public_key": "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6",
        "flags": 0,
        "latitude": "40.7128",
        "longitude": "-74.006",
        "last_advert": 1767392516,
        "last_modified": 1767392535,
        "out_path": null
      },
      {
        "type": 1,
        "name": "TestNode-1",
        "custom_name": null,
        "public_key": "0102030405060708091011121314151617181920212223242526272829303132",
        "flags": 0,
        "latitude": "0.0",
        "longitude": "0.0",
        "last_advert": 1770439152,
        "last_modified": 1770439154,
        "out_path": ""
      }
    ]
  }
  """.utf8)

  private static let decoder = JSONDecoder()

  @Test
  func `Full config decodes all sections and round-trips through JSON`() throws {
    let config = try Self.decoder.decode(MeshCoreNodeConfig.self, from: Self.fullConfigJSON)

    #expect(config.name == "TestNode-2")
    #expect(config.publicKey == "d4f5a6b7c8d9e0f1a2b3c4d5e6f7a8b9")
    #expect(config.privateKey == "1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d")

    let radio = try #require(config.radioSettings)
    #expect(radio.frequency == 910_525)
    #expect(radio.bandwidth == 62500)
    #expect(radio.spreadingFactor == 7)
    #expect(radio.codingRate == 5)
    #expect(radio.txPower == 22)

    let position = try #require(config.positionSettings)
    #expect(position.latitude == "0.0")
    #expect(position.longitude == "0.0")
    #expect(position.isZero)

    let other = try #require(config.otherSettings)
    #expect(other.manualAddContacts == 0)
    #expect(other.advertLocationPolicy == 0)
    #expect(other.telemetryModeBase == nil)
    #expect(other.telemetryModeLocation == nil)
    #expect(other.telemetryModeEnvironment == nil)
    #expect(other.multiAcks == nil)
    #expect(other.advertisementType == nil)

    let channels = try #require(config.channels)
    #expect(channels.count == 6)
    #expect(channels[0].name == "General")
    #expect(channels[0].secret == "aa11bb22cc33dd44ee55ff6600778899")
    #expect(channels[2].name == "#bravo")

    let contacts = try #require(config.contacts)
    #expect(contacts.count == 3)
    #expect(contacts[0].type == 3)
    #expect(contacts[0].customName == nil)
    #expect(contacts[0].outPath == nil)
    #expect(contacts[0].lastAdvert == 1_767_392_516)
    #expect(contacts[0].lastModified == 1_767_392_535)
    #expect(contacts[1].type == 2)
    #expect(contacts[2].type == 1)
    #expect(contacts[2].outPath == "")

    let encoded = try JSONEncoder().encode(config)
    let decoded = try Self.decoder.decode(MeshCoreNodeConfig.self, from: encoded)
    #expect(decoded.name == config.name)
    #expect(decoded.publicKey == config.publicKey)
    #expect(decoded.privateKey == config.privateKey)
    #expect(decoded.radioSettings == config.radioSettings)
    #expect(decoded.positionSettings == config.positionSettings)
    #expect(decoded.otherSettings == config.otherSettings)
    #expect(decoded.channels == config.channels)
    #expect(decoded.contacts == config.contacts)
  }

  @Test
  func `Partial and empty JSON configs leave absent sections nil`() throws {
    let channelsOnly = try Self.decoder.decode(MeshCoreNodeConfig.self, from: Self.channelsOnlyJSON)
    #expect(channelsOnly.name == nil)
    #expect(channelsOnly.radioSettings == nil)
    #expect(channelsOnly.contacts == nil)
    #expect(channelsOnly.channels?.count == 6)

    let contactsOnly = try Self.decoder.decode(MeshCoreNodeConfig.self, from: Self.contactsOnlyJSON)
    #expect(contactsOnly.channels == nil)
    #expect(contactsOnly.contacts?.count == 2)
    #expect(contactsOnly.contacts?[0].outPath == nil)
    #expect(contactsOnly.contacts?[1].outPath == "")

    let empty = try Self.decoder.decode(MeshCoreNodeConfig.self, from: Data("{}".utf8))
    #expect(empty.name == nil)
    #expect(empty.publicKey == nil)
    #expect(empty.privateKey == nil)
    #expect(empty.radioSettings == nil)
    #expect(empty.positionSettings == nil)
    #expect(empty.otherSettings == nil)
    #expect(empty.channels == nil)
    #expect(empty.contacts == nil)
  }

  @Test
  func `ContactConfig encodes nil customName and outPath as explicit null and non-nil as values`() throws {
    let nilContact = MeshCoreNodeConfig.ContactConfig(
      type: 1, name: "Test",
      publicKey: "aabb", flags: 0,
      latitude: "0.0", longitude: "0.0",
      lastAdvert: 0, lastModified: 0
    )

    let nilData = try JSONEncoder().encode(nilContact)
    let nilJSON = try #require(JSONSerialization.jsonObject(with: nilData) as? [String: Any])
    #expect(nilJSON["custom_name"] is NSNull)
    #expect(nilJSON["out_path"] is NSNull)

    let populatedContact = MeshCoreNodeConfig.ContactConfig(
      type: 1, name: "Test", customName: "Nick",
      publicKey: "aabb", flags: 0,
      latitude: "0.0", longitude: "0.0",
      lastAdvert: 0, lastModified: 0,
      outPath: "aabbcc"
    )
    let populatedData = try JSONEncoder().encode(populatedContact)
    let populatedJSON = try #require(JSONSerialization.jsonObject(with: populatedData) as? [String: Any])
    #expect(populatedJSON["custom_name"] as? String == "Nick")
    #expect(populatedJSON["out_path"] as? String == "aabbcc")
    let decoded = try Self.decoder.decode(MeshCoreNodeConfig.ContactConfig.self, from: populatedData)
    #expect(decoded.customName == "Nick")
    #expect(decoded.outPath == "aabbcc")
  }

  @Test
  func `OtherSettings with all 7 fields round-trips correctly`() throws {
    let json = Data("""
    {
      "other_settings": {
        "manual_add_contacts": 1,
        "advert_location_policy": 2,
        "telemetry_mode_base": 3,
        "telemetry_mode_location": 4,
        "telemetry_mode_environment": 5,
        "multi_acks": 6,
        "advertisement_type": 7
      }
    }
    """.utf8)

    let config = try Self.decoder.decode(MeshCoreNodeConfig.self, from: json)
    let other = try #require(config.otherSettings)

    #expect(other.manualAddContacts == 1)
    #expect(other.advertLocationPolicy == 2)
    #expect(other.telemetryModeBase == 3)
    #expect(other.telemetryModeLocation == 4)
    #expect(other.telemetryModeEnvironment == 5)
    #expect(other.multiAcks == 6)
    #expect(other.advertisementType == 7)

    let encoded = try JSONEncoder().encode(config)
    let decoded = try Self.decoder.decode(MeshCoreNodeConfig.self, from: encoded)
    #expect(decoded.otherSettings == other)
  }
}
