import Foundation
@testable import MECONReaderAPI
import Testing

private let valueOne = "mcc_synthetic_value_one_0123456789abcdef"
private let valueTwo = "mcc_synthetic_value_two_0123456789abcdef"
private let scopeAlice = OfflineCacheScope.host("reader.example.invalid", userID: "usr_synthetic_alice")

private func issued(source: String = "src_0123456789abcdef", credential: String = "ccr_synthetic_1", value: String = valueOne) throws -> IssuedCoverageCredential {
  let json = jsonData(["source_id": source, "credential": [
    "id": credential, "kind": "native", "created_at": "2030-01-01T00:00:00Z", "expires_at": NSNull(), "value": value,
  ] as [String: Any]] as [String: Any])
  return try JSONDecoder().decode(IssuedCoverageCredential.self, from: json)
}

private func provider(scope: OfflineCacheScope = scopeAlice, shelf: InMemoryCoverageCredentialShelf = InMemoryCoverageCredentialShelf())
  -> StoredCoverageCredentialProvider {
  StoredCoverageCredentialProvider(store: InMemoryCoverageCredentialStore(scope: scope, shelf: shelf))
}

/// Answers a revocation from a script.
private final class FakeRevoker: CoverageCredentialRevoking {
  let calls = Lock([(String, String)]())
  let behaviour: @Sendable () async throws -> CoverageCredential
  init(_ behaviour: @escaping @Sendable () async throws -> CoverageCredential) {
    self.behaviour = behaviour
  }

  func revokeCoverageCredential(sourceID: String, credentialID: String) async throws -> CoverageCredential {
    calls.with { $0.append((sourceID, credentialID)) }
    return try await behaviour()
  }
}

private func revokedCredential(id: String = "ccr_synthetic_1") throws -> CoverageCredential {
  try JSONDecoder().decode(CoverageCredential.self, from: jsonData([
    "id": id, "kind": "native", "created_at": "2030-01-01T00:00:00Z", "expires_at": NSNull(), "state": "revoked", "revoked_at": "2030-01-02T00:00:00Z",
  ] as [String: Any]))
}

@Suite(.timeLimit(.minutes(1))) struct StoredCoverageCredentialTests {
  // MARK: Keeping and reading

  @Test func `an adopted credential is what the uploader is given, for any endpoint`() async throws {
    let provider = provider()
    await check(provider.credential(for: endpointA) == nil, true)
    try provider.adopt(issued())
    await check(provider.credential(for: endpointA), valueOne)
    await check(provider.credential(for: endpointB), valueOne)
    let held = try unwrap(provider.current())
    expectEqual(held.sourceID, "src_0123456789abcdef")
    expectEqual(held.credentialID, "ccr_synthetic_1")
  }

  @Test func `adopting again replaces the credential: a rotation's new value wins`() async throws {
    let provider = provider()
    try provider.adopt(issued())
    try provider.adopt(issued(credential: "ccr_synthetic_2", value: valueTwo))
    await check(provider.credential(for: endpointA), valueTwo)
    try expectEqual(provider.current()?.credentialID, "ccr_synthetic_2")
  }

  @Test func `the value appears in no description of what is held`() throws {
    let provider = provider()
    try provider.adopt(issued())
    let held = try unwrap(provider.current())
    var dumped = ""
    dump(held, to: &dumped)
    for text in ["\(held)", String(describing: held), String(reflecting: held), dumped] {
      expectFalse(text.contains(valueOne), "the value must not print")
      expectFalse(text.contains("value_one"), "no part of it either")
    }
    expectTrue("\(held)".contains("ccr_synthetic_1"))
  }

  @Test func `forget deletes on this device and nothing else`() async throws {
    let provider = provider()
    try provider.adopt(issued())
    try provider.forget()
    await check(provider.credential(for: endpointA) == nil, true)
    try provider.forget()
  }

  // MARK: Scope

  @Test func `two accounts on one device never see each other's credential`() async throws {
    let shelf = InMemoryCoverageCredentialShelf()
    let alice = provider(scope: scopeAlice, shelf: shelf)
    let otherUser = provider(scope: .host("reader.example.invalid", userID: "usr_synthetic_bob"), shelf: shelf)
    let otherHost = provider(scope: .host("other.example.invalid", userID: "usr_synthetic_alice"), shelf: shelf)
    let deployment = provider(scope: .deployment("dep_synthetic", userID: "usr_synthetic_alice"), shelf: shelf)
    try alice.adopt(issued())
    for stranger in [otherUser, otherHost, deployment] {
      await check(stranger.credential(for: endpointA) == nil, true)
    }
    try otherUser.adopt(issued(credential: "ccr_synthetic_9", value: valueTwo))
    await check(alice.credential(for: endpointA), valueOne)
    try otherUser.forget()
    await check(alice.credential(for: endpointA), valueOne)
    let sameAccount = provider(scope: .host("READER.example.invalid", userID: "usr_synthetic_alice"), shelf: shelf)
    await check(sameAccount.credential(for: endpointA), valueOne, "the host is compared lower-cased")
  }

  // MARK: credential_revoked

  @Test func `a revoked credential is deleted, and a rotated-in one is not`() async throws {
    let provider = provider()
    try provider.adopt(issued())
    await provider.credentialWasRevoked("some other value")
    await check(provider.credential(for: endpointA), valueOne, "another value's revocation changes nothing")
    await provider.credentialWasRevoked(valueOne)
    await check(provider.credential(for: endpointA) == nil, true)
    try expectNil(provider.current())
  }

  private func rig(_ provider: StoredCoverageCredentialProvider, _ handler: @escaping ScriptedTransport.Handler) async throws
    -> (uploader: CoverageUploader, transport: ScriptedTransport) {
    let outbox = try await CoverageOutbox(storage: MemoryStorage(), sealer: TestSealer())
    let transport = ScriptedTransport(handler)
    let uploader = CoverageUploader(
      outbox: outbox, transport: transport, credentials: provider, consent: FakeConsent(true), clock: FakeClock(), random: FakeRandom(fixed: 0),
      configuration: CoverageUploaderConfiguration(endpoints: [endpointA])
    )
    _ = try await uploader.record(rx(1))
    return (uploader, transport)
  }

  @Test func `401 credential_revoked deletes the stored credential and stops: no retry, no further request`() async throws {
    let provider = provider()
    try provider.adopt(issued())
    let (uploader, transport) = try await rig(provider) { _, _ in errorResponse(401, "credential_revoked") }
    try await check(uploader.flush(), .blocked(.credentialRefused(code: "credential_revoked")))
    try expectNil(provider.current(), "the revoked credential must be gone")
    for _ in 0..<3 {
      try await check(uploader.flush(), .blocked(.noCredential))
    }
    check(transport.count, 1)
    check(transport.all.first?.bearer, valueOne)
  }

  @Test func `a new credential after a revocation works again`() async throws {
    let provider = provider()
    try provider.adopt(issued())
    let (uploader, transport) = try await rig(provider) { request, _ in
      request.bearer == valueTwo ? okAnswer(for: request) : errorResponse(401, "credential_revoked")
    }
    try await check(uploader.flush(), .blocked(.credentialRefused(code: "credential_revoked")))
    try provider.adopt(issued(credential: "ccr_synthetic_2", value: valueTwo))
    try await check(uploader.flush(), .delivered(accepted: 1, duplicate: 0, rejected: 0, remaining: 0))
    check(transport.all.map(\.bearer), [valueOne, valueTwo])
  }

  @Test func `only credential_revoked on 401 deletes it: other refusals keep the credential`() async throws {
    let refusals: [(Int, String)] = [(401, "unauthenticated"), (401, "wrong_credential_kind"), (403, "consent_required"), (403, "consent_withdrawn"),
                                     (403, "credential_revoked"), (503, "unavailable"), (429, "rate_limited")]
    for (status, code) in refusals {
      let provider = provider()
      try provider.adopt(issued())
      let (uploader, _) = try await rig(provider) { _, _ in errorResponse(status, code) }
      _ = try await uploader.flush()
      try expectEqual(provider.current()?.reveal(), valueOne, "\(status) \(code) must keep the credential")
    }
  }

  // MARK: Revoking on sign-out

  @Test func `sign-out revokes the held credential on the Backend, then deletes it here`() async throws {
    let provider = provider()
    try provider.adopt(issued())
    let revoker = try FakeRevoker { try revokedCredential() }
    try await check(provider.revokeAndForget(using: revoker), .revokedAndForgotten)
    expectEqual(revoker.calls.with { $0.map { "\($0.0) \($0.1)" } }, ["src_0123456789abcdef ccr_synthetic_1"])
    try expectNil(provider.current())
  }

  @Test func `with nothing held there is nothing to revoke`() async throws {
    let revoker = try FakeRevoker { try revokedCredential() }
    try await check(provider().revokeAndForget(using: revoker), .nothingHeld)
    expectEqual(revoker.calls.with { $0.count }, 0)
  }

  @Test func `a Backend that has no such credential counts as revoked`() async throws {
    let provider = provider()
    try provider.adopt(issued())
    let revoker = FakeRevoker { throw ReaderAPIError.notFound(nil) }
    try await check(provider.revokeAndForget(using: revoker), .revokedAndForgotten)
    try expectNil(provider.current())
  }

  @Test func `when the revocation fails the credential is kept so it can be tried again`() async throws {
    let errors: [ReaderAPIError] = [.transport("offline"), .timeout, .unauthenticated(nil), .server(status: 503, nil), .rateLimited(retryAfter: 3, nil), .forbidden(nil)]
    for failure in errors {
      let provider = provider()
      try provider.adopt(issued())
      let revoker = FakeRevoker { throw failure }
      do { _ = try await provider.revokeAndForget(using: revoker); failTest("\(failure) was swallowed") } catch let error as ReaderAPIError { expectEqual(error, failure) }
      try expectEqual(provider.current()?.reveal(), valueOne, "\(failure): the credential must stay")
    }
  }

  @Test func `a credential adopted while the revocation was out is not deleted with the old one`() async throws {
    let provider = provider()
    try provider.adopt(issued())
    let revoker = FakeRevoker { [provider] in
      try provider.adopt(issued(credential: "ccr_synthetic_2", value: valueTwo))
      return try revokedCredential()
    }
    _ = try await provider.revokeAndForget(using: revoker)
    try expectEqual(provider.current()?.credentialID, "ccr_synthetic_2")
  }

  // MARK: The slot over an item

  @Test func `a stored item that is not a credential reads as none and is replaced by the next save`() throws {
    let item = FakeSecretItem()
    let store = CoverageItemCredentialStore(item: item)
    try expectNil(store.load())
    item.value.with { $0 = Data("not json".utf8) }
    try expectNil(store.load())
    try store.save(StoredCoverageCredential(sourceID: "src_0123456789abcdef", credentialID: "ccr_1", value: valueOne))
    try expectEqual(store.load()?.reveal(), valueOne)
    try store.save(StoredCoverageCredential(sourceID: "src_0123456789abcdef", credentialID: "ccr_2", value: valueTwo))
    try expectEqual(store.load()?.credentialID, "ccr_2")
    try store.delete()
    try expectNil(store.load())
  }

  @Test func `a save that cannot be written is an error, not a silent loss`() throws {
    let item = FakeSecretItem()
    item.raceWinner.with { $0 = Data("winner".utf8) }
    let store = CoverageItemCredentialStore(item: item)
    do { try store.save(StoredCoverageCredential(sourceID: "src_0123456789abcdef", credentialID: "ccr_1", value: valueOne)); failTest("saved") } catch let error as CoverageCredentialStoreError {
      expectEqual(error, .storeFailed(operation: "write", status: 0))
    }
  }

  @Test func `the stored form names the source and credential and holds the value`() throws {
    let item = FakeSecretItem()
    try CoverageItemCredentialStore(item: item).save(StoredCoverageCredential(sourceID: "src_0123456789abcdef", credentialID: "ccr_1", value: valueOne))
    let stored = try unwrap(item.value.with { $0 })
    let object = try unwrap(JSONSerialization.jsonObject(with: stored) as? [String: String])
    expectEqual(object, ["source_id": "src_0123456789abcdef", "credential_id": "ccr_1", "value": valueOne])
  }

  // MARK: The Keychain query

  #if canImport(Security) && canImport(CryptoKit)
    @Test func `the Keychain item is this device only, readable after first unlock and not synchronisable`() {
      let item = KeychainCoverageCredentialStore.item(scope: scopeAlice, service: "mecon.coverage-credential")
      let query = item.addQuery(Data("x".utf8))
      expectEqual(query[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
      expectEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
      expectEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
      expectEqual(query[kSecAttrService as String] as? String, "mecon.coverage-credential")
      expectEqual(query[kSecValueData as String] as? Data, Data("x".utf8))
      // Reads and deletes name the same item and ask for no other synchronisation.
      expectEqual(item.identity[kSecAttrSynchronizable as String] as? Bool, false)
      expectEqual(item.identity[kSecAttrAccount as String] as? String, query[kSecAttrAccount as String] as? String)
    }

    @Test func `the item's account is one name per user and Deployment or host, and shows neither`() {
      func account(_ scope: OfflineCacheScope) -> String {
        KeychainCoverageCredentialStore.account(for: scope)
      }
      let base = account(scopeAlice)
      expectEqual(base, account(.host("reader.example.invalid", userID: "usr_synthetic_alice")))
      expectEqual(base, account(.host("READER.example.invalid", userID: "usr_synthetic_alice")))
      expectTrue(base != account(.host("reader.example.invalid", userID: "usr_synthetic_bob")), "another user")
      expectTrue(base != account(.host("other.example.invalid", userID: "usr_synthetic_alice")), "another host")
      expectTrue(base != account(.deployment("reader.example.invalid", userID: "usr_synthetic_alice")), "a Deployment is not a host")
      expectFalse(base.contains("alice"))
      expectFalse(base.contains("example"))
      expectTrue(base.hasPrefix("coverage-credential-"))
    }
  #endif
}
