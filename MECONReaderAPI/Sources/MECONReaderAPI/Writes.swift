import Foundation
import MECONReaderClient

// Contact and channel writes (contract `writes`, served only with the capability
// `contact_channel_writes`): `POST /contacts`, `PATCH` and `DELETE /contacts/{id}`,
// `POST /channels`, `GET /channel-catalogue`, `DELETE /channels/{id}`,
// `POST /channels/{id}/invites` and `GET /device-writes/{id}`.
//
// A write is accepted before it reaches the Companion, so an accepted write says nothing
// about the Companion until its `DeviceWrite.status` is `applied`. A repeat after an ambiguous
// failure (5xx, timeout, unreadable answer) is safe only with the same `Idempotency-Key`.

private func isLowerHex(_ text: String, count: Int) -> Bool {
  text.utf8.count == count && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

// MARK: Device writes

/// What the Companion did with a write. A value this package does not know decodes as
/// `unknown`, which is neither applied nor failed: nothing is shown as done until the
/// Backend says `applied`.
public enum DeviceWriteStatus: String, Sendable, Equatable {
  /// The Companion is offline; the write waits.
  case queued
  case applied
  /// The write did not happen and left the contact or channel as it was.
  case failed
  case unknown

  /// Whether nothing more is expected. `unknown` is not final: read the write again.
  public var isFinal: Bool {
    self == .applied || self == .failed
  }
}

public enum DeviceWriteKind: String, Sendable, Equatable {
  case contactAdd = "contact_add"
  case contactRemove = "contact_remove"
  case channelAdd = "channel_add"
  case channelLeave = "channel_leave"
}

/// `DeviceWrite`: what a contact or channel write did on one identity's Companion.
public struct DeviceWrite: ReaderAPIAnswer, Sendable, Equatable {
  public var id: String
  public var kind: DeviceWriteKind
  public var identityID: String
  public var target: Target
  public var status: DeviceWriteStatus
  /// For a failed write: the reason code, a colon and words (`device_full: <name>`). Never a key.
  public var detail: String?
  /// The channel's slot once a channel write is applied.
  public var slot: Int?
  public var createdAt: Timestamp
  public var updatedAt: Timestamp

  /// Whether the Backend says the Companion carries the change.
  public var isApplied: Bool {
    status == .applied
  }

  /// The reason code that starts `detail` (for example `no_free_slot`), if any.
  public var reasonCode: String? {
    guard let detail, let colon = detail.firstIndex(of: ":") else { return nil }
    let code = detail[..<colon]
    return code.isEmpty || code.contains(" ") ? nil : String(code)
  }

  public init(_ answer: Components.Schemas.DeviceWrite) throws {
    id = answer.id
    kind = try same(answer.kind)
    identityID = answer.identityId
    target = try Target(answer.target)
    status = DeviceWriteStatus(rawValue: answer.status) ?? .unknown
    detail = answer.detail.value
    slot = answer.slot.value
    createdAt = answer.createdAt
    updatedAt = answer.updatedAt
    try check((1...128).contains(id.count) && (1...128).contains(identityID.count), "id outside 1 to 128 characters")
    try check((slot ?? 1) >= 1, "slot below 1")
  }
}

/// The answer to `POST /contacts` and `DELETE /contacts/{id}`.
public struct ContactWrite: ReaderAPIAnswer, Sendable, Equatable {
  /// The contact as the caller now sees it; nil when a removal left it unlisted.
  public var contact: Contact?
  public var deviceWrite: DeviceWrite

  public init(_ answer: Components.Schemas.ContactWrite) throws {
    contact = try answer.contact.value.map(Contact.init)
    deviceWrite = try DeviceWrite(answer.deviceWrite)
  }
}

/// The answer to `POST /channels` and `DELETE /channels/{id}`.
public struct ChannelWrite: ReaderAPIAnswer, Sendable, Equatable {
  /// The channel as the caller now sees it; nil when leaving left it unlisted.
  public var channel: Channel?
  public var deviceWrite: DeviceWrite

  public init(_ answer: Components.Schemas.ChannelWrite) throws {
    channel = try answer.channel.value.map(Channel.init)
    deviceWrite = try DeviceWrite(answer.deviceWrite)
  }
}

// MARK: Sources

/// Where an added contact comes from (`ContactSource`).
public enum ContactSource: Sendable, Equatable {
  /// A contact the caller can already see (`Contact.id`).
  case contact(id: String)
  /// A full public key (64 lowercase hex digits) and the name to show until the node
  /// advertises its own (1 to 32 UTF-8 bytes).
  case publicKey(String, name: String)
  /// A contact link or QR text, `mecon-contact:v1?key=...&name=...` (1 to 512 characters).
  case link(String)

  func validate() throws {
    switch self {
    case let .contact(id): try ReaderAPIClient.checkOpaqueID(id, "contact_id")
    case let .publicKey(key, name):
      guard isLowerHex(key, count: 64) else {
        throw ReaderAPIError.invalidArgument("public_key must be 64 lowercase hex digits")
      }
      guard (1...32).contains(name.utf8.count) else {
        throw ReaderAPIError.invalidArgument("name must be 1 to 32 UTF-8 bytes")
      }
    case let .link(link):
      guard (1...512).contains(link.count) else {
        throw ReaderAPIError.invalidArgument("link must be 1 to 512 characters")
      }
    }
  }
}

/// Where an added channel comes from (`ChannelSource`). The key of `.key` is write-only:
/// it is sent once and this type never prints it.
public enum ChannelSource: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
  /// A channel of the caller's catalogue.
  case catalogue(channelID: String)
  /// A private channel by name (1 to 32 UTF-8 bytes) and 16-byte key (32 lowercase hex digits).
  case key(name: String, key: String)
  /// An invite link or QR text, `mecon-channel:v1?invite=<token>` (1 to 512 characters).
  case invite(String)

  public var description: String {
    switch self {
    case let .catalogue(id): "ChannelSource.catalogue(\(id))"
    case let .key(name, _): "ChannelSource.key(name: \(name), key: <redacted>)"
    case .invite: "ChannelSource.invite(<redacted>)"
    }
  }

  public var debugDescription: String {
    description
  }

  func validate() throws {
    switch self {
    case let .catalogue(id): try ReaderAPIClient.checkOpaqueID(id, "channel_id")
    case let .key(name, key):
      guard (1...32).contains(name.utf8.count) else {
        throw ReaderAPIError.invalidArgument("name must be 1 to 32 UTF-8 bytes")
      }
      // The message never carries the key.
      guard isLowerHex(key, count: 32) else {
        throw ReaderAPIError.invalidArgument("key must be 32 lowercase hex digits")
      }
    case let .invite(invite):
      guard (1...512).contains(invite.count) else {
        throw ReaderAPIError.invalidArgument("invite must be 1 to 512 characters")
      }
    }
  }
}

// MARK: Contact update

/// What `PATCH /contacts/{id}` changes. At least one of `label` and `favourite` is given.
public struct ContactUpdate: Sendable, Equatable {
  public enum Label: Sendable, Equatable {
    /// Sets the caller's own label: not empty after trimming, at most 64 UTF-8 bytes.
    case set(String)
    /// Sends `label: null`.
    case clear
  }

  public var label: Label?
  public var favourite: Bool?
  /// Applied only when it equals the caller's current `revision` of the contact; otherwise
  /// the Backend answers 409 `revision_conflict` and changes nothing.
  public var expectedRevision: Int?

  public init(label: Label? = nil, favourite: Bool? = nil, expectedRevision: Int? = nil) {
    self.label = label
    self.favourite = favourite
    self.expectedRevision = expectedRevision
  }

  func validate() throws {
    guard label != nil || favourite != nil else {
      throw ReaderAPIError.invalidArgument("a contact update needs a label or a favourite")
    }
    if case let .set(text)? = label {
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw ReaderAPIError.invalidArgument("label must not be empty")
      }
      guard text.utf8.count <= 64 else { throw ReaderAPIError.invalidArgument("label is at most 64 UTF-8 bytes") }
    }
    if let expectedRevision, expectedRevision < 0 {
      throw ReaderAPIError.invalidArgument("expected_revision must not be negative")
    }
  }
}

// MARK: Catalogue and invites

/// One channel the caller may join (`ChannelCatalogueEntry`). Never carries a key.
public struct ChannelCatalogueEntry: ReaderAPIAnswer, Sendable, Equatable {
  public var id: String
  public var name: String
  public var visibility: Channel.Visibility
  /// Whether one of the caller's Companions already carries the channel.
  public var joined: Bool
  public var hash: String?

  public init(_ answer: Components.Schemas.ChannelCatalogueEntry) throws {
    id = answer.id
    name = answer.name
    visibility = try same(answer.visibility)
    joined = answer.joined
    hash = answer.hash
    try check(hash.map { $0.count == 2 && isLowerHex($0) } ?? true, "hash must match ^[0-9a-f]{2}$")
  }
}

/// What a request may ask of an invite: a shorter life or fewer uses than the Backend would
/// give. The answer states what the Backend gave.
public struct ChannelInviteRequest: Sendable, Equatable {
  /// 1 to 604800 (7 days).
  public var expiresInSeconds: Int?
  /// At least 1.
  public var maxUses: Int?

  public init(expiresInSeconds: Int? = nil, maxUses: Int? = nil) {
    self.expiresInSeconds = expiresInSeconds
    self.maxUses = maxUses
  }

  func validate() throws {
    if let expiresInSeconds, !(1...604_800).contains(expiresInSeconds) {
      throw ReaderAPIError.invalidArgument("expires_in_s must be 1 to 604800")
    }
    if let maxUses, maxUses < 1 { throw ReaderAPIError.invalidArgument("max_uses must be at least 1") }
  }
}

/// `ChannelInvite`: a bearer link to one channel. It carries no key. It stops working at
/// `expiresAt` and after `maxUses` redemptions.
public struct ChannelInvite: ReaderAPIAnswer, Sendable, Equatable {
  public var channelID: String
  /// `mecon-channel:v1?invite=<token>`; a QR code encodes the same string.
  public var invite: String
  public var expiresAt: Timestamp
  public var maxUses: Int

  public init(_ answer: Components.Schemas.ChannelInvite) throws {
    channelID = answer.channelId
    invite = answer.invite
    expiresAt = answer.expiresAt
    maxUses = answer.maxUses
    let prefix = "mecon-channel:v1?invite="
    let token = invite.hasPrefix(prefix) ? invite.dropFirst(prefix.count) : ""
    try check((22...128).contains(token.utf8.count) && token.utf8.allSatisfy {
      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
    }, "invite must match mecon-channel:v1?invite=<22 to 128 url-safe characters>")
    try check(maxUses >= 1, "max_uses below 1")
  }
}

// MARK: Request bodies

extension Components.Schemas.ContactSource {
  init(_ source: ContactSource) {
    self = switch source {
    case let .contact(id): .case1(.init(kind: .contact, contactId: id))
    case let .publicKey(key, name): .case2(.init(kind: .publicKey, publicKey: key, name: name))
    case let .link(link): .case3(.init(kind: .link, link: link))
    }
  }
}

extension Components.Schemas.ChannelSource {
  init(_ source: ChannelSource) {
    self = switch source {
    case let .catalogue(id): .case1(.init(kind: .catalogue, channelId: id))
    case let .key(name, key): .case2(.init(kind: .key, name: name, key: key))
    case let .invite(invite): .case3(.init(kind: .invite, invite: invite))
    }
  }
}

extension Components.Schemas.ContactUpdate {
  init(_ update: ContactUpdate) {
    let label: ReaderNullable<String>? = switch update.label {
    case let .set(text)?: .init(text)
    case .clear?: .init(nil)
    case nil: nil
    }
    self.init(label: label, favourite: update.favourite, expectedRevision: update.expectedRevision)
  }
}

// MARK: Client

public extension ReaderAPIClient {
  /// `POST /contacts`: adds a contact to one identity's Companion. The answer is accepted,
  /// not done: read `deviceWrite.status`, and `getDeviceWrite` while it is `queued`.
  ///
  /// Nothing is retried. After an ambiguous failure (`isDefiniteSendRefusal` is false) the
  /// only safe follow-up is this call again with the same arguments and the same
  /// `idempotencyKey`; a new key may add the contact twice.
  func addContact(identityID: String, source: ContactSource, idempotencyKey: String) async throws -> ContactWrite {
    try Self.checkOpaqueID(identityID, "identity_id")
    try Self.checkOpaqueID(idempotencyKey, "Idempotency-Key")
    try source.validate()
    try await require(.contactChannelWrites, "addContact")
    let body = Components.Schemas.ContactAdd(identityId: identityID, source: .init(source))
    let answer = try await write(ContactWrite.init) {
      switch try await $0.addContact(headers: .init(xCSRFToken: $1, idempotencyKey: idempotencyKey), body: .json(body)) {
      case let .created(answer): try answer.body.json
      case let other: try other.ok.body.json
      }
    }
    var expectedTarget: String?
    if case let .contact(id) = source { expectedTarget = id }
    try Self.check(answer.deviceWrite, kind: .contactAdd, identity: identityID, targetKind: .contact, targetID: expectedTarget)
    if let contact = answer.contact, contact.id != answer.deviceWrite.target.id {
      throw ReaderAPIError.decoding("contact answers another target than the device write")
    }
    return answer
  }

  /// `PATCH /contacts/{id}`: the caller's own label and favourite. Nothing is sent to any
  /// Companion. Without `expectedRevision` the write is last-writer-wins.
  func updateContact(contactID: String, _ update: ContactUpdate) async throws -> Contact {
    try Self.checkOpaqueID(contactID, "contact_id")
    try update.validate()
    try await require(.contactChannelWrites, "updateContact")
    let contact = try await write(Contact.init) {
      try await $0.updateContact(path: .init(contactId: contactID), headers: .init(xCSRFToken: $1), body: .json(.init(update))).ok.body.json
    }
    guard contact.id == contactID else { throw ReaderAPIError.decoding("answer is another contact") }
    return contact
  }

  /// `DELETE /contacts/{id}?identity_id=`: removes the contact from one identity's Companion
  /// by a device write. Idempotency as for `addContact`.
  func removeContact(contactID: String, identityID: String, idempotencyKey: String) async throws -> ContactWrite {
    try Self.checkOpaqueID(contactID, "contact_id")
    try Self.checkOpaqueID(identityID, "identity_id")
    try Self.checkOpaqueID(idempotencyKey, "Idempotency-Key")
    try await require(.contactChannelWrites, "removeContact")
    let answer = try await write(ContactWrite.init) {
      switch try await $0.removeContact(
        path: .init(contactId: contactID), query: .init(identityId: identityID), headers: .init(xCSRFToken: $1, idempotencyKey: idempotencyKey)
      ) {
      case let .created(answer): try answer.body.json
      case let other: try other.ok.body.json
      }
    }
    try Self.check(answer.deviceWrite, kind: .contactRemove, identity: identityID, targetKind: .contact, targetID: contactID)
    return answer
  }

  /// `POST /channels`: puts a channel on one identity's Companion. The key of a `.key`
  /// source is write-only: it is sent once and appears in no answer or error. Idempotency
  /// as for `addContact`.
  func addChannel(identityID: String, source: ChannelSource, idempotencyKey: String) async throws -> ChannelWrite {
    try Self.checkOpaqueID(identityID, "identity_id")
    try Self.checkOpaqueID(idempotencyKey, "Idempotency-Key")
    try source.validate()
    try await require(.contactChannelWrites, "addChannel")
    let body = Components.Schemas.ChannelAdd(identityId: identityID, source: .init(source))
    let answer = try await write(ChannelWrite.init) {
      switch try await $0.addChannel(headers: .init(xCSRFToken: $1, idempotencyKey: idempotencyKey), body: .json(body)) {
      case let .created(answer): try answer.body.json
      case let other: try other.ok.body.json
      }
    }
    var expectedTarget: String?
    if case let .catalogue(id) = source { expectedTarget = id }
    try Self.check(answer.deviceWrite, kind: .channelAdd, identity: identityID, targetKind: .channel, targetID: expectedTarget)
    if let channel = answer.channel, channel.id != answer.deviceWrite.target.id {
      throw ReaderAPIError.decoding("channel answers another target than the device write")
    }
    return answer
  }

  /// `GET /channel-catalogue`: the channels the caller may join. Not paged.
  func listChannelCatalogue() async throws -> Page<ChannelCatalogueEntry> {
    try await require(.contactChannelWrites, "listChannelCatalogue")
    return try await read({ try Page<ChannelCatalogueEntry>($0.value1, $0.value2.items) }, { try await $0.listChannelCatalogue().ok.body.json })
  }

  /// `DELETE /channels/{id}?identity_id=`: takes a channel off one identity's Companion by a
  /// device write. Idempotency as for `addContact`.
  func leaveChannel(channelID: String, identityID: String, idempotencyKey: String) async throws -> ChannelWrite {
    try Self.checkOpaqueID(channelID, "channel_id")
    try Self.checkOpaqueID(identityID, "identity_id")
    try Self.checkOpaqueID(idempotencyKey, "Idempotency-Key")
    try await require(.contactChannelWrites, "leaveChannel")
    let answer = try await write(ChannelWrite.init) {
      switch try await $0.leaveChannel(
        path: .init(channelId: channelID), query: .init(identityId: identityID), headers: .init(xCSRFToken: $1, idempotencyKey: idempotencyKey)
      ) {
      case let .created(answer): try answer.body.json
      case let other: try other.ok.body.json
      }
    }
    try Self.check(answer.deviceWrite, kind: .channelLeave, identity: identityID, targetKind: .channel, targetID: channelID)
    return answer
  }

  /// `POST /channels/{id}/invites`: mints a bearer invite. Each call mints a new one and the
  /// contract has no `Idempotency-Key` here, so repeating a call after an ambiguous failure
  /// may leave an unused invite behind; the limits (7 days at most, `max_uses`) bound it.
  func createChannelInvite(channelID: String, _ request: ChannelInviteRequest = ChannelInviteRequest()) async throws -> ChannelInvite {
    try Self.checkOpaqueID(channelID, "channel_id")
    try request.validate()
    try await require(.contactChannelWrites, "createChannelInvite")
    let asks = request.expiresInSeconds != nil || request.maxUses != nil
    let body = asks ? Operations.CreateChannelInvite.Input.Body.json(.init(expiresInS: request.expiresInSeconds, maxUses: request.maxUses)) : nil
    let invite = try await write(ChannelInvite.init) {
      try await $0.createChannelInvite(path: .init(channelId: channelID), headers: .init(xCSRFToken: $1), body: body).created.body.json
    }
    guard invite.channelID == channelID else { throw ReaderAPIError.decoding("invite answers another channel") }
    return invite
  }

  /// `GET /device-writes/{id}`: what happened to a contact or channel write on its Companion.
  /// Read it again while `status` is `queued` or `unknown`.
  func getDeviceWrite(id: String) async throws -> DeviceWrite {
    try Self.checkOpaqueID(id, "write_id")
    try await require(.contactChannelWrites, "getDeviceWrite")
    let write = try await read(DeviceWrite.init) { try await $0.getDeviceWrite(path: .init(writeId: id)).ok.body.json }
    guard write.id == id else { throw ReaderAPIError.decoding("answer is another device write") }
    return write
  }

  /// A device write that answers another kind, identity or target than the request is not
  /// this request's write: the answer is unreadable, never taken as done.
  private static func check(_ write: DeviceWrite, kind: DeviceWriteKind, identity: String,
                            targetKind: Target.Kind, targetID: String?) throws {
    guard write.kind == kind else { throw ReaderAPIError.decoding("device write is \(write.kind.rawValue), not \(kind.rawValue)") }
    guard write.identityID == identity else { throw ReaderAPIError.decoding("device write is for another identity") }
    guard write.target.kind == targetKind else { throw ReaderAPIError.decoding("device write has another target kind") }
    if let targetID, write.target.id != targetID { throw ReaderAPIError.decoding("device write has another target") }
  }
}
