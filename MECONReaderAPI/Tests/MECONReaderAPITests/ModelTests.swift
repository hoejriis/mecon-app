import Foundation
@testable import MECONReaderAPI
import MECONReaderClient
import Testing

@Suite(.timeLimit(.minutes(1))) struct ModelTests {
  private func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
    try JSONDecoder().decode(type, from: jsonData(object))
  }

  private func assertRejected(_ type: (some Decodable).Type, _ object: Any, _ note: String) {
    try expectThrows(decode(type, object), note)
  }

  // MARK: Every fixture is classified

  /// Fixtures this package models, with the decoder that must accept each.
  private var modelled: [String: (Data) throws -> Void] {
    func d(_ t: (some Decodable).Type) -> (Data) throws -> Void {
      { _ = try JSONDecoder().decode(t, from: $0) }
    }
    return [
      "health": d(Health.self),
      "session-device-user": d(Session.self), "session-no-devices": d(Session.self),
      "devices-empty": d(Page<Device>.self), "devices-one": d(Page<Device>.self),
      "conversations-merged-pair": d(Page<Conversation>.self), "conversation-one": d(Conversation.self),
      "messages-channel-null-identity": d(Page<Message>.self),
      "event-session-revoked": d(EventEnvelope.self),
      "error-401": d(APIErrorBody.self), "error-403": d(APIErrorBody.self),
      "error-404-conversation": d(APIErrorBody.self), "error-410-events": d(APIErrorBody.self),
      "send-refusal-over-budget": d(APIErrorBody.self),
      "login-started": d(LoginStarted.self), "login-pending": d(LoginState.self),
      "login-approved": d(LoginState.self), "login-delivered": d(LoginState.self),
      "login-expired": d(LoginState.self),
      "channels-list": d(Page<Channel>.self), "channels-list-no-hash": d(Page<Channel>.self),
      "send-options": d(SendOptions.self), "send-options-relay": d(SendOptions.self),
      "send-attempt-device-unknown": d(SendAttempt.self), "send-attempt-relayed": d(SendAttempt.self),
      "send-attempt-unsupported-transmitted": d(SendAttempt.self),
      "local-send-record": d(LocalSendRecord.self),
      "contact-write-queued": d(ContactWrite.self), "device-write-failed": d(DeviceWrite.self),
      "channel-catalogue": d(Page<ChannelCatalogueEntry>.self), "channel-invite": d(ChannelInvite.self),
      "lease-issued": d(LeaseIssued.self), "lease-keys": d(LeaseKeyList.self),
      "session-agent-token": d(Session.self),
      "coverage-sources": d(CoverageSourceList.self), "coverage-credential-issued": d(IssuedCoverageCredential.self),
      "coverage-consent": d(CoverageConsent.self),
      "native-push-registration": d(NativePushRegistration.self),
      "assignment-offers": d(Page<AssignmentOffer>.self),
    ]
  }

  /// Fixtures of operations this package does not implement (see the README).
  private let notModelled: Set<String> = [
    "push-key", "push-subscription",
  ]

  @Test func `every fixture is either modelled or explicitly listed as not`() throws {
    let names = try FileManager.default.contentsOfDirectory(atPath: Contract.fixtures.path)
      .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
    let unclassified = Set(names).subtracting(modelled.keys).subtracting(notModelled)
    expectEqual(unclassified, [], "new fixture: model it or list it as not modelled")
    expectEqual(Set(modelled.keys).subtracting(names), [])
  }

  @Test func `every modelled fixture decodes`() throws {
    for (name, decode) in modelled {
      try expectNoThrow(decode(Contract.fixture(name)), name)
    }
  }

  // MARK: Valid fixtures carry what they say

  @Test func `health session and lists`() throws {
    let health = try JSONDecoder().decode(Health.self, from: Contract.fixture("health"))
    expectEqual(health.status, .ok)

    let session = try JSONDecoder().decode(Session.self, from: Contract.fixture("session-device-user"))
    expectEqual(session.user.id, "usr_synthetic_alice")
    expectEqual(session.capabilities.states["devices"], .available)
    expectEqual(session.contractVersion, "1.0")
    expectEqual(ReaderCapabilities(session: session).state(.sendExtensions), .unavailable)

    let devices = try JSONDecoder().decode(Page<Device>.self, from: Contract.fixture("devices-one"))
    expectEqual(devices.items.first?.role, .companion)
    expectEqual(devices.items.first?.batteryPercent, 82)
    expectNil(devices.nextCursor)

    let messages = try JSONDecoder().decode(Page<Message>.self, from: Contract.fixture("messages-channel-null-identity"))
    expectNil(messages.items[0].identityID)
    expectEqual(messages.items[1].attemptID, "att_demo_0001")

    let gone = try JSONDecoder().decode(APIErrorBody.self, from: Contract.fixture("error-410-events"))
    expectEqual(gone.code, "cursor_expired")
    expectEqual(gone.requestID, "req_demo_0410")
  }

  @Test func `timestamps with and without fractional seconds`() {
    expectEqual(Timestamp.parse("2030-01-01T00:00:00Z"), Timestamp.parse("2030-01-01T00:00:00.000Z"))
    expectNil(Timestamp.parse("yesterday"))
  }

  // MARK: Unknown members are tolerated

  @Test func `unknown extra members are ignored`() throws {
    var session = try Contract.fixtureObject("session-device-user")
    session["future_member"] = ["a": 1]
    var user = try unwrap(session["user"] as? [String: Any]); user["x"] = true; session["user"] = user
    try expectNoThrow(decode(Session.self, session))

    var health = try Contract.fixtureObject("health"); health["build"] = "later"
    try expectNoThrow(decode(Health.self, health))

    var device = try unwrap(((Contract.fixtureObject("devices-one"))["items"] as? [[String: Any]])?.first)
    device["new"] = 1
    try expectNoThrow(decode(Device.self, device))
  }

  @Test func `unread_count_capped is optional and false when absent`() throws {
    var conversation = try Contract.fixtureObject("conversation-one")
    conversation["unread_count_capped"] = nil
    #expect(try decode(Conversation.self, conversation).unreadCountCapped == false)
    conversation["unread_count_capped"] = false
    #expect(try decode(Conversation.self, conversation).unreadCountCapped == false)
    conversation["unread_count_capped"] = true
    let capped = try decode(Conversation.self, conversation)
    #expect(capped.unreadCountCapped == true)
    #expect(capped.unreadCount == 2)
    conversation["unread_count_capped"] = "true"
    assertRejected(Conversation.self, conversation, "string for boolean")
  }

  @Test func `additional capability members are kept`() throws {
    var session = try Contract.fixtureObject("session-device-user")
    var caps = try unwrap(session["capabilities"] as? [String: Any])
    caps["web_push"] = "available"; caps["future_thing"] = "forbidden"
    session["capabilities"] = caps
    let decoded = try decode(Session.self, session)
    let capabilities = ReaderCapabilities(session: decoded)
    expectEqual(capabilities.state(.webPush), .available)
    expectEqual(capabilities.states["future_thing"], .forbidden)
  }

  @Test func `unknown event kind never fails decoding`() throws {
    var event = try Contract.fixtureObject("event-session-revoked")
    event["kind"] = "typing_started"
    let decoded = try decode(EventEnvelope.self, event)
    expectEqual(decoded.kind, .unknown(type: "typing_started"))
    for kind in ["message", "conversation", "device_status", "attempt_status", "authorization_changed", "resync_required", "session_revoked"] {
      event["kind"] = kind
      try expectEqual(decode(EventEnvelope.self, event).kind.wireValue, kind)
    }
    event["resource_id"] = nil
    try expectNil(decode(EventEnvelope.self, event).resourceID)
  }

  // MARK: Missing required members and wrong types fail

  @Test func `missing required members fail`() throws {
    func without(_ fixture: String, _ keys: [String]) throws -> [String: Any] {
      var object = try Contract.fixtureObject(fixture)
      for key in keys {
        object[key] = nil
      }
      return object
    }
    for key in ["status", "commit"] {
      try assertRejected(Health.self, without("health", [key]), "health.\(key)")
    }
    for key in ["user", "capabilities", "contract_version", "csrf_token", "expires_at"] {
      try assertRejected(Session.self, without("session-device-user", [key]), "session.\(key)")
    }
    for key in ["items", "next_cursor", "as_of"] {
      try assertRejected(Page<Device>.self, without("devices-one", [key]), "page.\(key)")
    }
    for key in ["id", "identity_id", "target", "title", "unread_count", "last_activity_at"] {
      try assertRejected(Conversation.self, without("conversation-one", [key]), "conversation.\(key)")
    }
    for key in ["code", "message", "request_id", "retryable"] {
      try assertRejected(APIErrorBody.self, without("error-401", [key]), "error.\(key)")
    }
    for key in ["event_id", "kind", "occurred_at", "version"] {
      try assertRejected(EventEnvelope.self, without("event-session-revoked", [key]), "event.\(key)")
    }
    var session = try Contract.fixtureObject("session-device-user")
    var caps = try unwrap(session["capabilities"] as? [String: Any]); caps["events"] = nil
    session["capabilities"] = caps
    assertRejected(Session.self, session, "required capability member events")
  }

  /// The members that must be there and may be null, by the schema they are in. Read as null, an absent one would be a silent wrong answer:
  /// a last page, a lease key without an end.
  @Test func `an absent member that may be null is refused, and a null is not`() throws {
    func reads(_ type: (some Decodable).Type, _ object: [String: Any], _ path: String...) throws {
      try expectNoThrow(decode(type, set(object, path[...], NSNull())), "\(type) \(path) null")
      try assertRejected(type, set(object, path[...], nil), "\(type) \(path) absent")
    }
    func set(_ value: Any, _ path: ArraySlice<String>, _ new: Any?) throws -> [String: Any] {
      var object = try unwrap(value as? [String: Any]); let key = try unwrap(path.first)
      object[key] = path.count == 1 ? new : try set(unwrap(object[key]), path.dropFirst(), new)
      return object
    }
    func first(_ fixture: String) throws -> [String: Any] {
      try unwrap((Contract.fixtureObject(fixture)["items"] as? [[String: Any]])?.first)
    }
    let time = "2030-01-01T00:00:00Z"
    try reads(Health.self, Contract.fixtureObject("health"), "commit")
    try reads(Page<Device>.self, Contract.fixtureObject("devices-one"), "next_cursor")
    try reads(CoverageSourceList.self, Contract.fixtureObject("coverage-sources"), "next_cursor")
    try reads(Identity.self, ["id": "i", "display_name": "n", "public_key_prefix": "0a1b2c3d4e5f", "device_id": "d", "can_send": true], "device_id")
    var message = try first("messages-channel-null-identity"); message["heard"] = ["count": 1, "first_heard_at": time]
    try reads(Message.self, message, "identity_id")
    try reads(Message.self, message, "heard", "first_heard_at")
    let write = try Contract.fixtureObject("contact-write-queued")
    try reads(DeviceWrite.self, unwrap(write["device_write"] as? [String: Any]), "detail")
    try reads(DeviceWrite.self, unwrap(write["device_write"] as? [String: Any]), "slot")
    try reads(ContactWrite.self, write, "contact")
    try reads(Contact.self, unwrap(write["contact"] as? [String: Any]), "last_heard_at")
    let source = try first("coverage-sources")
    try reads(CoverageSource.self, source, "label")
    try reads(CoverageSource.self, source, "consent")
    let credential = try unwrap((source["credentials"] as? [[String: Any]])?.first)
    try reads(CoverageCredential.self, credential, "expires_at")
    try reads(CoverageCredential.self, credential, "revoked_at")
    let options = try Contract.fixtureObject("send-options-relay")
    try reads(SendOptions.self, options, "scope_id")
    try reads(SendOptions.self, options, "budget")
    for path in ["backend", "relay", "direct"] {
      try reads(SendOptions.self, options, "paths", path, "reason")
    }
    try reads(SendOptions.self, options, "paths", "direct", "device_id")
    try reads(LeaseKey.self, unwrap((Contract.fixtureObject("lease-keys")["keys"] as? [[String: Any]])?.first), "not_after")
  }

  @Test func `a member or a capability of a newer contract does not fail an answer`() throws {
    var conversation = try Contract.fixtureObject("conversation-one"); conversation["colour"] = "green"
    try expectNoThrow(decode(Conversation.self, conversation))
    // A closed object of the contract (`additionalProperties: false`).
    var options = try Contract.fixtureObject("send-options"); options["colour"] = "green"
    try expectNoThrow(decode(SendOptions.self, options))
    var session = try Contract.fixtureObject("session-device-user")
    var capabilities = try unwrap(session["capabilities"] as? [String: Any]); capabilities["telepathy"] = "forbidden"
    session["capabilities"] = capabilities
    try expectEqual(decode(Session.self, session).capabilities.states["telepathy"], .forbidden)
    // Named members keep their wire name.
    capabilities["send_extensions"] = "available"; session["capabilities"] = capabilities
    try expectEqual(decode(Session.self, session).capabilities.states["send_extensions"], .available)
  }

  /// `same` finds the app's value by its name on the wire, at run time: a value the contract gains must be added here too.
  @Test func `the closed enums have the contract's values`() {
    func names<E: CaseIterable & RawRepresentable<String>>(_: E.Type) -> [String] {
      E.allCases.map(\.rawValue)
    }
    func knows<E: RawRepresentable<String>>(_: E.Type, _ values: [String]) {
      expectEqual(values.filter { E(rawValue: $0) == nil }, [], "\(E.self)")
    }
    typealias Schemas = Components.Schemas
    knows(Health.Status.self, names(Schemas.Health.StatusPayload.self))
    knows(CapabilityState.self, names(Schemas.CapabilityState.self))
    knows(LoginState.State.self, names(Schemas.LoginState.StatePayload.self))
    knows(Device.Role.self, names(Schemas.Device.RolePayload.self))
    knows(Device.Reachability.self, names(Schemas.Device.ReachabilityPayload.self))
    knows(Identity.SendAuthorization.self, names(Schemas.Identity.SendAuthorizationPayload.self))
    knows(Identity.Paths.Backend.self, names(Schemas.Identity.PathsPayload.BackendPayload.self))
    knows(Identity.Paths.Direct.self, names(Schemas.Identity.PathsPayload.DirectPayload.self))
    knows(Target.Kind.self, names(Schemas.Target.KindPayload.self))
    knows(Message.Direction.self, names(Schemas.Message.DirectionPayload.self))
    knows(Message.SourcePath.self, names(Schemas.Message.SourcePathPayload.self))
    knows(Message.Content.Kind.self, names(Schemas.Message.ContentPayload.KindPayload.self))
    knows(Channel.Visibility.self, names(Schemas.Channel.VisibilityPayload.self))
    knows(Channel.Visibility.self, names(Schemas.ChannelCatalogueEntry.VisibilityPayload.self))
    knows(SendOptions.Authorization.self, names(Schemas.SendOptions.SendAuthorizationPayload.self))
    knows(SendAttempt.Evidence.Source.self, names(Schemas.SendAttempt.StatusEvidencePayload.SourcePayload.self))
    knows(DeviceWriteKind.self, names(Schemas.DeviceWriteKind.self))
    knows(CoverageCredential.State.self, names(Schemas.CoverageCredential.StatePayload.self))
    knows(CoverageSource.State.self, names(Schemas.CoverageSource.StatePayload.self))
  }

  @Test func `wrong types and out of schema values fail`() throws {
    var conversation = try Contract.fixtureObject("conversation-one")
    conversation["unread_count"] = "2"
    assertRejected(Conversation.self, conversation, "string for integer")
    conversation["unread_count"] = -1
    assertRejected(Conversation.self, conversation, "negative unread_count")

    var device = try unwrap(((Contract.fixtureObject("devices-one"))["items"] as? [[String: Any]])?.first)
    device["role"] = "toaster"; assertRejected(Device.self, device, "role outside enum")
    device["role"] = "companion"; device["battery_pct"] = 101; assertRejected(Device.self, device, "battery above 100")
    device["battery_pct"] = NSNull(); try expectNoThrow(decode(Device.self, device))
    device["observed_at"] = "not a date"; assertRejected(Device.self, device, "bad timestamp")

    var session = try Contract.fixtureObject("session-device-user")
    session["contract_version"] = "2.0"; assertRejected(Session.self, session, "major 2")
    session["contract_version"] = "1."; assertRejected(Session.self, session, "empty minor")
    session["contract_version"] = "1.7"; try expectNoThrow(decode(Session.self, session))
    session["csrf_token"] = "short"; assertRejected(Session.self, session, "csrf below 16")
    var health = try Contract.fixtureObject("health")
    health["status"] = "melting"; assertRejected(Health.self, health, "status outside enum")
    var event = try Contract.fixtureObject("event-session-revoked")
    event["version"] = 0; assertRejected(EventEnvelope.self, event, "version below 1")
    event["version"] = "1"; assertRejected(EventEnvelope.self, event, "version as string")
    assertRejected(Health.self, ["status": "ok", "commit": 7], "commit as number")
  }

  // MARK: Identity (no fixture exists for it)

  @Test func `test identity`() throws {
    let base: [String: Any] = [
      "id": "ident_synthetic_1", "display_name": "Synthetic", "public_key_prefix": "ab12cd34",
      "device_id": NSNull(), "can_send": false,
    ]
    let plain = try decode(Identity.self, base)
    expectNil(plain.deviceID); expectNil(plain.primary)

    var full = base
    full["device_id"] = "dev_synthetic_c1"; full["can_send"] = true; full["primary"] = true
    full["send_authorization"] = "authorized"
    full["paths"] = ["backend": "available", "direct": "permitted"]
    let identity = try decode(Identity.self, full)
    expectEqual(identity.paths?.direct, .permitted)

    var bad = base; bad["public_key_prefix"] = "AB12"; assertRejected(Identity.self, bad, "uppercase prefix")
    bad["public_key_prefix"] = "a"; assertRejected(Identity.self, bad, "prefix too short")
    bad = base; bad["send_authorization"] = "sometimes"; assertRejected(Identity.self, bad, "enum")
  }

  @Test func `a length or number outside its bounds fails`() throws {
    func item(_ fixture: String) throws -> [String: Any] {
      try unwrap((Contract.fixtureObject(fixture)["items"] as? [[String: Any]])?.first)
    }
    // Each case breaks one member of an object that decodes without the change.
    func refuses(_ type: (some Decodable).Type, _ object: [String: Any], _ cases: [(String, Any)]) throws {
      try expectNoThrow(decode(type, object))
      for (key, value) in cases {
        assertRejected(type, object.merging([key: value]) { $1 }, "\(type).\(key) = \(value)")
      }
    }
    let long = String(repeating: "x", count: 129)
    try refuses(Device.self, item("devices-one"), [("id", ""), ("id", long)])
    let contact = try unwrap(Contract.fixtureObject("contact-write-queued")["contact"] as? [String: Any])
    try refuses(Contact.self, contact, [("revision", -1)])
    try refuses(DeviceWrite.self, Contract.fixtureObject("device-write-failed"), [("id", ""), ("id", long), ("identity_id", ""), ("identity_id", long)])
    let source = try item("coverage-sources")
    try refuses(CoverageSource.self, source, [("source_id", "src_1"), ("label", String(repeating: "x", count: 65))])
    let credential = try unwrap((source["credentials"] as? [[String: Any]])?.first)
    try refuses(CoverageCredential.self, credential, [("id", ""), ("id", long)])
    let consent = try Contract.fixtureObject("coverage-consent")
    try refuses(CoverageConsent.self, consent, [("source_id", "src_1"), ("granted_by", ""), ("granted_by", String(repeating: "x", count: 65))])
  }

  @Test func `an inbound message carries a packet hash`() throws {
    // Draft 26: `packet_hash` is defined for inbound messages as well; same pattern, no outbound-only restriction.
    var message = try unwrap(((Contract.fixtureObject("messages-channel-null-identity"))["items"] as? [[String: Any]])?.last)
    message["packet_hash"] = "A1B2C3D4E5F60718"
    try expectEqual(decode(Message.self, message).packetHash, "A1B2C3D4E5F60718")
    message["packet_hash"] = NSNull()
    try expectNil(decode(Message.self, message).packetHash)
    message["packet_hash"] = nil
    try expectNil(decode(Message.self, message).packetHash)
    message["packet_hash"] = "A1B2C3D4E5F6071"
    assertRejected(Message.self, message, "15 digits")
    message["packet_hash"] = "G1B2C3D4E5F60718"
    assertRejected(Message.self, message, "non-hex digit")
  }

  @Test func `packet hash pattern and heard`() throws {
    var message = try unwrap(((Contract.fixtureObject("messages-channel-null-identity"))["items"] as? [[String: Any]])?.last)
    message["packet_hash"] = "0123456789ABCDEF"
    message["heard"] = ["count": 2, "first_heard_at": NSNull()]
    message["relay_origin"] = ["id": "dev_synthetic_r1", "label": "Synthetic repeater"]
    let decoded = try decode(Message.self, message)
    expectEqual(decoded.heard?.count, 2)
    expectEqual(decoded.relayOrigin?.label, "Synthetic repeater")
    message["packet_hash"] = "0123456789abcdef"
    assertRejected(Message.self, message, "lowercase hash")
    message["packet_hash"] = "0123456789ABCDEF"; message["heard"] = ["count": -1, "first_heard_at": NSNull()]
    assertRejected(Message.self, message, "heard.count below 0")
  }
}
