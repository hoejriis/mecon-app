import Foundation
@testable import MECONReaderAPI
import Testing

/// What the generated client asks for, and what becomes of an answer it refuses.
@Suite(.timeLimit(.minutes(1))) struct GeneratedReadTests {
  /// A Backend that offers everything and answers every other path with `answer`.
  private func backend(_ answer: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse) -> MockTransport {
    MockTransport { request in
      guard request.url.path.hasSuffix("/session") else { return try await answer(request) }
      return jsonResponse(sessionData(extra: ["send_extensions": "available", "contact_channel_writes": "available", "coverage_sources": "available",
                                              "assignment_offers": "available"]))
    }
  }

  /// The awkward characters of an opaque id: a path separator, what means something in a URL, a placeholder, and more than ASCII.
  private static let id = "a/b?c#d%20+&={x} é"
  private static let encoded = "a%2Fb%3Fc%23d%2520%2B%26%3D%7Bx%7D%20%C3%A9"

  private static let reads: [(String, @Sendable (ReaderAPIClient) async throws -> Void)] = [
    ("session", { _ = try await $0.session() }),
    ("health", { _ = try await $0.health() }),
    ("login/request%2Fsynthetic1", { _ = try await $0.pollLogin(requestID: "request/synthetic1") }),
    ("devices?cursor=\(encoded)&limit=5", { _ = try await $0.devices(cursor: id, limit: 5) }),
    ("identities", { _ = try await $0.identities() }),
    ("conversations", { _ = try await $0.conversations() }),
    ("conversations/\(encoded)", { _ = try await $0.conversation(id: id) }),
    ("conversations/\(encoded)/messages?cursor=\(encoded)&limit=200", { _ = try await $0.messages(conversationID: id, cursor: id, limit: 200) }),
    ("contacts?limit=1", { _ = try await $0.contacts(limit: 1) }),
    ("channels", { _ = try await $0.channels() }),
    ("send-options?identity_id=\(encoded)&target_kind=channel&target_id=\(encoded)&scope_id=\(encoded)",
     { _ = try await $0.sendOptions(identityID: id, target: Target(kind: .channel, id: id), scopeID: id) }),
    ("send-options?identity_id=i&target_kind=contact&target_id=t", { _ = try await $0.sendOptions(identityID: "i", target: Target(kind: .contact, id: "t")) }),
    ("send-attempts/\(encoded)", { _ = try await $0.sendAttempt(id: id) }),
    ("channel-catalogue", { _ = try await $0.listChannelCatalogue() }),
    ("device-writes/\(encoded)", { _ = try await $0.getDeviceWrite(id: id) }),
    ("assignment-offers", { _ = try await $0.assignmentOffers() }),
    ("leases/keys", { _ = try await $0.leaseKeys() }),
    ("coverage-sources", { _ = try await $0.coverageSources() }),
    ("coverage-sources/\(encoded)", { _ = try await $0.coverageSource(id: id) })
  ]

  @Test(arguments: reads.indices) func `each read asks for its own path, under the base URL and percent-encoded`(index: Int) async throws {
    let (path, read) = Self.reads[index]
    let transport = path == "session" ? MockTransport { _ in HTTPResponse(status: 503) } : backend { _ in HTTPResponse(status: 503) }
    do { try await read(makeClient(transport)); failTest("no error") } catch ReaderAPIError.server(503, _) {}
    let request = try unwrap(transport.requests.last)
    expectEqual(request.url.absoluteString, baseURL.absoluteString + "/" + path)
    expectEqual(request.method, .get)
    expectNil(request.body)
    expectEqual(request.headers["Accept"], "application/json")
    expectNotNil(request.headers[RequestID.header])
    expectNil(request.headers["X-CSRF-Token"])
  }

  @Test func `an answer that is not the contract's is a decoding error that says where`() async throws {
    var conversation = try Contract.fixtureObject("conversation-one"); conversation["title"] = 5
    let wrong = jsonData(conversation)
    do {
      _ = try await makeClient(backend { _ in jsonResponse(wrong) }).conversation(id: "c"); failTest()
    } catch let ReaderAPIError.decoding(text) { expectEqual(text, "wrong type at title") }
    conversation["title"] = "t"; conversation["unread_count"] = -1
    let negative = jsonData(conversation)
    do {
      _ = try await makeClient(backend { _ in jsonResponse(negative) }).conversation(id: "c"); failTest()
    } catch let ReaderAPIError.decoding(text) { expectTrue(text.contains("unread_count below 0"), text) }
  }

  @Test func `a page of a captive portal is a decoding error, and a charset is not`() async throws {
    let body = try Contract.fixture("conversation-one")
    let html = makeClient(backend { _ in jsonResponse(body, headers: ["Content-Type": "text/html"]) })
    do { _ = try await html.conversation(id: "c"); failTest() } catch ReaderAPIError.decoding {}
    let json = makeClient(backend { _ in jsonResponse(body, headers: ["Content-Type": "application/json; charset=utf-8"]) })
    _ = try await json.conversation(id: "c")
  }

  /// The contract declares `Cache-Control: no-store`, and the generated client refuses an answer with another value. What a proxy makes of the
  /// header is no reason to refuse a session.
  @Test(arguments: ["no-store, private", "no-cache"]) func `a response header other than the content type does not matter`(value: String) async throws {
    let headers = ["Content-Type": "application/json", "Cache-Control": value]
    let client = makeClient(MockTransport { request in
      guard request.url.path.hasSuffix("/session") else { return try jsonResponse(Contract.fixture("health"), headers: headers) }
      return jsonResponse(sessionData(), headers: headers)
    })
    _ = try await client.session()
    _ = try await client.health()
  }

  @Test func `a success the contract does not have is a decoding error`() async throws {
    let body = try Contract.fixture("conversation-one")
    for status in [202, 204] {
      let client = makeClient(backend { _ in jsonResponse(status, status == 204 ? Data() : body) })
      do { _ = try await client.conversation(id: "c"); failTest() } catch let ReaderAPIError.decoding(text) { expectTrue(text.contains("\(status)"), text) }
    }
  }

  /// Read as null, the first would end a list early and the second would let a retired key sign for ever.
  @Test func `a list without next_cursor and a lease key without not_after are decoding errors`() async throws {
    var page = try Contract.fixtureObject("conversations-merged-pair"); page["next_cursor"] = nil
    let short = jsonData(page)
    do {
      _ = try await makeClient(backend { _ in jsonResponse(short) }).conversations(); failTest()
    } catch let ReaderAPIError.decoding(text) { expectTrue(text.contains("next_cursor"), text) }
    var keys = try Contract.fixtureObject("lease-keys")
    keys["keys"] = try unwrap(keys["keys"] as? [[String: Any]]).map { $0.filter { $0.key != "not_after" } }
    let endless = jsonData(keys)
    do {
      _ = try await makeClient(backend { _ in jsonResponse(endless) }).leaseKeys(); failTest()
    } catch let ReaderAPIError.decoding(text) { expectTrue(text.contains("not_after"), text) }
  }

  @Test func `a cancelled read is cancelled, not a decoding error`() async throws {
    let client = makeClient(backend { _ in throw CancellationError() })
    do { _ = try await client.conversations(); failTest() } catch is CancellationError {}
  }

  @Test func `times with fractional seconds decode`() async throws {
    var conversation = try Contract.fixtureObject("conversation-one"); conversation["last_activity_at"] = "2030-01-01T00:00:00.250Z"
    let body = jsonData(conversation)
    let read = try await makeClient(backend { _ in jsonResponse(body) }).conversation(id: "c")
    try expectEqual(read.lastActivityAt.date, unwrap(Timestamp.parse("2030-01-01T00:00:00Z")).addingTimeInterval(0.25))
  }
}
