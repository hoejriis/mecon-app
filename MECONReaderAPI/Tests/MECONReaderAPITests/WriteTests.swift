import Foundation
@testable import MECONReaderAPI
import Testing

/// Contact and channel writes. A write is accepted before it reaches the Companion, so these
/// tests pin what is sent, what is withheld, and that only the Backend's `applied` reads as done.
@Suite(.timeLimit(.minutes(1))) struct WriteTests {
  private typealias Handler = @Sendable (HTTPRequest) -> HTTPResponse

  private func router(_ routes: [String: Handler]) -> MockTransport.Handler {
    { request in
      for (suffix, handler) in routes where request.url.path.hasSuffix(suffix) {
        return handler(request)
      }
      return HTTPResponse(status: 500)
    }
  }

  private static let csrf = "csrf_synthetic_0123456789abcdef"
  private static let key = String(repeating: "ab", count: 16)
  private static let publicKey = String(repeating: "7d", count: 32)

  private func session(_ state: String = "available") -> Data {
    sessionData(extra: ["contact_channel_writes": state])
  }

  private func transport(_ state: String = "available", path: String, status: Int = 201, body: Data) -> MockTransport {
    MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.session(state)) },
      path: { _ in jsonResponse(status, body) },
    ]))
  }

  private func writeJSON(kind: String = "contact_add", identity: String = "idn_synthetic_alice",
                         target: [String: String] = ["kind": "contact", "id": "cnt_synthetic_bob"],
                         status: String = "queued", detail: String? = nil, slot: Int? = nil) -> [String: Any] {
    [
      "id": "dwr_synthetic_1", "kind": kind, "identity_id": identity, "target": target,
      "status": status, "detail": detail as Any? ?? NSNull(), "slot": slot as Any? ?? NSNull(),
      "created_at": "2030-01-01T00:00:00Z", "updated_at": "2030-01-01T00:00:00Z",
    ]
  }

  private func contactJSON(id: String = "cnt_synthetic_bob") -> [String: Any] {
    ["id": id, "display_name": "Synthetic Bob", "public_key_prefix": "7d7d7d7d", "kind": "unknown",
     "favourite": false, "label": NSNull(), "revision": 0, "last_heard_at": NSNull()]
  }

  private func channelJSON(id: String = "chn_synthetic_1") -> [String: Any] {
    ["id": id, "name": "Synthetic Channel", "visibility": "private", "hash": "5f"]
  }

  private func contactWrite(_ write: [String: Any], contact: [String: Any]? = nil) -> Data {
    jsonData(["contact": contact as Any? ?? NSNull(), "device_write": write] as [String: Any])
  }

  private func channelWrite(_ write: [String: Any], channel: [String: Any]? = nil) -> Data {
    jsonData(["channel": channel as Any? ?? NSNull(), "device_write": write] as [String: Any])
  }

  private func body(_ request: HTTPRequest) throws -> [String: Any] {
    try unwrap(JSONSerialization.jsonObject(with: unwrap(request.body)) as? [String: Any])
  }

  private func definite(_ error: Error) -> Bool {
    (error as? ReaderAPIError)?.isDefiniteSendRefusal ?? false
  }

  // MARK: addContact

  @Test func `adding a contact by key posts the contract body with an idempotency key`() async throws {
    let t = transport(path: "/contacts", body: contactWrite(writeJSON(), contact: contactJSON()))
    let answer = try await makeClient(t).addContact(
      identityID: "idn_synthetic_alice", source: .publicKey(Self.publicKey, name: "Synthetic Bob"),
      idempotencyKey: "idem_synthetic_1"
    )
    expectEqual(answer.deviceWrite.status, .queued)
    expectEqual(answer.contact?.id, "cnt_synthetic_bob")
    let post = try unwrap(t.requests.last)
    expectEqual(post.method, .post)
    expectEqual(post.url.path, "/api/reader/v1/contacts")
    expectEqual(post.header("Idempotency-Key"), "idem_synthetic_1")
    expectEqual(post.header("X-CSRF-Token"), Self.csrf)
    expectEqual(post.header("Origin"), "https://reader.example.invalid")
    try expectEqual(String(decoding: unwrap(post.body), as: UTF8.self),
                    #"{"identity_id":"idn_synthetic_alice","source":{"kind":"public_key","name":"Synthetic Bob","public_key":""#
                      + Self.publicKey + #""}}"#)
  }

  @Test func `the other contact sources encode as the contract says`() async throws {
    let t = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.session()) },
      "/contacts": { _ in jsonResponse(201, self.contactWrite(self.writeJSON(), contact: self.contactJSON())) },
    ]))
    let client = makeClient(t)
    _ = try await client.addContact(identityID: "idn_synthetic_alice", source: .contact(id: "cnt_synthetic_bob"), idempotencyKey: "k1")
    _ = try await client.addContact(identityID: "idn_synthetic_alice", source: .link("mecon-contact:v1?key=x&name=Y"), idempotencyKey: "k2")
    let posts = t.requests.filter { $0.url.path.hasSuffix("/contacts") }
    try expectEqual(body(posts[0])["source"] as? [String: String], ["kind": "contact", "contact_id": "cnt_synthetic_bob"])
    try expectEqual(body(posts[1])["source"] as? [String: String], ["kind": "link", "link": "mecon-contact:v1?key=x&name=Y"])
  }

  @Test func `the body is byte for byte the same on a repeat`() async throws {
    let t = transport(path: "/contacts", body: contactWrite(writeJSON(), contact: contactJSON()))
    let client = makeClient(t)
    for _ in 0..<2 {
      _ = try await client.addContact(identityID: "idn_synthetic_alice", source: .publicKey(Self.publicKey, name: "N"), idempotencyKey: "k")
    }
    let posts = t.requests.filter { $0.url.path.hasSuffix("/contacts") }
    expectEqual(posts.count, 2)
    expectEqual(posts[0].body, posts[1].body)
    expectEqual(posts[0].header("Idempotency-Key"), posts[1].header("Idempotency-Key"))
  }

  @Test func `an accepted write is not applied until the Backend says so`() async throws {
    let queued = try await makeClient(transport(path: "/contacts", body: contactWrite(writeJSON(), contact: contactJSON())))
      .addContact(identityID: "idn_synthetic_alice", source: .contact(id: "cnt_synthetic_bob"), idempotencyKey: "k")
    expectFalse(queued.deviceWrite.isApplied)
    expectFalse(queued.deviceWrite.status.isFinal)
    let applied = try await makeClient(transport(path: "/contacts", body: contactWrite(writeJSON(status: "applied"), contact: contactJSON())))
      .addContact(identityID: "idn_synthetic_alice", source: .contact(id: "cnt_synthetic_bob"), idempotencyKey: "k")
    expectTrue(applied.deviceWrite.isApplied)
  }

  @Test func `an unknown write status is neither applied nor failed`() async throws {
    let answer = try await makeClient(transport(path: "/contacts", body: contactWrite(writeJSON(status: "sent_maybe"), contact: contactJSON())))
      .addContact(identityID: "idn_synthetic_alice", source: .contact(id: "cnt_synthetic_bob"), idempotencyKey: "k")
    expectEqual(answer.deviceWrite.status, .unknown)
    expectFalse(answer.deviceWrite.isApplied)
    expectFalse(answer.deviceWrite.status.isFinal)
  }

  @Test func `an answer for another kind, identity or target is not this write`() async throws {
    let wrong: [[String: Any]] = [
      writeJSON(kind: "contact_remove"),
      writeJSON(identity: "idn_synthetic_other"),
      writeJSON(target: ["kind": "channel", "id": "cnt_synthetic_bob"]),
      writeJSON(target: ["kind": "contact", "id": "cnt_synthetic_other"]),
    ]
    for write in wrong {
      let t = transport(path: "/contacts", body: contactWrite(write))
      do {
        _ = try await makeClient(t).addContact(identityID: "idn_synthetic_alice", source: .contact(id: "cnt_synthetic_bob"), idempotencyKey: "k")
        failTest("\(write)")
      } catch let error as ReaderAPIError {
        guard case .decoding = error else { failTest("\(error)"); continue }
        expectFalse(error.isDefiniteSendRefusal, "the write may exist")
      }
    }
  }

  @Test func `a contact that is not the write's target is refused`() async throws {
    let t = transport(path: "/contacts", body: contactWrite(writeJSON(), contact: contactJSON(id: "cnt_synthetic_other")))
    do {
      _ = try await makeClient(t).addContact(identityID: "idn_synthetic_alice", source: .publicKey(Self.publicKey, name: "N"), idempotencyKey: "k")
      failTest()
    } catch ReaderAPIError.decoding {}
  }

  @Test func `a repeat after an ambiguous failure posts the identical request`() async throws {
    let calls = Lock(0)
    let t = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.session()) },
      "/contacts": { _ in
        calls.with { $0 += 1; return $0 } == 1
          ? jsonResponse(503, errorBody("unavailable", retryable: true))
          : jsonResponse(200, self.contactWrite(self.writeJSON(), contact: self.contactJSON()))
      },
    ]))
    let client = makeClient(t)
    do {
      _ = try await client.addContact(identityID: "idn_synthetic_alice", source: .contact(id: "cnt_synthetic_bob"), idempotencyKey: "k")
      failTest()
    } catch {
      expectFalse(definite(error), "a 5xx is ambiguous")
    }
    expectEqual(calls.with { $0 }, 1, "never retried automatically")
    let answer = try await client.addContact(identityID: "idn_synthetic_alice", source: .contact(id: "cnt_synthetic_bob"), idempotencyKey: "k")
    expectEqual(answer.deviceWrite.status, .queued)
    let posts = t.requests.filter { $0.url.path.hasSuffix("/contacts") }
    expectEqual(posts[0].body, posts[1].body)
    expectEqual(posts[0].header("Idempotency-Key"), posts[1].header("Idempotency-Key"))
  }

  @Test func `a timeout and a lost connection are ambiguous, a 4xx is definite`() async throws {
    for (status, isDefinite) in [(404, true), (403, true), (409, true), (422, true), (429, true), (500, false)] {
      let t = transport(path: "/contacts", status: status, body: errorBody("x"))
      do {
        _ = try await makeClient(t).addContact(identityID: "i", source: .contact(id: "c"), idempotencyKey: "k"); failTest()
      } catch {
        expectEqual(definite(error), isDefinite, "\(status)")
      }
    }
    let lost = MockTransport(handler: { request in
      if request.url.path.hasSuffix("/session") { return jsonResponse(self.session()) }
      throw URLError(.timedOut)
    })
    do {
      _ = try await makeClient(lost).addContact(identityID: "i", source: .contact(id: "c"), idempotencyKey: "k"); failTest()
    } catch {
      expectFalse(definite(error))
    }
  }

  @Test func `the error codes of the writes keep their meaning`() async throws {
    let cases: [(Int, String)] = [(409, "already_member"), (409, "not_held"), (409, "revision_conflict"), (403, "public_channel_fixed"),
                                  (403, "identity_receive_only"), (422, "invalid_link")]
    for (status, code) in cases {
      let t = transport(path: "/contacts", status: status, body: errorBody(code))
      do {
        _ = try await makeClient(t).addContact(identityID: "i", source: .link("l"), idempotencyKey: "k"); failTest()
      } catch let error as ReaderAPIError {
        switch error {
        case let .conflict(b), let .forbidden(b), let .invalidRequest(b): expectEqual(b?.code, code)
        default: failTest("\(error)")
        }
      }
    }
  }

  @Test func `invalid add arguments are refused locally without a request`() async throws {
    let t = MockTransport(handler: router(["/session": { _ in jsonResponse(self.session()) }]))
    let client = makeClient(t)
    let long = String(repeating: "a", count: 129)
    let bad: [(String, ContactSource, String)] = [
      ("", .contact(id: "c"), "k"), ("i", .contact(id: "c"), ""), ("i", .contact(id: "c"), long),
      ("i", .contact(id: ""), "k"), ("i", .publicKey(String(repeating: "A", count: 64), name: "n"), "k"),
      ("i", .publicKey(String(repeating: "a", count: 63), name: "n"), "k"),
      ("i", .publicKey(Self.publicKey, name: ""), "k"),
      ("i", .publicKey(Self.publicKey, name: String(repeating: "é", count: 17)), "k"),
      ("i", .link(""), "k"), ("i", .link(String(repeating: "a", count: 513)), "k"),
    ]
    for (identity, source, key) in bad {
      do {
        _ = try await client.addContact(identityID: identity, source: source, idempotencyKey: key); failTest("\(source)")
      } catch ReaderAPIError.invalidArgument {}
    }
    expectEqual(t.requests.count, 0)
    // The name bound is 32 UTF-8 bytes, inclusive.
    let ok = transport(path: "/contacts", body: contactWrite(writeJSON(target: ["kind": "contact", "id": "c"]), contact: contactJSON(id: "c")))
    _ = try await makeClient(ok).addContact(identityID: "idn_synthetic_alice", source: .publicKey(Self.publicKey, name: String(repeating: "é", count: 16)), idempotencyKey: "k")
  }

  @Test func `an empty or overlong idempotency key is refused locally on every keyed write`() async throws {
    let t = MockTransport(handler: router(["/session": { _ in jsonResponse(self.session()) }]))
    let c = makeClient(t)
    for key in ["", String(repeating: "k", count: 129)] {
      let calls: [() async throws -> Void] = [
        { _ = try await c.addContact(identityID: "i", source: .contact(id: "c"), idempotencyKey: key) },
        { _ = try await c.removeContact(contactID: "c", identityID: "i", idempotencyKey: key) },
        { _ = try await c.addChannel(identityID: "i", source: .catalogue(channelID: "c"), idempotencyKey: key) },
        { _ = try await c.leaveChannel(channelID: "c", identityID: "i", idempotencyKey: key) },
      ]
      for call in calls {
        do {
          try await call(); failTest()
        } catch ReaderAPIError.invalidArgument {}
      }
    }
    expectEqual(t.requests.count, 0)
  }

  // MARK: capability

  @Test func `every write operation needs contact_channel_writes and makes no request without it`() async throws {
    for state in ["unavailable", "forbidden"] {
      let t = MockTransport(handler: router(["/session": { _ in jsonResponse(self.session(state)) }]))
      let c = makeClient(t)
      let calls: [(String, () async throws -> Void)] = [
        ("addContact", { _ = try await c.addContact(identityID: "i", source: .contact(id: "c"), idempotencyKey: "k") }),
        ("updateContact", { _ = try await c.updateContact(contactID: "c", ContactUpdate(favourite: true)) }),
        ("removeContact", { _ = try await c.removeContact(contactID: "c", identityID: "i", idempotencyKey: "k") }),
        ("addChannel", { _ = try await c.addChannel(identityID: "i", source: .catalogue(channelID: "c"), idempotencyKey: "k") }),
        ("listChannelCatalogue", { _ = try await c.listChannelCatalogue() }),
        ("leaveChannel", { _ = try await c.leaveChannel(channelID: "c", identityID: "i", idempotencyKey: "k") }),
        ("createChannelInvite", { _ = try await c.createChannelInvite(channelID: "c") }),
        ("getDeviceWrite", { _ = try await c.getDeviceWrite(id: "w") }),
      ]
      for (name, call) in calls {
        do {
          try await call(); failTest(name)
        } catch let ReaderAPIError.unsupportedOperation(message) {
          expectTrue(message.contains("contact_channel_writes"), message)
        }
      }
      expectEqual(Set(t.requests.map(\.url.path)), ["/api/reader/v1/session"], state)
    }
  }

  @Test func `an absent capability reads as unavailable`() async throws {
    let t = MockTransport(handler: router(["/session": { _ in jsonResponse(sessionData()) }]))
    do {
      _ = try await makeClient(t).listChannelCatalogue(); failTest()
    } catch ReaderAPIError.unsupportedOperation {}
  }

  // MARK: updateContact

  @Test func `a contact update patches only what is given, and clears a label with null`() async throws {
    let t = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.session()) },
      "/contacts/cnt_synthetic_bob": { _ in jsonResponse(200, jsonData(self.contactJSON())) },
    ]))
    let client = makeClient(t)
    _ = try await client.updateContact(contactID: "cnt_synthetic_bob", ContactUpdate(label: .clear))
    _ = try await client.updateContact(contactID: "cnt_synthetic_bob", ContactUpdate(label: .set("Synthetic"), favourite: true, expectedRevision: 3))
    _ = try await client.updateContact(contactID: "cnt_synthetic_bob", ContactUpdate(favourite: false))
    let patches = t.requests.filter { $0.method == .patch }
    expectEqual(patches.count, 3)
    guard patches.count == 3 else { return }
    expectEqual(patches[0].url.path, "/api/reader/v1/contacts/cnt_synthetic_bob")
    expectEqual(patches[0].header("X-CSRF-Token"), Self.csrf)
    expectEqual(patches[0].header("Origin"), "https://reader.example.invalid")
    expectEqual(patches[0].header("Idempotency-Key"), nil)
    try expectEqual(String(decoding: unwrap(patches[0].body), as: UTF8.self), #"{"label":null}"#)
    try expectEqual(String(decoding: unwrap(patches[1].body), as: UTF8.self), #"{"expected_revision":3,"favourite":true,"label":"Synthetic"}"#)
    try expectEqual(String(decoding: unwrap(patches[2].body), as: UTF8.self), #"{"favourite":false}"#)
  }

  @Test func `a contact update outside the contract's bounds is refused locally`() async throws {
    let t = MockTransport(handler: router(["/session": { _ in jsonResponse(self.session()) }]))
    let client = makeClient(t)
    let bad: [(String, ContactUpdate)] = [
      ("c", ContactUpdate()), ("c", ContactUpdate(expectedRevision: 1)),
      ("c", ContactUpdate(label: .set("  \n "))), ("c", ContactUpdate(label: .set(""))),
      ("c", ContactUpdate(label: .set(String(repeating: "é", count: 33)))),
      ("c", ContactUpdate(favourite: true, expectedRevision: -1)), ("", ContactUpdate(favourite: true)),
    ]
    for (id, update) in bad {
      do {
        _ = try await client.updateContact(contactID: id, update); failTest("\(update)")
      } catch ReaderAPIError.invalidArgument {}
    }
    expectEqual(t.requests.count, 0)
  }

  @Test func `a revision conflict is a definite refusal and an answer for another contact is refused`() async throws {
    let conflict = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.session()) },
      "/contacts/c": { _ in jsonResponse(409, errorBody("revision_conflict")) },
    ]))
    do {
      _ = try await makeClient(conflict).updateContact(contactID: "c", ContactUpdate(favourite: true, expectedRevision: 1)); failTest()
    } catch let error as ReaderAPIError {
      guard case let .conflict(b) = error else { failTest("\(error)"); return }
      expectEqual(b?.code, "revision_conflict")
    }
    let other = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.session()) },
      "/contacts/c": { _ in jsonResponse(200, jsonData(self.contactJSON(id: "cnt_synthetic_other"))) },
    ]))
    do {
      _ = try await makeClient(other).updateContact(contactID: "c", ContactUpdate(favourite: true)); failTest()
    } catch ReaderAPIError.decoding {}
  }

  // MARK: removeContact and leaveChannel

  @Test func `removing a contact deletes with the identity in the query and an idempotency key`() async throws {
    let t = transport(path: "/contacts/cnt_synthetic_bob",
                      body: contactWrite(writeJSON(kind: "contact_remove", status: "applied")))
    let answer = try await makeClient(t).removeContact(contactID: "cnt_synthetic_bob", identityID: "idn_synthetic_alice", idempotencyKey: "idem_1")
    expectNil(answer.contact)
    expectTrue(answer.deviceWrite.isApplied)
    let request = try unwrap(t.requests.last)
    expectEqual(request.method, .delete)
    expectEqual(request.url.path, "/api/reader/v1/contacts/cnt_synthetic_bob")
    expectEqual(request.url.query, "identity_id=idn_synthetic_alice")
    expectEqual(request.header("Idempotency-Key"), "idem_1")
    expectEqual(request.header("X-CSRF-Token"), Self.csrf)
    expectEqual(request.header("Origin"), "https://reader.example.invalid")
    expectNil(request.body)
  }

  @Test func `a removal answered as another write is refused`() async throws {
    for write in [writeJSON(kind: "contact_add"), writeJSON(kind: "contact_remove", target: ["kind": "contact", "id": "cnt_synthetic_other"]),
                  writeJSON(kind: "contact_remove", identity: "idn_synthetic_other")] {
      let t = transport(path: "/contacts/cnt_synthetic_bob", body: contactWrite(write))
      do {
        _ = try await makeClient(t).removeContact(contactID: "cnt_synthetic_bob", identityID: "idn_synthetic_alice", idempotencyKey: "k"); failTest()
      } catch ReaderAPIError.decoding {}
    }
  }

  @Test func `a path-unsafe id stays one path segment`() async throws {
    let t = transport(path: "/ok", body: Data())
    _ = try? await makeClient(t).removeContact(contactID: "../x?y", identityID: "a&b", idempotencyKey: "k")
    let request = try unwrap(t.requests.last)
    expectEqual(request.url.absoluteString, "https://reader.example.invalid/api/reader/v1/contacts/..%2Fx%3Fy?identity_id=a%26b")
  }

  @Test func `leaving a channel deletes with the identity in the query and an idempotency key`() async throws {
    let t = transport(path: "/channels/chn_synthetic_1", body: channelWrite(
      writeJSON(kind: "channel_leave", target: ["kind": "channel", "id": "chn_synthetic_1"], status: "applied")
    ))
    let answer = try await makeClient(t).leaveChannel(channelID: "chn_synthetic_1", identityID: "idn_synthetic_alice", idempotencyKey: "idem_2")
    expectNil(answer.channel)
    expectTrue(answer.deviceWrite.isApplied)
    let request = try unwrap(t.requests.last)
    expectEqual(request.method, .delete)
    expectEqual(request.url.query, "identity_id=idn_synthetic_alice")
    expectEqual(request.header("Idempotency-Key"), "idem_2")
    expectNil(request.body)
  }

  @Test func `a public channel that is fixed is a definite forbidden`() async throws {
    let t = transport(path: "/channels/chn_pub", status: 403, body: errorBody("public_channel_fixed"))
    do {
      _ = try await makeClient(t).leaveChannel(channelID: "chn_pub", identityID: "i", idempotencyKey: "k"); failTest()
    } catch let error as ReaderAPIError {
      guard case let .forbidden(b) = error else { failTest("\(error)"); return }
      expectEqual(b?.code, "public_channel_fixed")
      expectTrue(error.isDefiniteSendRefusal)
    }
  }

  @Test func `a CSRF refusal on a delete is retried once with the same key`() async throws {
    let tokens = Lock(["csrf_synthetic_OLD_OLD_OLD_", "csrf_synthetic_NEW_NEW_NEW_"])
    let t = MockTransport(handler: router([
      "/session": { _ in jsonResponse(sessionData(extra: ["contact_channel_writes": "available"], csrf: tokens.with { $0.removeFirst() })) },
      "/channels/c": { request in
        request.header("X-CSRF-Token") == "csrf_synthetic_NEW_NEW_NEW_"
          ? jsonResponse(201, self.channelWrite(self.writeJSON(kind: "channel_leave", target: ["kind": "channel", "id": "c"])))
          : jsonResponse(403, errorBody("csrf_failed"))
      },
    ]))
    _ = try await makeClient(t).leaveChannel(channelID: "c", identityID: "idn_synthetic_alice", idempotencyKey: "k")
    let deletes = t.requests.filter { $0.method == .delete }
    expectEqual(deletes.count, 2)
    expectEqual(deletes[1].header("Idempotency-Key"), "k")
  }

  // MARK: addChannel

  @Test func `adding a channel by key sends the key once and never shows it`() async throws {
    let write = writeJSON(kind: "channel_add", target: ["kind": "channel", "id": "chn_synthetic_1"], status: "applied", slot: 2)
    let t = transport(path: "/channels", body: channelWrite(write, channel: channelJSON()))
    let source = ChannelSource.key(name: "Synthetic Channel", key: Self.key)
    let answer = try await makeClient(t).addChannel(identityID: "idn_synthetic_alice", source: source, idempotencyKey: "idem_3")
    expectEqual(answer.deviceWrite.slot, 2)
    expectEqual(answer.channel?.id, "chn_synthetic_1")
    let post = try unwrap(t.requests.last)
    expectEqual(post.header("Idempotency-Key"), "idem_3")
    try expectEqual(String(decoding: unwrap(post.body), as: UTF8.self),
                    #"{"identity_id":"idn_synthetic_alice","source":{"key":""# + Self.key + #"","kind":"key","name":"Synthetic Channel"}}"#)
    for text in ["\(source)", String(reflecting: source), "\(answer)"] {
      expectFalse(text.contains(Self.key), "the key must never be printed")
    }
  }

  @Test func `a bad key never appears in the refusal`() async throws {
    let t = MockTransport(handler: router(["/session": { _ in jsonResponse(self.session()) }]))
    let badKey = "ZZ-not-hex-key-0123456789"
    do {
      _ = try await makeClient(t).addChannel(identityID: "i", source: .key(name: "n", key: badKey), idempotencyKey: "k"); failTest()
    } catch let ReaderAPIError.invalidArgument(message) {
      expectFalse(message.contains(badKey), message)
    }
    expectEqual(t.requests.count, 0)
  }

  @Test func `the other channel sources encode as the contract says`() async throws {
    let write = writeJSON(kind: "channel_add", target: ["kind": "channel", "id": "chn_synthetic_1"])
    let t = transport(path: "/channels", body: channelWrite(write, channel: channelJSON()))
    let client = makeClient(t)
    _ = try await client.addChannel(identityID: "idn_synthetic_alice", source: .catalogue(channelID: "chn_synthetic_1"), idempotencyKey: "k1")
    _ = try await client.addChannel(identityID: "idn_synthetic_alice", source: .invite("mecon-channel:v1?invite=abc"), idempotencyKey: "k2")
    let posts = t.requests.filter { $0.url.path.hasSuffix("/channels") }
    try expectEqual(body(posts[0])["source"] as? [String: String], ["kind": "catalogue", "channel_id": "chn_synthetic_1"])
    try expectEqual(body(posts[1])["source"] as? [String: String], ["kind": "invite", "invite": "mecon-channel:v1?invite=abc"])
  }

  @Test func `a failed channel write reads as failed with its reason`() async throws {
    let write = writeJSON(kind: "channel_add", target: ["kind": "channel", "id": "chn_synthetic_1"], status: "failed",
                          detail: "no_free_slot: Synthetic Channel")
    let t = transport(path: "/channels", body: channelWrite(write))
    let answer = try await makeClient(t).addChannel(identityID: "idn_synthetic_alice", source: .catalogue(channelID: "chn_synthetic_1"), idempotencyKey: "k")
    expectEqual(answer.deviceWrite.status, .failed)
    expectFalse(answer.deviceWrite.isApplied)
    expectTrue(answer.deviceWrite.status.isFinal)
    expectEqual(answer.deviceWrite.reasonCode, "no_free_slot")
  }

  @Test func `invalid channel arguments are refused locally`() async throws {
    let t = MockTransport(handler: router(["/session": { _ in jsonResponse(self.session()) }]))
    let client = makeClient(t)
    let bad: [ChannelSource] = [
      .catalogue(channelID: ""), .key(name: "", key: Self.key), .key(name: String(repeating: "é", count: 17), key: Self.key),
      .key(name: "n", key: String(repeating: "A", count: 32)), .key(name: "n", key: String(repeating: "a", count: 31)),
      .invite(""), .invite(String(repeating: "a", count: 513)),
    ]
    for source in bad {
      do {
        _ = try await client.addChannel(identityID: "i", source: source, idempotencyKey: "k"); failTest("\(source)")
      } catch ReaderAPIError.invalidArgument {}
    }
    expectEqual(t.requests.count, 0)
  }

  // MARK: catalogue, invites, device write

  @Test func `the catalogue is read from the fixture`() async throws {
    let t = try transport(path: "/channel-catalogue", status: 200, body: Contract.fixture("channel-catalogue"))
    let page = try await makeClient(t).listChannelCatalogue()
    expectEqual(page.items.map(\.joined), [true, false])
    expectEqual(page.items.last?.visibility, .private)
    expectEqual(t.requests.last?.method, .get)
    expectEqual(t.requests.last?.url.path, "/api/reader/v1/channel-catalogue")
  }

  @Test func `a catalogue entry outside the contract is refused`() async throws {
    var object = try Contract.fixtureObject("channel-catalogue")
    var items = try unwrap(object["items"] as? [[String: Any]])
    items[0]["hash"] = "ZZ"
    object["items"] = items
    do {
      _ = try await makeClient(transport(path: "/channel-catalogue", status: 200, body: jsonData(object))).listChannelCatalogue(); failTest()
    } catch ReaderAPIError.decoding {}
    items[0]["hash"] = "11"; items[0].removeValue(forKey: "joined"); object["items"] = items
    do {
      _ = try await makeClient(transport(path: "/channel-catalogue", status: 200, body: jsonData(object))).listChannelCatalogue(); failTest()
    } catch ReaderAPIError.decoding {}
  }

  @Test func `an invite is minted without a body when nothing is asked, and with one when it is`() async throws {
    let t = try transport(path: "/channels/chan_demo_0002/invites", body: Contract.fixture("channel-invite"))
    let client = makeClient(t)
    let invite = try await client.createChannelInvite(channelID: "chan_demo_0002")
    expectEqual(invite.maxUses, 1)
    expectEqual(invite.channelID, "chan_demo_0002")
    _ = try await client.createChannelInvite(channelID: "chan_demo_0002", ChannelInviteRequest(expiresInSeconds: 3600, maxUses: 1))
    let posts = t.requests.filter { $0.url.path.hasSuffix("/invites") }
    expectEqual(posts.count, 2)
    expectNil(posts[0].body)
    expectEqual(posts[0].header("X-CSRF-Token"), Self.csrf)
    expectEqual(posts[0].header("Origin"), "https://reader.example.invalid")
    expectNil(posts[0].header("Idempotency-Key"))
    try expectEqual(String(decoding: unwrap(posts[1].body), as: UTF8.self), #"{"expires_in_s":3600,"max_uses":1}"#)
  }

  @Test func `invite requests outside the contract are refused locally`() async throws {
    let t = MockTransport(handler: router(["/session": { _ in jsonResponse(self.session()) }]))
    let client = makeClient(t)
    for request in [ChannelInviteRequest(expiresInSeconds: 0), ChannelInviteRequest(expiresInSeconds: 604_801), ChannelInviteRequest(maxUses: 0)] {
      do {
        _ = try await client.createChannelInvite(channelID: "c", request); failTest()
      } catch ReaderAPIError.invalidArgument {}
    }
    do {
      _ = try await client.createChannelInvite(channelID: ""); failTest()
    } catch ReaderAPIError.invalidArgument {}
    expectEqual(t.requests.count, 0)
    let ok = try transport(path: "/invites", body: Contract.fixture("channel-invite"))
    _ = try await makeClient(ok).createChannelInvite(channelID: "chan_demo_0002", ChannelInviteRequest(expiresInSeconds: 604_800))
  }

  @Test func `an invite for another channel or with a key-like shape is refused`() async throws {
    let other = try transport(path: "/invites", body: Contract.fixture("channel-invite"))
    do {
      _ = try await makeClient(other).createChannelInvite(channelID: "chn_synthetic_other"); failTest()
    } catch ReaderAPIError.decoding {}
    for bad in ["https://example.org/x", "mecon-channel:v1?invite=short", "mecon-channel:v1?invite=" + String(repeating: "a", count: 129),
                "mecon-channel:v1?invite=abcdefghijklmnopqrstu+/", "mecon-channel:v1?invite=abcdefghijklmnopqrstuvé"] {
      var object = try Contract.fixtureObject("channel-invite")
      object["invite"] = bad
      do {
        _ = try await makeClient(transport(path: "/invites", body: jsonData(object))).createChannelInvite(channelID: "chan_demo_0002"); failTest(bad)
      } catch ReaderAPIError.decoding {}
    }
    var zero = try Contract.fixtureObject("channel-invite")
    zero["max_uses"] = 0
    do {
      _ = try await makeClient(transport(path: "/invites", body: jsonData(zero))).createChannelInvite(channelID: "chan_demo_0002"); failTest()
    } catch ReaderAPIError.decoding {}
  }

  @Test func `a channel that is not shareable is a definite 403 and a throttled mint carries Retry-After`() async throws {
    let denied = transport(path: "/invites", status: 403, body: errorBody("channel_not_shareable"))
    do {
      _ = try await makeClient(denied).createChannelInvite(channelID: "c"); failTest()
    } catch let error as ReaderAPIError {
      guard case let .forbidden(b) = error else { failTest("\(error)"); return }
      expectEqual(b?.code, "channel_not_shareable")
    }
    let throttled = MockTransport(handler: router([
      "/session": { _ in jsonResponse(self.session()) },
      "/invites": { _ in jsonResponse(429, errorBody("throttled", retryable: true), headers: ["Retry-After": "30"]) },
    ]))
    do {
      _ = try await makeClient(throttled).createChannelInvite(channelID: "c"); failTest()
    } catch let ReaderAPIError.rateLimited(retryAfter, _) {
      expectEqual(retryAfter, 30)
    }
  }

  @Test func `a device write is read by id`() async throws {
    let t = try transport(path: "/device-writes/dwr_demo_0002", status: 200, body: Contract.fixture("device-write-failed"))
    let write = try await makeClient(t).getDeviceWrite(id: "dwr_demo_0002")
    expectEqual(write.status, .failed)
    expectEqual(write.kind, .channelAdd)
    expectEqual(write.reasonCode, "no_free_slot")
    expectEqual(t.requests.last?.method, .get)
    expectEqual(t.requests.last?.url.path, "/api/reader/v1/device-writes/dwr_demo_0002")
  }

  @Test func `a device write answering another id, or a slot below 1, is refused`() async throws {
    let other = try transport(path: "/device-writes/dwr_other", status: 200, body: Contract.fixture("device-write-failed"))
    do {
      _ = try await makeClient(other).getDeviceWrite(id: "dwr_other"); failTest()
    } catch ReaderAPIError.decoding {}
    var object = try Contract.fixtureObject("device-write-failed")
    object["slot"] = 0
    do {
      _ = try await makeClient(transport(path: "/device-writes/dwr_demo_0002", status: 200, body: jsonData(object))).getDeviceWrite(id: "dwr_demo_0002"); failTest()
    } catch ReaderAPIError.decoding {}
    do {
      _ = try await makeClient(MockTransport(handler: router(["/session": { _ in jsonResponse(self.session()) }]))).getDeviceWrite(id: ""); failTest()
    } catch ReaderAPIError.invalidArgument {}
  }

  @Test func `the contact write fixture decodes with a queued write`() throws {
    let answer = try JSONDecoder().decode(ContactWrite.self, from: Contract.fixture("contact-write-queued"))
    expectEqual(answer.deviceWrite.status, .queued)
    expectEqual(answer.deviceWrite.kind, .contactAdd)
    expectEqual(answer.contact?.id, "cnt_demo_0007")
  }

  @Test func `a write missing a required member or with an unknown kind fails to decode`() throws {
    for key in ["id", "kind", "identity_id", "target", "status", "created_at", "updated_at"] {
      var object = try Contract.fixtureObject("device-write-failed")
      object.removeValue(forKey: key)
      try expectThrows(JSONDecoder().decode(DeviceWrite.self, from: jsonData(object)), key)
    }
    var object = try Contract.fixtureObject("device-write-failed")
    object["kind"] = "contact_rename"
    try expectThrows(JSONDecoder().decode(DeviceWrite.self, from: jsonData(object)))
    var missing = try Contract.fixtureObject("contact-write-queued")
    missing.removeValue(forKey: "contact")
    try expectThrows(JSONDecoder().decode(ContactWrite.self, from: jsonData(missing)))
  }
}
