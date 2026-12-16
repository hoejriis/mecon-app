import Foundation
@testable import MC1
import MC1Services
import MECONReaderAPI
import MeshCore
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
                      reason: String? = nil, budget: Bool = true, kind: String = "contact") throws -> SendOptions {
    var object: [String: Any] = [
      "identity_id": "idn_synthetic", "target": ["kind": kind, "id": kind == "contact" ? "cnt_synthetic" : "chan_synthetic"],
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

  static func record(_ id: String, client: String, messageID: String?, matched: Bool = false) throws -> LocalSendRecord {
    try decode(LocalSendRecord.self, [
      "id": id, "client_attempt_id": client, "path": "ble", "identity_id": "idn_synthetic", "status": "transmitted",
      "matched": matched, "message_id": messageID.map { $0 as Any } ?? NSNull(), "backend_transmissions": 0,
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

  static func outgoing(_ client: String, _ phase: BackendOutgoing.Phase, kind: Target.Kind = .contact,
                       path: BackendOutgoing.Path = .backend) -> BackendOutgoing {
    BackendOutgoing(
      conversationID: "cnv_synthetic", targetKind: kind,
      request: SendRequest(clientDraftID: "drf_1", clientAttemptID: client, identityID: "idn_synthetic",
                           target: Target(kind: kind, id: "cnt_synthetic"), text: "hi"),
      createdAt: Date(timeIntervalSince1970: 0), phase: phase, path: path
    )
  }

  static let local = BackendOutgoing.Path.local(.channel(slot: 2))
}

@Suite("Backend send route")
struct BackendSendRouteTests {
  private func decide(_ identity: Identity?, canSend: Bool = true, extensions: Bool = true,
                      options: SendOptions? = nil, key: Data? = nil, local: LocalMapping? = nil) -> BackendSendRoute {
    BackendSendRoute.decide(identity: identity, canSend: canSend, hasExtensions: extensions,
                            options: options, companionPublicKey: key, localMapping: local)
  }

  @Test func `a gone (revoked) identity never sends and is never replaced`() {
    #expect(decide(nil, options: try? Fixture.options()) == .unavailable(.noIdentity))
  }

  @Test func `the connected Companion holding the identity takes precedence over the Backend`() throws {
    let identity = try Fixture.identity(prefix: "ab12")
    let key = Data([0xAB, 0x12, 0x34] + Array(repeating: 0, count: 29))
    let destination = LocalDestination.contact(publicKey: Data([0xCD] + Array(repeating: 1, count: 31)))
    #expect(try decide(identity, options: Fixture.options(), key: key, local: .mapped(destination)) == .direct(destination))
    // Until the device's tables are read, nothing is offered, not even the Backend.
    #expect(try decide(identity, options: Fixture.options(), key: key) == .pending)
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

  @Test func `a target the Companion cannot map refuses with the reason and never falls back to the Backend`() throws {
    let identity = try Fixture.identity(prefix: "ab12")
    let key = Data([0xAB, 0x12] + Array(repeating: 0, count: 30))
    let options = try Fixture.options()
    for refusal: LocalMappingRefusal in [
      .contactAmbiguous(count: 2), .contactNotOnDevice, .channelAmbiguous(count: 2), .channelHashUnknown,
      .channelNotOnDevice, .channelNameMismatch, .prefixTooShort, .targetUnknown,
    ] {
      #expect(decide(identity, options: options, key: key, local: .refused(refusal)) == .unavailable(.localUnmapped(refusal)))
    }
  }

  @MainActor @Test func `no device and no Backend sending: the composer explains and offers no send`() throws {
    #expect(try decide(Fixture.identity(), canSend: false, options: Fixture.options()) == .unavailable(.noDevice))
    // Another Companion is connected: the Backend's own reason.
    let other = Data([0xEE, 0xEE] + Array(repeating: 0, count: 30))
    #expect(try decide(Fixture.identity(), canSend: false, options: Fixture.options(), key: other)
      == .unavailable(.notOffered))
    #expect(BackendComposer.text(for: .noDevice) == L10n.Chats.Chats.Backend.Send.Unavailable.noDevice)
  }

  @Test func `a private channel the Backend cannot send to is refused with its reason`() throws {
    let options = try Fixture.options(backend: "unavailable", reason: "sending_disabled", kind: "channel")
    #expect(try decide(Fixture.identity(), options: options) == .unavailable(.backendUnavailable("sending_disabled")))
    let open = try Fixture.options(kind: "channel")
    #expect(try decide(Fixture.identity(), options: open) == .backend(open))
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

  @Test func `a reported local send is listed once, under its record or the message it linked to`() throws {
    // The record names no message yet; the history lists the send under the record's id.
    let unmatched = try Fixture.outgoing("att_l1", .sentLocally(Fixture.record("lsr_1", client: "att_l1", messageID: nil)),
                                         path: Fixture.local)
    let matched = try Fixture.outgoing("att_l2", .sentLocally(Fixture.record("lsr_2", client: "att_l2", messageID: "m7",
                                                                             matched: true)), path: Fixture.local)
    let unreported = Fixture.outgoing("att_l3", .sentLocally(nil), path: Fixture.local)
    let history = try [Fixture.message("m9", attemptID: "lsr_1"), Fixture.message("m7", attemptID: nil)]
    #expect(BackendOutgoing.pending([unmatched, matched, unreported], history: history).map(\.id) == ["att_l3"])
    #expect(BackendOutgoing.send(for: history[0], in: [unmatched, matched])?.id == "att_l1")
    #expect(BackendOutgoing.send(for: history[1], in: [unmatched, matched])?.id == "att_l2")
    #expect(try BackendOutgoing.send(for: Fixture.message("m1", attemptID: nil), in: [unmatched, matched]) == nil)
  }

  @Test func `a local send never offers check again and is not followed`() {
    for phase: BackendOutgoing.Phase in [.notConfirmed, .submitting, .failedLocally, .sentLocally(nil)] {
      #expect(!Fixture.outgoing("a", phase, path: Fixture.local).canCheckAgain)
    }
    #expect(!Fixture.outgoing("a", .notConfirmed, path: Fixture.local).isOpen)
    #expect(Fixture.outgoing("a", .notConfirmed, path: Fixture.local).statusText
      == L10n.Chats.Chats.Backend.Send.Status.notConfirmedLocally)
    #expect(Fixture.outgoing("a", .failedLocally, path: Fixture.local).statusText
      == L10n.Chats.Chats.Backend.Send.Status.failedLocally)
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
    let scope = APIErrorBody(code: "scope_not_available", message: "synthetic", requestID: "req_1", retryable: false)
    #expect(BackendOutgoing.refusal(for: .invalidRequest(scope)) == .scopeUnavailable)
    #expect(BackendOutgoing.refusal(for: .notFound(nil)) == .gone)
    #expect(BackendOutgoing.refusal(for: .invalidRequest(nil)) == .other)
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

@Suite("Local send outcome")
struct LocalSendOutcomeTests {
  @Test func `only a refusal before the radio, or the radio's own, is a failure`() {
    #expect(LocalSendOutcome.classify(MessageServiceError.notConnected) == .failed)
    #expect(LocalSendOutcome.classify(MessageServiceError.messageTooLong) == .failed)
    #expect(LocalSendOutcome.classify(MessageServiceError.channelNotFound) == .failed)
    #expect(LocalSendOutcome.classify(MessageServiceError.channelDataUnsupported) == .failed)
    #expect(LocalSendOutcome.classify(MessageServiceError.sessionError(.deviceError(code: 2))) == .failed)
    #expect(LocalSendOutcome.classify(MeshCoreError.deviceError(code: 2)) == .failed)
  }

  @Test func `a dropped link or a timeout mid-send is not confirmed, never failed`() {
    #expect(LocalSendOutcome.classify(MessageServiceError.sessionError(.notConnected)) == .notConfirmed)
    #expect(LocalSendOutcome.classify(MessageServiceError.sessionError(.timeout)) == .notConfirmed)
    #expect(LocalSendOutcome.classify(MeshCoreError.timeout) == .notConfirmed)
    #expect(LocalSendOutcome.classify(MessageServiceError.sendFailed("synthetic")) == .notConfirmed)
    #expect(LocalSendOutcome.classify(CancellationError()) == .notConfirmed)
  }

  @Test func `a failure is not reported; an unconfirmed send is reported as unknown`() {
    #expect(LocalSendOutcome.sent.reportStatus == .transmitted)
    #expect(LocalSendOutcome.notConfirmed.reportStatus == .unknown)
    #expect(LocalSendOutcome.failed.reportStatus == nil)
  }

  @Test func `only configured channel slots are compared, each with its key's hash`() {
    let radio = UUID()
    let key = Data((1...16).map(UInt8.init))
    func channel(_ index: UInt8, _ name: String, _ secret: Data) -> ChannelDTO {
      ChannelDTO(id: UUID(), radioID: radio, index: index, name: name, secret: secret, isEnabled: true,
                 lastMessageDate: nil, unreadCount: 0)
    }
    let slots = BackendLocalSend.deviceChannels([
      channel(0, "Synthetic", key), channel(1, "", Data(count: 16)), channel(2, "", Data()),
    ])
    #expect(slots == [DeviceChannelSlot(slot: 0, name: "Synthetic", hash: ChannelCrypto.channelHash(for: key))])
  }

  @Test func `only a Bluetooth link is reported; the contract has no Wi-Fi path`() {
    #expect(BackendLocalSend.link(.bluetooth) == .ble)
    #expect(BackendLocalSend.link(.wifi) == nil)
    #expect(BackendLocalSend.link(nil) == nil)
  }
}
