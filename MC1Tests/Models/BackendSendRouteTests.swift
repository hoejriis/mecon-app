import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

/// Synthetic values only: example keys, no real identity or endpoint.
private enum Fixture {
  static func decode<T: Decodable>(_: T.Type, _ object: [String: Any]) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
  }

  static func identity(prefix: String = "ab12", canSend: Bool = true, authorization: String? = nil,
                       backend: String? = nil, direct: String? = nil) throws -> Identity {
    var object: [String: Any] = [
      "id": "idn_synthetic", "display_name": "Synthetic", "public_key_prefix": prefix,
      "device_id": "dev_synthetic", "can_send": canSend,
    ]
    if let authorization { object["send_authorization"] = authorization }
    if let backend, let direct { object["paths"] = ["backend": backend, "direct": direct] }
    return try decode(Identity.self, object)
  }

  static func options(authorization: String = "authorized", backend: String = "available",
                      reason: String? = nil, budget: Bool = true) throws -> SendOptions {
    var object: [String: Any] = [
      "identity_id": "idn_synthetic", "target": ["kind": "contact", "id": "cnt_synthetic"],
      "send_authorization": authorization, "scope_id": "scp_local",
      "scopes": [
        ["id": "scp_local", "label": "Local", "breadth": 1, "default": true, "wider_than_default": false],
        ["id": "scp_wide", "label": "Wide", "breadth": 2, "default": false, "wider_than_default": true],
      ],
      "paths": [
        "backend": ["state": backend, "reason": reason.map { $0 as Any } ?? NSNull()],
        "direct": ["state": "permitted", "device_id": "dev_synthetic", "reason": NSNull()],
      ],
      "as_of": "2030-01-01T00:00:00Z",
    ]
    let budgetObject: [String: Any] = [
      "unit": "bytes", "encoding": "utf-8", "max_bytes": 85, "native_payload_bytes": 100,
      "overhead": ["sender_label_bytes": 7, "scope_bytes": 4, "framing_bytes": 4],
    ]
    object["budget"] = budget ? budgetObject as Any : NSNull()
    return try decode(SendOptions.self, object)
  }

  static func attempt(_ id: String, client: String, status: String, detail: String? = nil) throws -> SendAttempt {
    try decode(SendAttempt.self, [
      "id": id, "client_attempt_id": client, "path": "backend", "identity_id": "idn_synthetic", "status": status,
      "status_evidence": ["accepted_at": "2030-01-01T00:00:00Z", "source": "device", "detail": detail.map { $0 as Any } ?? NSNull()],
      "created_at": "2030-01-01T00:00:00Z", "updated_at": "2030-01-01T00:00:00Z",
    ])
  }

  static func message(_ id: String, attemptID: String?) throws -> MECONReaderAPI.Message {
    var object: [String: Any] = [
      "message_id": id, "conversation_id": "cnv_synthetic", "identity_id": "idn_synthetic", "direction": "outbound",
      "source_path": "backend", "observed_at": "2030-01-01T00:00:00Z", "content": ["kind": "text", "text": "hi"],
    ]
    if let attemptID { object["attempt_id"] = attemptID }
    return try decode(MECONReaderAPI.Message.self, object)
  }

  static func outgoing(_ client: String, _ phase: BackendOutgoing.Phase, kind: Target.Kind = .contact) -> BackendOutgoing {
    BackendOutgoing(
      conversationID: "cnv_synthetic", targetKind: kind,
      request: SendRequest(clientDraftID: "drf_1", clientAttemptID: client, identityID: "idn_synthetic",
                           target: Target(kind: kind, id: "cnt_synthetic"), text: "hi"),
      createdAt: Date(timeIntervalSince1970: 0), phase: phase
    )
  }
}

@Suite("Backend send route")
struct BackendSendRouteTests {
  private func decide(_ identity: Identity?, canSend: Bool = true, extensions: Bool = true,
                      options: SendOptions? = nil, key: Data? = nil) -> BackendSendRoute {
    BackendSendRoute.decide(identity: identity, canSend: canSend, hasExtensions: extensions,
                            options: options, companionPublicKey: key)
  }

  @Test func `a gone (revoked) identity never sends and is never replaced`() {
    #expect(decide(nil, options: try? Fixture.options()) == .unavailable(.noIdentity))
  }

  @Test func `the connected Companion holding the identity takes precedence over the Backend`() throws {
    let identity = try Fixture.identity(prefix: "ab12")
    let key = Data([0xAB, 0x12, 0x34] + Array(repeating: 0, count: 29))
    #expect(try decide(identity, options: Fixture.options(), key: key) == .direct)
    // Another Companion is connected: the Backend path, as selected and shown.
    let other = Data([0xAB, 0x13] + Array(repeating: 0, count: 30))
    let options = try Fixture.options()
    #expect(decide(identity, options: options, key: other) == .backend(options))
  }

  @Test func `a Companion the identity may not send through directly leaves the Backend path`() throws {
    let identity = try Fixture.identity(prefix: "ab12", backend: "available", direct: "not_permitted")
    let key = Data([0xAB, 0x12] + Array(repeating: 0, count: 30))
    let options = try Fixture.options()
    #expect(decide(identity, options: options, key: key) == .backend(options))
  }

  @Test func `no device and no send capability: not offered`() throws {
    #expect(try decide(Fixture.identity(), canSend: false, options: Fixture.options()) == .unavailable(.notOffered))
  }

  @Test func `receive-only and absent devices do not send`() throws {
    #expect(try decide(Fixture.identity(canSend: false)) == .unavailable(.receiveOnly))
    #expect(try decide(Fixture.identity(authorization: "device_absent")) == .unavailable(.deviceAbsent))
    #expect(try decide(Fixture.identity(), options: Fixture.options(authorization: "receive_only"))
      == .unavailable(.receiveOnly))
    #expect(try decide(Fixture.identity(), options: Fixture.options(authorization: "device_absent"))
      == .unavailable(.deviceAbsent))
  }

  @Test func `with the extensions, the route waits for the options and follows their Backend path`() throws {
    #expect(try decide(Fixture.identity()) == .pending)
    #expect(try decide(Fixture.identity(), options: Fixture.options(backend: "unavailable", reason: "contact_not_held"))
      == .unavailable(.backendUnavailable("contact_not_held")))
    #expect(try decide(Fixture.identity(), options: Fixture.options(budget: false)) == .unavailable(.receiveOnly))
  }

  @Test func `without the extensions, the identity's own paths decide and no budget is claimed`() throws {
    #expect(try decide(Fixture.identity(), extensions: false) == .backend(nil))
    #expect(try decide(Fixture.identity(backend: "unavailable", direct: "permitted"), extensions: false)
      == .unavailable(.backendUnavailable(nil)))
  }
}

@Suite("Backend outgoing sends")
struct BackendOutgoingTests {
  @Test func `a send the history holds is listed once, on its message`() throws {
    let accepted = try Fixture.outgoing("att_c1", .accepted(Fixture.attempt("att_s1", client: "att_c1", status: "transmitted")))
    let waiting = Fixture.outgoing("att_c2", .submitting)
    let history = try [Fixture.message("m1", attemptID: "att_s1"), Fixture.message("m2", attemptID: nil)]
    #expect(BackendOutgoing.pending([accepted, waiting], history: history).map(\.id) == ["att_c2"])
    #expect(BackendOutgoing.pending([accepted, waiting], history: []).map(\.id) == ["att_c1", "att_c2"])
  }

  @Test func `only an unconfirmed or open send offers check again`() throws {
    #expect(Fixture.outgoing("a", .notConfirmed).canCheckAgain)
    #expect(!Fixture.outgoing("a", .submitting).canCheckAgain)
    #expect(!Fixture.outgoing("a", .refused(.other)).canCheckAgain)
    #expect(try Fixture.outgoing("a", .accepted(Fixture.attempt("s", client: "a", status: "queued"))).canCheckAgain)
    #expect(try Fixture.outgoing("a", .accepted(Fixture.attempt("s", client: "a", status: "duty_held"))).canCheckAgain)
    for status in ["transmitted", "acked", "timed_out", "failed", "unknown"] {
      #expect(try !Fixture.outgoing("a", .accepted(Fixture.attempt("s", client: "a", status: status))).canCheckAgain)
    }
  }

  @Test func `definite refusals map to what the user reads`() {
    let budget = try? JSONDecoder().decode(SendBudget.self, from: Data(
      #"{"unit":"bytes","encoding":"utf-8","max_bytes":85,"native_payload_bytes":100,"overhead":{"sender_label_bytes":7,"scope_bytes":4,"framing_bytes":4}}"#.utf8
    ))
    #expect(BackendOutgoing.refusal(for: .overBudget(budget: budget, usedBytes: 93, nil)) == .overBudget(usedBytes: 93, maxBytes: 85))
    #expect(BackendOutgoing.refusal(for: .forbidden(nil)) == .notAllowed)
    #expect(BackendOutgoing.refusal(for: .rateLimited(retryAfter: 5, nil)) == .rateLimited)
    #expect(BackendOutgoing.refusal(for: .conflict(nil)) == .conflict)
    #expect(BackendOutgoing.refusal(for: .unauthenticated(nil)) == .signedOut)
    #expect(BackendOutgoing.statusText(.refused(.overBudget(usedBytes: 93, maxBytes: 85)))
      == L10n.Chats.Chats.Backend.Send.Refused.tooLongBytes(93, 85))
  }

  @Test func `an acked channel send reads as sent, and timed out is never failed`() throws {
    let channel = try Fixture.outgoing("a", .accepted(Fixture.attempt("s", client: "a", status: "acked")), kind: .channel)
    #expect(channel.statusText == L10n.Chats.Chats.Backend.Send.Status.transmitted)
    let contact = try Fixture.outgoing("a", .accepted(Fixture.attempt("s", client: "a", status: "acked")))
    #expect(contact.statusText == L10n.Chats.Chats.Backend.Send.Status.acked)
    let timedOut = try Fixture.outgoing("a", .accepted(Fixture.attempt("s", client: "a", status: "timed_out")))
    #expect(timedOut.statusText == L10n.Chats.Chats.Backend.Send.Status.timedOut)
    let failed = try Fixture.outgoing("a", .accepted(Fixture.attempt("s", client: "a", status: "failed",
                                                                     detail: "contact_not_held: Synthetic")))
    #expect(failed.statusText == "\(L10n.Chats.Chats.Backend.Send.Status.failed) (contact_not_held)")
    #expect(Fixture.outgoing("a", .notConfirmed).statusText == L10n.Chats.Chats.Backend.Send.Status.notConfirmed)
  }
}

private extension BackendOutgoing {
  static func statusText(_ phase: Phase) -> String {
    BackendOutgoing(conversationID: "c", targetKind: .contact,
                    request: SendRequest(clientDraftID: "d", clientAttemptID: "a", identityID: "i",
                                         target: Target(kind: .contact, id: "t"), text: "x"),
                    createdAt: .now, phase: phase).statusText
  }
}
