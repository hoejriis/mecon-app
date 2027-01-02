import Foundation
@testable import MECONReaderAPI
import Testing

/// What the generated client sends for each write, byte for byte.
@Suite(.timeLimit(.minutes(1))) struct GeneratedWriteTests {
  /// What a header or a URL could change on the way: a separator, an escape, more than one word, and padding.
  private static let key = "k/+ %2F&=, é"
  private static let token = "ab+/cd==ef%20,gh ij"
  private static let id = "a/b?c#d%20+&={x} é"
  private static let encoded = "a%2Fb%3Fc%23d%2520%2B%26%3D%7Bx%7D%20%C3%A9"
  private static let source = "src_0123456789abcdef"
  private static let hex = String(repeating: "7d", count: 32)

  private struct Write: Sendable {
    var method = HTTPMethod.post
    var path: String
    var key: String?
    var body: String?
    var call: @Sendable (ReaderAPIClient) async throws -> Void
  }

  private static let send = SendRequest(clientDraftID: "d", clientAttemptID: key, identityID: "i", target: Target(kind: .channel, id: "t"), text: "hé/\"", scopeID: "s")
  private static let report = LocalSendReport(
    clientDraftID: "d", clientAttemptID: key, identityID: "i", target: Target(kind: .contact, id: "t"), text: "x", scopeID: nil,
    packetHash: "0123456789abcdef", localPath: .ble, status: .acked, sentAt: Date(timeIntervalSince1970: 1_893_456_000.25)
  )
  private static let push = NativePushRequest(token: hex, appID: "org.example.app", environment: .sandbox)
  private static let pushBody = #"{"app_id":"org.example.app","environment":"sandbox","platform":"apns","token":""# + hex + #""}"#

  private static let writes: [Write] = [
    Write(path: "logout") { try await $0.logout() },
    Write(path: "conversations/\(encoded)/read", body: #"{"up_to":"m"}"#) { try await $0.markConversationRead(conversationID: id, upTo: "m") },
    Write(path: "send-attempts", key: key, body: """
    {"client_attempt_id":"k\\/+ %2F&=, é","client_draft_id":"d","content":{"kind":"text","text":"hé\\/\\""},"identity_id":"i",\
    "scope_id":"s","target":{"id":"t","kind":"channel"}}
    """) { _ = try await $0.createSendAttempt(send) },
    Write(path: "local-send-reports", key: key, body: """
    {"client_attempt_id":"k\\/+ %2F&=, é","client_draft_id":"d","content":{"kind":"text","text":"x"},"identity_id":"i","local_path":"ble",\
    "packet_hash":"0123456789abcdef","sent_at":"2030-01-01T00:00:00.250Z","status":"acked","target":{"id":"t","kind":"contact"}}
    """) { _ = try await $0.reportLocalSend(report) },
    Write(path: "contacts", key: key, body: #"{"identity_id":"i","source":{"contact_id":"c","kind":"contact"}}"#) {
      _ = try await $0.addContact(identityID: "i", source: .contact(id: "c"), idempotencyKey: key)
    },
    Write(path: "contacts", key: key, body: #"{"identity_id":"i","source":{"kind":"public_key","name":"N","public_key":""# + hex + #""}}"#) {
      _ = try await $0.addContact(identityID: "i", source: .publicKey(hex, name: "N"), idempotencyKey: key)
    },
    Write(path: "contacts", key: key, body: #"{"identity_id":"i","source":{"kind":"link","link":"l"}}"#) {
      _ = try await $0.addContact(identityID: "i", source: .link("l"), idempotencyKey: key)
    },
    Write(method: .patch, path: "contacts/\(encoded)", body: #"{"expected_revision":3,"favourite":true,"label":"L"}"#) {
      _ = try await $0.updateContact(contactID: id, ContactUpdate(label: .set("L"), favourite: true, expectedRevision: 3))
    },
    Write(method: .patch, path: "contacts/\(encoded)", body: #"{"label":null}"#) {
      _ = try await $0.updateContact(contactID: id, ContactUpdate(label: .clear))
    },
    Write(method: .patch, path: "contacts/\(encoded)", body: #"{"favourite":false}"#) {
      _ = try await $0.updateContact(contactID: id, ContactUpdate(favourite: false))
    },
    Write(method: .delete, path: "contacts/\(encoded)?identity_id=\(encoded)", key: key) {
      _ = try await $0.removeContact(contactID: id, identityID: id, idempotencyKey: key)
    },
    Write(path: "channels", key: key, body: #"{"identity_id":"i","source":{"channel_id":"c","kind":"catalogue"}}"#) {
      _ = try await $0.addChannel(identityID: "i", source: .catalogue(channelID: "c"), idempotencyKey: key)
    },
    Write(path: "channels", key: key, body: #"{"identity_id":"i","source":{"key":"0123456789abcdef0123456789abcdef","kind":"key","name":"N"}}"#) {
      _ = try await $0.addChannel(identityID: "i", source: .key(name: "N", key: "0123456789abcdef0123456789abcdef"), idempotencyKey: key)
    },
    Write(path: "channels", key: key, body: #"{"identity_id":"i","source":{"invite":"v","kind":"invite"}}"#) {
      _ = try await $0.addChannel(identityID: "i", source: .invite("v"), idempotencyKey: key)
    },
    Write(method: .delete, path: "channels/\(encoded)?identity_id=\(encoded)", key: key) {
      _ = try await $0.leaveChannel(channelID: id, identityID: id, idempotencyKey: key)
    },
    Write(path: "channels/\(encoded)/invites") { _ = try await $0.createChannelInvite(channelID: id) },
    Write(path: "channels/\(encoded)/invites", body: #"{"expires_in_s":3600,"max_uses":2}"#) {
      _ = try await $0.createChannelInvite(channelID: id, ChannelInviteRequest(expiresInSeconds: 3600, maxUses: 2))
    },
    Write(path: "assignment-offers/\(encoded)/accept", key: key) { _ = try await $0.acceptAssignmentOffer(id: id, idempotencyKey: key) },
    Write(path: "assignment-offers/\(encoded)/decline", key: key) { _ = try await $0.declineAssignmentOffer(id: id, idempotencyKey: key) },
    Write(path: "leases") { _ = try await $0.createLease() },
    Write(method: .put, path: "push/native", body: pushBody) { _ = try await $0.registerNativePush(push) },
    Write(method: .delete, path: "push/native", body: pushBody) { try await $0.deregisterNativePush(push) },
    Write(path: "coverage-sources", key: key, body: #"{"label":"L"}"#) { _ = try await $0.createCoverageSource(label: "L", idempotencyKey: key) },
    Write(path: "coverage-sources", key: key, body: "{}") { _ = try await $0.createCoverageSource(idempotencyKey: key) },
    Write(path: "coverage-sources/\(source)/consent", body: #"{"notice_version":"n","scope":"deployment_storage"}"#) {
      _ = try await $0.recordCoverageConsent(sourceID: source, noticeVersion: "n")
    },
    Write(path: "coverage-sources/\(source)/consent/withdraw", body: #"{"with_deletion":true}"#) {
      _ = try await $0.withdrawCoverageConsent(sourceID: source, withDeletion: true)
    },
    Write(path: "coverage-sources/\(source)/credentials", key: key) { _ = try await $0.rotateCoverageCredential(sourceID: source, idempotencyKey: key) },
    Write(path: "coverage-sources/\(source)/credentials/\(encoded)/revoke") {
      _ = try await $0.revokeCoverageCredential(sourceID: source, credentialID: id)
    }
  ]

  @Test(arguments: writes.indices) func `each write sends its method, path, headers and body as they were given`(index: Int) async throws {
    let write = Self.writes[index]
    let extra = Dictionary(uniqueKeysWithValues: ["send", "send_extensions", "contact_channel_writes", "coverage_sources", "push_native", "leases", "local_send_reports", "assignment_offers"]
      .map { ($0, "available") })
    let transport = MockTransport { request in
      request.url.path.hasSuffix("/session") ? jsonResponse(sessionData(extra: extra, csrf: Self.token)) : HTTPResponse(status: 500)
    }
    do { try await write.call(makeClient(transport)); failTest("no error") } catch ReaderAPIError.server(500, _) {}
    let request = try unwrap(transport.requests.last)
    expectEqual(request.method, write.method)
    expectEqual(request.url.absoluteString, baseURL.absoluteString + "/" + write.path)
    expectEqual(request.body.map { String(decoding: $0, as: UTF8.self) }, write.body)
    var headers = ["Accept": "application/json", "X-CSRF-Token": Self.token, "Origin": "https://reader.example.invalid"]
    headers["Idempotency-Key"] = write.key
    if write.body != nil { headers["Content-Type"] = "application/json" }
    expectEqual(request.headers.filter { $0.key != RequestID.header }, headers)
    expectNotNil(request.headers[RequestID.header])
  }

  private func client(_ status: Int, _ body: Data) -> ReaderAPIClient {
    makeClient(MockTransport { request in
      request.url.path.hasSuffix("/session")
        ? jsonResponse(sessionData(extra: ["send": "available", "send_extensions": "available", "coverage_sources": "available"])) : jsonResponse(status, body)
    })
  }

  /// The Backend may have sent it, so it is no refusal.
  @Test(arguments: [202, 204]) func `a send answered with a success the contract does not have has an unknown outcome`(status: Int) async throws {
    do {
      _ = try await client(status, Contract.fixture("send-attempt-relayed")).createSendAttempt(Self.send); failTest()
    } catch let error as ReaderAPIError {
      guard case .decoding = error else { return failTest("\(error)") }
      expectFalse(error.isDefiniteSendRefusal)
    }
  }

  @Test func `no error of an unreadable credential answer shows the credential`() async throws {
    let secret = "synthetic-secret-0123456789abcdefghijkl"
    func answer(_ change: (inout [String: Any]) -> Void) throws -> Data {
      var credential: [String: Any] = ["id": "c", "kind": "native", "created_at": "2030-01-01T00:00:00Z", "expires_at": NSNull(), "value": secret]
      change(&credential)
      return jsonData(["source_id": Self.source, "credential": credential])
    }
    let answers = try [
      (201, answer { $0["kind"] = "other" }), (201, answer { $0["value"] = [secret] }), (201, answer { $0["id"] = "" }),
      (201, answer { $0["value"] = secret + String(repeating: "x", count: 600) }), (201, answer { $0["created_at"] = nil }),
      (200, answer { _ in }), (202, answer { _ in }), (201, answer { _ in }.dropLast(3))
    ]
    for (status, body) in answers {
      do {
        _ = try await client(status, body).createCoverageSource(idempotencyKey: "k"); failTest("\(status) read")
      } catch let error as ReaderAPIError {
        expectFalse("\(error) \(String(reflecting: error))".contains("synthetic-secret"), "\(error)")
      }
    }
  }
}
