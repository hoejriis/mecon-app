import Foundation
import Testing
@testable import MECONReaderAPI

@Suite(.timeLimit(.minutes(1))) struct ModelTests {
    private func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
        try JSONDecoder().decode(type, from: jsonData(object))
    }

    private func assertRejected<T: Decodable>(_ type: T.Type, _ object: Any, _ note: String) {
        expectThrows(try decode(type, object), note)
    }

    // MARK: Every fixture is classified

    /// Fixtures this package models, with the decoder that must accept each.
    private var modelled: [String: (Data) throws -> Void] {
        func d<T: Decodable>(_ t: T.Type) -> (Data) throws -> Void { { _ = try JSONDecoder().decode(t, from: $0) } }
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
        ]
    }

    /// Fixtures of operations this package does not implement (see the README).
    private let notModelled: Set<String> = [
        "assignment-offers", "channel-catalogue", "channel-invite", "channels-list", "channels-list-no-hash",
        "contact-write-queued", "device-write-failed", "lease-issued", "lease-keys", "local-send-record",
        "login-approved", "login-delivered", "login-expired", "login-pending", "login-started", "push-key",
        "push-subscription", "send-attempt-device-unknown", "send-attempt-relayed",
        "send-attempt-unsupported-transmitted", "send-options-relay", "send-options",
    ]

    @Test func testEveryFixtureIsEitherModelledOrExplicitlyListedAsNot() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Contract.fixtures.path)
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
        let unclassified = Set(names).subtracting(modelled.keys).subtracting(notModelled)
        expectEqual(unclassified, [], "new fixture: model it or list it as not modelled")
        expectEqual(Set(modelled.keys).subtracting(names), [])
    }

    @Test func testEveryModelledFixtureDecodes() throws {
        for (name, decode) in modelled {
            expectNoThrow(try decode(Contract.fixture(name)), name)
        }
    }

    // MARK: Valid fixtures carry what they say

    @Test func testHealthSessionAndLists() throws {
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

    @Test func testTimestampsWithAndWithoutFractionalSeconds() throws {
        expectEqual(Timestamp.parse("2030-01-01T00:00:00Z"), Timestamp.parse("2030-01-01T00:00:00.000Z"))
        expectNil(Timestamp.parse("yesterday"))
    }

    // MARK: Unknown members are tolerated

    @Test func testUnknownExtraMembersAreIgnored() throws {
        var session = try Contract.fixtureObject("session-device-user")
        session["future_member"] = ["a": 1]
        var user = try unwrap(session["user"] as? [String: Any]); user["x"] = true; session["user"] = user
        expectNoThrow(try decode(Session.self, session))

        var health = try Contract.fixtureObject("health"); health["build"] = "later"
        expectNoThrow(try decode(Health.self, health))

        var device = try unwrap(((try Contract.fixtureObject("devices-one"))["items"] as? [[String: Any]])?.first)
        device["new"] = 1
        expectNoThrow(try decode(Device.self, device))
    }

    @Test func testAdditionalCapabilityMembersAreKept() throws {
        var session = try Contract.fixtureObject("session-device-user")
        var caps = try unwrap(session["capabilities"] as? [String: Any])
        caps["web_push"] = "available"; caps["future_thing"] = "forbidden"
        session["capabilities"] = caps
        let decoded = try decode(Session.self, session)
        let capabilities = ReaderCapabilities(session: decoded)
        expectEqual(capabilities.state(.webPush), .available)
        expectEqual(capabilities.states["future_thing"], .forbidden)
    }

    @Test func testUnknownEventKindNeverFailsDecoding() throws {
        var event = try Contract.fixtureObject("event-session-revoked")
        event["kind"] = "typing_started"
        let decoded = try decode(EventEnvelope.self, event)
        expectEqual(decoded.kind, .unknown(type: "typing_started"))
        for kind in ["message", "conversation", "device_status", "attempt_status", "authorization_changed", "resync_required", "session_revoked"] {
            event["kind"] = kind
            expectEqual(try decode(EventEnvelope.self, event).kind.wireValue, kind)
        }
        event["resource_id"] = nil
        expectNil(try decode(EventEnvelope.self, event).resourceID)
    }

    // MARK: Missing required members and wrong types fail

    @Test func testMissingRequiredMembersFail() throws {
        func without(_ fixture: String, _ keys: [String]) throws -> [String: Any] {
            var object = try Contract.fixtureObject(fixture)
            for key in keys { object[key] = nil }
            return object
        }
        for key in ["status", "commit"] { assertRejected(Health.self, try without("health", [key]), "health.\(key)") }
        for key in ["user", "capabilities", "contract_version", "csrf_token", "expires_at"] {
            assertRejected(Session.self, try without("session-device-user", [key]), "session.\(key)")
        }
        for key in ["items", "next_cursor", "as_of"] {
            assertRejected(Page<Device>.self, try without("devices-one", [key]), "page.\(key)")
        }
        for key in ["id", "identity_id", "target", "title", "unread_count", "last_activity_at"] {
            assertRejected(Conversation.self, try without("conversation-one", [key]), "conversation.\(key)")
        }
        for key in ["code", "message", "request_id", "retryable"] {
            assertRejected(APIErrorBody.self, try without("error-401", [key]), "error.\(key)")
        }
        for key in ["event_id", "kind", "occurred_at", "version"] {
            assertRejected(EventEnvelope.self, try without("event-session-revoked", [key]), "event.\(key)")
        }
        var session = try Contract.fixtureObject("session-device-user")
        var caps = try unwrap(session["capabilities"] as? [String: Any]); caps["events"] = nil
        session["capabilities"] = caps
        assertRejected(Session.self, session, "required capability member events")

        var messages = try Contract.fixtureObject("messages-channel-null-identity")
        var items = try unwrap(messages["items"] as? [[String: Any]]); items[0]["identity_id"] = nil
        messages["items"] = items
        assertRejected(Page<Message>.self, messages, "message.identity_id is required even though it may be null")
    }

    @Test func testWrongTypesAndOutOfSchemaValuesFail() throws {
        var conversation = try Contract.fixtureObject("conversation-one")
        conversation["unread_count"] = "2"
        assertRejected(Conversation.self, conversation, "string for integer")
        conversation["unread_count"] = -1
        assertRejected(Conversation.self, conversation, "negative unread_count")

        var device = try unwrap(((try Contract.fixtureObject("devices-one"))["items"] as? [[String: Any]])?.first)
        device["role"] = "toaster"; assertRejected(Device.self, device, "role outside enum")
        device["role"] = "companion"; device["battery_pct"] = 101; assertRejected(Device.self, device, "battery above 100")
        device["battery_pct"] = NSNull(); expectNoThrow(try decode(Device.self, device))
        device["observed_at"] = "not a date"; assertRejected(Device.self, device, "bad timestamp")

        var session = try Contract.fixtureObject("session-device-user")
        session["contract_version"] = "2.0"; assertRejected(Session.self, session, "major 2")
        session["contract_version"] = "1."; assertRejected(Session.self, session, "empty minor")
        session["contract_version"] = "1.7"; expectNoThrow(try decode(Session.self, session))
        session["csrf_token"] = "short"; assertRejected(Session.self, session, "csrf below 16")
        var health = try Contract.fixtureObject("health")
        health["status"] = "melting"; assertRejected(Health.self, health, "status outside enum")
        var event = try Contract.fixtureObject("event-session-revoked")
        event["version"] = 0; assertRejected(EventEnvelope.self, event, "version below 1")
        event["version"] = "1"; assertRejected(EventEnvelope.self, event, "version as string")
        assertRejected(Health.self, ["status": "ok", "commit": 7], "commit as number")
    }

    // MARK: Identity (no fixture exists for it)

    @Test func testIdentity() throws {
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
        bad = base; bad["device_id"] = nil; assertRejected(Identity.self, bad, "device_id required")
        bad = base; bad["send_authorization"] = "sometimes"; assertRejected(Identity.self, bad, "enum")
    }

    @Test func testPacketHashPatternAndHeard() throws {
        var message = try unwrap(((try Contract.fixtureObject("messages-channel-null-identity"))["items"] as? [[String: Any]])?.last)
        message["packet_hash"] = "0123456789ABCDEF"
        message["heard"] = ["count": 2, "first_heard_at": NSNull()]
        message["relay_origin"] = ["id": "dev_synthetic_r1", "label": "Synthetic repeater"]
        let decoded = try decode(Message.self, message)
        expectEqual(decoded.heard?.count, 2)
        expectEqual(decoded.relayOrigin?.label, "Synthetic repeater")
        message["packet_hash"] = "0123456789abcdef"
        assertRejected(Message.self, message, "lowercase hash")
        message["packet_hash"] = "0123456789ABCDEF"; message["heard"] = ["count": 2]
        assertRejected(Message.self, message, "heard.first_heard_at required")
    }
}
