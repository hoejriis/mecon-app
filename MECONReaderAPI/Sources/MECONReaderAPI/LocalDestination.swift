import Foundation

// Maps a Backend conversation's target to a destination on the user's own connected
// Companion, for a send over Bluetooth that does not go through the Backend.
//
// The contract gives what is needed and nothing more: a contact conversation's
// `Target.id` is the `Contact.id`, whose `public_key_prefix` the device contact's key must
// start with; a channel conversation's `Target.id` is the `Channel.id`, whose one-byte
// `hash` is the same value the device derives from its own channel key. A destination is
// mapped only when exactly one device entry matches. There is no fallback slot, no
// guess, and nothing the user types.

/// Where a local send goes on the connected Companion.
public enum LocalDestination: Sendable, Equatable, Hashable {
  /// A contact the device holds, by its full public key.
  case contact(publicKey: Data)
  /// A channel the device holds, by its slot.
  case channel(slot: UInt8)
}

/// One channel slot of the connected Companion, as the mapping needs it.
public struct DeviceChannelSlot: Sendable, Equatable {
  public var slot: UInt8
  public var name: String
  /// The first byte of the SHA-256 of the slot's key, as the device computes it.
  public var hash: UInt8

  public init(slot: UInt8, name: String, hash: UInt8) {
    self.slot = slot
    self.name = name
    self.hash = hash
  }
}

/// Why a conversation cannot be sent locally. Each one is shown to the user; none of
/// them falls back to another destination.
public enum LocalMappingRefusal: Sendable, Equatable {
  /// The Backend does not list the conversation's contact or channel.
  case targetUnknown
  /// The contact's key prefix is too short to tell device contacts apart.
  case prefixTooShort
  /// No device contact has the contact's key.
  case contactNotOnDevice
  /// Several device contacts start with the contact's key prefix.
  case contactAmbiguous(count: Int)
  /// The Backend does not give the channel's hash, so there is nothing to compare.
  case channelHashUnknown
  /// No device channel has the channel's hash.
  case channelNotOnDevice
  /// Several device channels have the channel's hash.
  case channelAmbiguous(count: Int)
  /// The one device channel with the hash has another name.
  case channelNameMismatch
}

/// The result of mapping one target.
public enum LocalMapping: Sendable, Equatable {
  case mapped(LocalDestination)
  case refused(LocalMappingRefusal)

  /// The shortest key prefix trusted to name one contact: three bytes, as six hex digits.
  public static let minimumPrefixDigits = 6

  public var destination: LocalDestination? {
    if case let .mapped(destination) = self { destination } else { nil }
  }

  /// Maps `target` using the Backend's own lists and the connected device's tables.
  public static func map(
    _ target: Target, contacts: [Contact], channels: [Channel],
    deviceContactKeys: [Data], deviceChannels: [DeviceChannelSlot]
  ) -> LocalMapping {
    switch target.kind {
    case .contact:
      guard let contact = contacts.first(where: { $0.id == target.id }) else { return .refused(.targetUnknown) }
      return map(contact: contact, deviceContactKeys: deviceContactKeys)
    case .channel:
      guard let channel = channels.first(where: { $0.id == target.id }) else { return .refused(.targetUnknown) }
      return map(channel: channel, deviceChannels: deviceChannels)
    }
  }

  /// Maps `target` using the lists of `snapshot`; nil for a contact not among those
  /// read while some are still missing: that does not say that the Backend does not list it.
  public static func map(
    _ target: Target, in snapshot: ReadSnapshot, deviceContactKeys: [Data], deviceChannels: [DeviceChannelSlot]
  ) -> LocalMapping? {
    if target.kind == .contact, snapshot.contactsState != .loaded, !snapshot.contacts.contains(where: { $0.id == target.id }) {
      return nil
    }
    return map(target, contacts: snapshot.contacts, channels: snapshot.channels,
               deviceContactKeys: deviceContactKeys, deviceChannels: deviceChannels)
  }

  /// A contact maps only when exactly one device contact's key starts with its prefix.
  public static func map(contact: Contact, deviceContactKeys: [Data]) -> LocalMapping {
    map(contactPrefix: contact.publicKeyPrefix, deviceContactKeys: deviceContactKeys)
  }

  static func map(contactPrefix: String, deviceContactKeys: [Data]) -> LocalMapping {
    let prefix = contactPrefix.lowercased()
    guard prefix.count >= minimumPrefixDigits else { return .refused(.prefixTooShort) }
    let matches = Set(deviceContactKeys.filter { hex($0).hasPrefix(prefix) })
    guard let key = matches.first else { return .refused(.contactNotOnDevice) }
    guard matches.count == 1 else { return .refused(.contactAmbiguous(count: matches.count)) }
    return .mapped(.contact(publicKey: key))
  }

  /// A channel maps only when exactly one device slot has its hash, and that slot has
  /// its name. Two slots with the hash refuse even if only one has the name.
  public static func map(channel: Channel, deviceChannels: [DeviceChannelSlot]) -> LocalMapping {
    map(channelName: channel.name, hash: channel.hash, deviceChannels: deviceChannels)
  }

  static func map(channelName: String, hash text: String?, deviceChannels: [DeviceChannelSlot]) -> LocalMapping {
    guard let text, let hash = UInt8(text, radix: 16) else { return .refused(.channelHashUnknown) }
    let matches = deviceChannels.filter { $0.hash == hash }
    guard let slot = matches.first else { return .refused(.channelNotOnDevice) }
    guard matches.count == 1 else { return .refused(.channelAmbiguous(count: matches.count)) }
    guard normalized(slot.name) == normalized(channelName) else { return .refused(.channelNameMismatch) }
    return .mapped(.channel(slot: slot.slot))
  }

  private static func normalized(_ name: String) -> String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }
}
