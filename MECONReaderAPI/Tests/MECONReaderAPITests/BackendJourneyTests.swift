import Foundation
@testable import MECONReaderAPI
import Testing
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif
#if canImport(Security)
  import Security
#endif

/// Journey against a running Reader API Backend: the public facade on its synthetic
/// `two-fleets` world, with logins approved at once (`ci/backend-journey`), or a hosted
/// test endpoint serving the same world. The journeys change the world (a conversation
/// marked read, a send), so each run needs a fresh one. Runs only when
/// `MECON_READER_JOURNEY_URL` names the API root, for example
/// `https://127.0.0.1:8787/api/reader/v1`.
///
/// Sign-in ends in the typed confirmation code (draft 19). The facade approves the link
/// itself; the code is what a user would read from the link's page. `ci/backend-journey`
/// relays it as a file, `$MECON_READER_JOURNEY_CODES/<address>`, which the journeys read
/// and type in. Without that directory (a hosted endpoint) a journey that has to sign in
/// is skipped, unless the Backend still signs in on the poll (draft 17).
///
/// The session cookie is `Secure`, and Foundation does not store a `Secure` cookie from
/// plain http, even on loopback. So the facade serves TLS with a throwaway certificate, and
/// `MECON_READER_JOURNEY_CA` names that certificate (PEM). The tests trust it and nothing
/// else; the transport, cookie jar and client are the app's own.
enum JourneyBackend {
  static var baseURL: URL? {
    ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_URL"].flatMap(URL.init(string:))
  }

  /// Where the relay leaves each address's newest confirmation code, if the run has one.
  static var codesDirectory: URL? {
    ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_CODES"].map { URL(fileURLWithPath: $0, isDirectory: true) }
  }

  /// The code the relay holds for `email`, waiting up to `timeout` seconds for it. Never
  /// printed or recorded.
  static func code(for email: String, timeout: Double = 10) async -> String? {
    guard let file = codesDirectory?.appendingPathComponent(email) else { return nil }
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
      if let text = try? String(contentsOf: file, encoding: .utf8) {
        let code = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !code.isEmpty { return code }
      }
      try? await Task.sleep(for: .milliseconds(100))
    } while Date() < deadline
    return nil
  }

  /// Forgets a code left from an earlier sign-in of the same address.
  static func discardCode(for email: String) {
    if let file = codesDirectory?.appendingPathComponent(email) { try? FileManager.default.removeItem(at: file) }
  }

  #if canImport(Security)
    static var anchor: SecCertificate? {
      guard let path = ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_CA"],
            let pem = try? String(contentsOfFile: path, encoding: .utf8)
      else { return nil }
      let base64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
      return Data(base64Encoded: base64).flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
    }

    /// The app's transport over a session that trusts only the journey certificate.
    static func client(baseURL: URL, cookies: any SessionCookieStore) -> ReaderAPIClient {
      let session = anchor.map {
        URLSession(configuration: URLSessionTransport.makeConfiguration(), delegate: PinnedTrust(anchor: $0), delegateQueue: nil)
      }
      return ReaderAPIClient(
        baseURL: baseURL, transport: URLSessionTransport(cookieStore: cookies, session: session),
        allowInsecureLoopback: true
      )
    }
  #else
    /// The CA bundle that Linux Foundation trusts, when `ci/backend-journey/run.sh` has added the journey certificate to it.
    static var trustStore: String? {
      ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_TRUST_STORE"]
    }

    /// The journey certificate (PEM) when that bundle holds it, nil otherwise: there is no trust delegate on this platform.
    static var anchor: String? {
      guard let path = ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_CA"], let trustStore,
            let pem = try? String(contentsOfFile: path, encoding: .utf8), pem.contains("-----BEGIN CERTIFICATE-----"),
            let bundle = try? String(contentsOfFile: trustStore, encoding: .utf8), bundle.contains(pem)
      else { return nil }
      return pem
    }

    /// Runs `body` while that bundle does not hold the journey certificate. A new session reads the bundle when it connects.
    static func withoutTheCertificate(_ body: () async throws -> Void) async throws {
      let store = try #require(trustStore)
      let pem = try #require(anchor)
      let bundle = try String(contentsOfFile: store, encoding: .utf8)
      try Data(bundle.replacingOccurrences(of: pem, with: "").utf8).write(to: URL(fileURLWithPath: store))
      let result: Result<Void, Error>
      do { result = try await .success(body()) } catch { result = .failure(error) }
      try Data(bundle.utf8).write(to: URL(fileURLWithPath: store))
      try result.get()
    }

    /// The app's transport as it is.
    static func client(baseURL: URL, cookies: any SessionCookieStore) -> ReaderAPIClient {
      ReaderAPIClient(baseURL: baseURL, transport: URLSessionTransport(cookieStore: cookies), allowInsecureLoopback: true)
    }
  #endif
}

#if canImport(Security)
  /// Accepts a server whose chain ends in the one given certificate.
  final class PinnedTrust: NSObject, URLSessionDelegate, Sendable {
    let anchor: SecCertificate
    init(anchor: SecCertificate) {
      self.anchor = anchor
    }

    func urlSession(
      _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
      guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            let trust = challenge.protectionSpace.serverTrust
      else { return (.performDefaultHandling, nil) }
      SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
      SecTrustSetAnchorCertificatesOnly(trust, true)
      guard SecTrustEvaluateWithError(trust, nil) else { return (.cancelAuthenticationChallenge, nil) }
      return (.useCredential, URLCredential(trust: trust))
    }
  }
#endif

@Suite(
  .enabled(if: JourneyBackend.baseURL != nil, "set MECON_READER_JOURNEY_URL to run against a Backend"),
  .serialized,
  .timeLimit(.minutes(2))
)
struct BackendJourneyTests {
  /// The world's mail domain: `example.test` in the cases' world the CI facade serves;
  /// a hosted test endpoint may use another (`MECON_READER_JOURNEY_DOMAIN`).
  static let domain = ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_DOMAIN"] ?? "example.test"
  /// Text only Alice may read in the synthetic world (`MECON_READER_JOURNEY_ALICE_TEXT`).
  static let aliceOnly = ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_ALICE_TEXT"] ?? "hello alice (synthetic)"
  static let alice = "alice@\(domain)"
  static let carol = "carol@\(domain)"
  /// North, like Alice; her Companion carries north's channels but none of her identities.
  static let dora = "dora@\(domain)"

  private func signedIn(_ email: String) async throws -> (ReaderAccount, ReaderAPIClient, Session) {
    let url = try unwrap(JourneyBackend.baseURL)
    if ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_CA"] != nil {
      _ = try #require(JourneyBackend.anchor, "MECON_READER_JOURNEY_CA is set but is not a readable PEM certificate")
    }
    let cookies = InMemorySessionCookieStore()
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(), cookieStores: { _ in cookies }, allowInsecureLoopback: true,
      makeClient: JourneyBackend.client
    )
    try await account.configure(baseURL: url)
    JourneyBackend.discardCode(for: email)
    try await account.signIn(email: email)
    var state = await account.state
    if case .awaitingCode = state {
      guard JourneyBackend.codesDirectory != nil else {
        try cancelTest("sign-in needs a confirmation code and MECON_READER_JOURNEY_CODES names no directory of them")
      }
      let code = try #require(await JourneyBackend.code(for: email), "no confirmation code arrived for \(email)")
      try await account.confirm(code: code)
      state = await account.state
    }
    guard case let .signedIn(session) = state else {
      throw ReaderAPIError.unsupportedOperation("sign-in as \(email) ended in \(state)")
    }
    let maybeClient = await account.client
    let client = try unwrap(maybeClient)
    return (account, client, session)
  }

  private static func texts(_ snapshot: ReadSnapshot) -> [String] {
    snapshot.messages.values.flatMap { $0.map(\.content.text) }
  }

  @Test func `two users of different fleets each read only their own history`() async throws {
    let (alice, aliceClient, aliceSession) = try await signedIn(Self.alice)
    let (carol, carolClient, carolSession) = try await signedIn(Self.carol)
    #expect(aliceSession.user.id != carolSession.user.id)

    let a = try await ReadModelTests.load(ReadModelLoader(client: aliceClient))
    let c = try await ReadModelTests.load(ReadModelLoader(client: carolClient))
    #expect(a.scope != c.scope)
    #expect(!a.conversations.isEmpty)
    #expect(Self.texts(a).contains(Self.aliceOnly))
    #expect(!Self.texts(c).contains(Self.aliceOnly))
    #expect(Set(a.conversations.map(\.id)).isDisjoint(with: c.conversations.map(\.id)))
    #expect(Set(a.identities.map(\.id)).isDisjoint(with: c.identities.map(\.id)))
    #expect(Set(a.devices.map(\.id)).isDisjoint(with: c.devices.map(\.id)))
    #expect(a.primaryIdentity != nil)

    await alice.signOut()
    await carol.signOut()
    let aliceState = await alice.state
    #expect(aliceState == .signedOut)
    await #expect(throws: ReaderAPIError.self) { _ = try await aliceClient.session() }
  }

  /// Sends as Carol (south), so the history the other journeys read as Alice is untouched.
  @Test func `a send is accepted once, repeats idempotently and conflicts on another body`() async throws {
    let (account, client, _) = try await signedIn(Self.carol)
    let capabilities = try await client.capabilities()
    #expect(capabilities.isAvailable(.send))
    let identity = try #require(try await client.identities().items.first { $0.canSend })
    let erin = try #require(try await client.contacts().items.first { $0.displayName.hasPrefix("Erin") })
    let target = Target(kind: .contact, id: erin.id)
    let attemptID = "att_journey_\(UUID().uuidString)"
    let send = SendRequest(clientDraftID: "drf_journey_1", clientAttemptID: attemptID,
                           identityID: identity.id, target: target, text: "journey send (synthetic)")

    let first = try await client.createSendAttempt(send)
    #expect(first.clientAttemptID == attemptID)
    #expect(first.identityID == identity.id)
    let repeated = try await client.createSendAttempt(send)
    #expect(repeated.id == first.id, "the same request is the same attempt")
    let read = try await client.sendAttempt(id: first.id)
    #expect(read.id == first.id)
    #expect(read.status != .failed, "sent through a Companion that holds the contact: \(read.status)")

    var other = send
    other.text = "another body (synthetic)"
    do {
      _ = try await client.createSendAttempt(other)
      Issue.record("the same key with another body must conflict")
    } catch let error as ReaderAPIError {
      guard case .conflict = error else { Issue.record("expected 409, got \(error)"); return }
      #expect(error.isDefiniteSendRefusal)
    }

    if !capabilities.isAvailable(.sendExtensions) {
      await #expect(throws: ReaderAPIError.self) { _ = try await client.sendOptions(identityID: identity.id, target: target) }
      var scoped = send
      scoped.clientAttemptID = "att_journey_scoped_\(UUID().uuidString)"
      scoped.scopeID = "scp_any"
      do {
        _ = try await client.createSendAttempt(scoped)
        Issue.record("a scope without send_extensions must be refused locally")
      } catch ReaderAPIError.unsupportedOperation {}
    }
    await account.signOut()
  }

  @Test func `the event stream follows a change and the account ends on sign-out`() async throws {
    let (account, client, session) = try await signedIn(Self.alice)
    let scope = AccountScope(host: client.host, userID: session.user.id)
    let cache = ReadModelCache()
    let sync = AccountSync(client: client, scope: scope, cache: cache)
    let runner = Task { await sync.run() }
    defer { runner.cancel() }

    var updates = sync.updates.makeAsyncIterator()
    var live = false
    var first: ReadSnapshot?
    while !live, let update = await updates.next() {
      switch update {
      case let .snapshot(s): first = s
      case .status(.live): live = true
      case let .status(.ended(reason)): Issue.record("sync ended: \(reason)"); return
      case .status: break
      }
    }
    let snapshot = try unwrap(first)
    let unread = try #require(
      snapshot.conversations.first { $0.unreadCount > 0 }, "no unread conversation: start a fresh facade, this test marks one read"
    )
    let loaded = await sync.loadHistory(of: unread.id)
    #expect(loaded)
    let held = await sync.snapshot
    let newest = try unwrap(held?.history(of: unread.id).first)

    // Marking it read is a change the Backend announces on the stream.
    try await client.markConversationRead(conversationID: unread.id, upTo: newest.messageID)
    var refreshed: ReadSnapshot?
    while refreshed == nil, let update = await updates.next() {
      if case let .snapshot(s) = update, s.conversations.first(where: { $0.id == unread.id })?.unreadCount == 0 { refreshed = s }
      if case let .status(.ended(reason)) = update { Issue.record("sync ended: \(reason)"); return }
    }
    #expect(refreshed != nil)

    // Sign-out ends the session; the stream stops and the account's data is discarded.
    await account.signOut()
    var ended: SyncEnd?
    while ended == nil, let update = await updates.next() {
      if case let .status(.ended(reason)) = update { ended = reason }
    }
    #expect(ended == .revoked || ended == .signedOut)
    let stored = await cache.snapshot(for: scope)
    #expect(stored == nil)
  }

  // MARK: Coverage sources

  /// The credential of a source as a list shows it, by id.
  private static func listed(_ client: ReaderAPIClient, source id: String) async throws -> CoverageSource {
    try #require(try await client.coverageSources().items.first { $0.sourceID == id }, "source \(id) is not listed")
  }

  @Test func `a coverage source is issued, adopted, replayed, consented, rotated and revoked through the typed client`() async throws {
    let (account, client, session) = try await signedIn(Self.carol)
    let capabilities = try await client.capabilities()
    guard capabilities.isAvailable(.coverageSources) else {
      try cancelTest("the endpoint does not offer coverage_sources")
    }
    let scope = OfflineCacheScope.host(client.host, userID: session.user.id)
    let provider = StoredCoverageCredentialProvider(store: InMemoryCoverageCredentialStore(scope: scope))
    let key = Self.key("coverage")

    // 201 with the value; adopted before anything else.
    let created = try await client.createCoverageSource(label: "journey (synthetic)", idempotencyKey: key)
    guard case let .issued(issued) = created else { Issue.record("expected 201 with a credential, got \(created)"); return }
    try provider.adopt(issued)
    let sourceID = issued.sourceID
    let firstCredentialID = issued.credential.id
    #expect(try provider.current()?.sourceID == sourceID)
    #expect(try provider.current()?.credentialID == firstCredentialID)

    // 200 without a value on the same key; the held credential stays.
    let replay = try await client.createCoverageSource(label: "journey (synthetic)", idempotencyKey: key)
    guard case let .replayed(ref) = replay else { Issue.record("expected 200 on a replay, got \(replay)"); return }
    #expect(ref.sourceID == sourceID)
    #expect(ref.credential.id == firstCredentialID)
    #expect(ref.credential.state == .active)
    #expect(try provider.current()?.credentialID == firstCredentialID)

    // Consent: 201 first, 200 when repeated.
    let consent = try await client.recordCoverageConsent(sourceID: sourceID, noticeVersion: "journey-notice-1")
    guard case let .recorded(recorded) = consent else { Issue.record("expected 201 for consent, got \(consent)"); return }
    #expect(recorded.sourceID == sourceID)
    #expect(recorded.scope == CoverageConsent.requiredScope)
    #expect(!recorded.isWithdrawn)
    let again = try await client.recordCoverageConsent(sourceID: sourceID, noticeVersion: "journey-notice-1")
    guard case .alreadyGranted = again else { Issue.record("expected 200 for repeated consent, got \(again)"); return }

    // The list shows the source, its active credential and its consent, and no value (the
    // list model has no field for one).
    let listed = try await Self.listed(client, source: sourceID)
    #expect(listed.state == .active)
    #expect(listed.activeCredential?.id == firstCredentialID)
    #expect(listed.consent?.noticeVersion == "journey-notice-1")
    let read = try await client.coverageSource(id: sourceID)
    #expect(read.sourceID == sourceID)

    // Rotation keeps the source, issues another credential and revokes the previous one.
    let rotated = try await client.rotateCoverageCredential(sourceID: sourceID, idempotencyKey: Self.key("coverage_rotate"))
    guard case let .issued(next) = rotated else { Issue.record("expected 201 for a rotation, got \(rotated)"); return }
    try provider.adopt(next)
    #expect(next.sourceID == sourceID)
    #expect(next.credential.id != firstCredentialID)
    #expect(next.credential.value.reveal() != issued.credential.value.reveal())
    #expect(try provider.current()?.credentialID == next.credential.id)
    let afterRotation = try await Self.listed(client, source: sourceID)
    #expect(afterRotation.activeCredential?.id == next.credential.id)
    #expect(afterRotation.credentials.first { $0.id == firstCredentialID }?.state == .revoked, "the previous credential is revoked")

    // Revoking the current one: 200, the credential reads revoked and the source has none active.
    let revoked = try await client.revokeCoverageCredential(sourceID: sourceID, credentialID: next.credential.id)
    #expect(revoked.id == next.credential.id)
    #expect(revoked.state == .revoked)
    let afterRevoke = try await Self.listed(client, source: sourceID)
    #expect(afterRevoke.activeCredential == nil)
    #expect(afterRevoke.credentials.allSatisfy { $0.state == .revoked })

    // A source that is not the caller's reads as not found, whoever it belongs to.
    let foreign = "src_0123456789abcdef"
    do {
      _ = try await client.coverageSource(id: foreign)
      Issue.record("an unknown or foreign source must be 404")
    } catch let error as ReaderAPIError {
      guard case .notFound = error else { Issue.record("expected 404, got \(error)"); return }
    }
    do {
      _ = try await client.recordCoverageConsent(sourceID: foreign, noticeVersion: "journey-notice-1")
      Issue.record("consent for a foreign source must be 404")
    } catch let error as ReaderAPIError {
      guard case .notFound = error else { Issue.record("expected 404, got \(error)"); return }
    }

    // Leave the source retired, so a rerun on the same endpoint finds nothing active.
    _ = try await client.withdrawCoverageConsent(sourceID: sourceID, withDeletion: true)
    await account.signOut()
  }

  @Test func `sign-out revokes the held coverage credential and forgets it`() async throws {
    let (account, client, session) = try await signedIn(Self.alice)
    guard try await client.capabilities().isAvailable(.coverageSources) else {
      try cancelTest("the endpoint does not offer coverage_sources")
    }
    let scope = OfflineCacheScope.host(client.host, userID: session.user.id)
    let provider = StoredCoverageCredentialProvider(store: InMemoryCoverageCredentialStore(scope: scope))
    let created = try await client.createCoverageSource(label: nil, idempotencyKey: Self.key("coverage_signout"))
    guard case let .issued(issued) = created else { Issue.record("expected 201 with a credential, got \(created)"); return }
    try provider.adopt(issued)

    let outcome = try await provider.revokeAndForget(using: client)
    #expect(outcome == .revokedAndForgotten)
    #expect(try provider.current() == nil)
    #expect(try await provider.revokeAndForget(using: client) == .nothingHeld)
    let source = try await Self.listed(client, source: issued.sourceID)
    #expect(source.activeCredential == nil, "the credential is revoked on the Backend, not only forgotten here")
    #expect(source.credentials.first { $0.id == issued.credential.id }?.state == .revoked)

    _ = try? await client.withdrawCoverageConsent(sourceID: issued.sourceID, withDeletion: true)
    await account.signOut()
  }

  // MARK: Contact and channel writes

  // The app test world serves the contract's contact and channel writes. Each journey puts
  // back what it changed (it leaves what it joined, removes what it added and clears what
  // it set), so a rerun on the same endpoint starts from the same world.

  private static func key(_ name: String) -> String {
    "idem_journey_\(name)_\(UUID().uuidString)"
  }

  /// Reads the device write again until the Backend says it is applied or failed.
  private static func followed(_ write: DeviceWrite, on client: ReaderAPIClient) async throws -> DeviceWrite {
    var current = write
    var reads = 0
    while !current.status.isFinal, reads < 100 {
      reads += 1
      try await Task.sleep(for: .milliseconds(100))
      current = try await client.getDeviceWrite(id: write.id)
      #expect(current.id == write.id)
    }
    #expect(current.status.isFinal, "device write \(write.id) still \(current.status)")
    return current
  }

  /// The code of the contract's error body a refusal carries.
  private static func code(_ error: ReaderAPIError) -> String? {
    switch error {
    case let .forbidden(body), let .notFound(body), let .conflict(body), let .invalidRequest(body): body?.code
    default: nil
    }
  }

  private func sendingIdentity(_ client: ReaderAPIClient) async throws -> Identity {
    try #require(try await client.identities().items.first { $0.canSend && $0.deviceID != nil })
  }

  @Test func `contact and channel writes are advertised with the channel catalogue`() async throws {
    let (account, client, _) = try await signedIn(Self.alice)
    let capabilities = try await client.capabilities(refresh: true)
    #expect(capabilities.isAvailable(.contactChannelWrites))

    // North's catalogue: the public channel and Ops, which Alice's Companion carries, and
    // Social, which no Companion carries yet. No entry carries a key.
    let catalogue = try await client.listChannelCatalogue().items
    let names = catalogue.map(\.name)
    #expect(names.contains { $0.hasPrefix("Public") }, "catalogue: \(names)")
    #expect(names.contains { $0.hasPrefix("Ops") }, "catalogue: \(names)")
    let social = try #require(catalogue.first { $0.name.hasPrefix("Social") }, "catalogue: \(names)")
    #expect(social.visibility == .private)
    #expect(!names.contains { $0.hasPrefix("Club") }, "south's catalogue-only channel is not north's")
    #expect(catalogue.first { $0.name.hasPrefix("Ops") }?.joined == true)
    await account.signOut()
  }

  @Test func `joining a catalogue channel is a device write that is followed to applied and then left`() async throws {
    let (account, client, _) = try await signedIn(Self.alice)
    let identity = try await sendingIdentity(client)
    var social = try #require(try await client.listChannelCatalogue().items.first { $0.name.hasPrefix("Social") })
    if social.joined {
      // A run that stopped half way left Social joined: leave it first.
      let left = try await client.leaveChannel(channelID: social.id, identityID: identity.id, idempotencyKey: Self.key("leave"))
      _ = try await Self.followed(left.deviceWrite, on: client)
      social = try #require(try await client.listChannelCatalogue().items.first { $0.id == social.id })
      #expect(!social.joined)
    }
    #expect(try await !client.channels().items.contains { $0.id == social.id })

    let joinKey = Self.key("join")
    let join = try await client.addChannel(identityID: identity.id, source: .catalogue(channelID: social.id), idempotencyKey: joinKey)
    #expect(join.deviceWrite.kind == .channelAdd)
    #expect(join.deviceWrite.target == Target(kind: .channel, id: social.id))
    #expect(join.channel?.id == social.id)
    let joined = try await Self.followed(join.deviceWrite, on: client)
    #expect(joined.status == .applied, "detail: \(joined.detail ?? "none")")
    #expect(joined.slot != nil, "an applied channel write names its slot")

    // The same key is the same write; another key for the same channel is already_member.
    let repeated = try await client.addChannel(identityID: identity.id, source: .catalogue(channelID: social.id), idempotencyKey: joinKey)
    #expect(repeated.deviceWrite.id == join.deviceWrite.id)
    do {
      _ = try await client.addChannel(identityID: identity.id, source: .catalogue(channelID: social.id), idempotencyKey: Self.key("join2"))
      Issue.record("joining a channel the Companion carries must be refused")
    } catch let error as ReaderAPIError {
      #expect(Self.code(error) == "already_member", "got \(error)")
    }
    #expect(try await client.channels().items.contains { $0.id == social.id })
    #expect(try await client.listChannelCatalogue().items.first { $0.id == social.id }?.joined == true)

    // Leaving puts the world back.
    let leave = try await client.leaveChannel(channelID: social.id, identityID: identity.id, idempotencyKey: Self.key("leave"))
    #expect(leave.deviceWrite.kind == .channelLeave)
    let left = try await Self.followed(leave.deviceWrite, on: client)
    #expect(left.status == .applied, "detail: \(left.detail ?? "none")")
    #expect(try await !client.channels().items.contains { $0.id == social.id })
    #expect(try await client.listChannelCatalogue().items.first { $0.id == social.id }?.joined == false)
    await account.signOut()
  }

  @Test func `a contact the fleet has heard is added to the Companion and removed again`() async throws {
    let (account, client, _) = try await signedIn(Self.alice)
    let identity = try await sendingIdentity(client)
    // Fay is heard by the north fleet and held by no Companion of Alice's.
    let fay = try #require(try await client.contacts().items.first { $0.displayName.hasPrefix("Fay") }, "Alice's contacts list Fay")

    let addKey = Self.key("add")
    var added: ContactWrite
    do {
      added = try await client.addContact(identityID: identity.id, source: .contact(id: fay.id), idempotencyKey: addKey)
    } catch let error as ReaderAPIError where Self.code(error) == "already_held" {
      // A run that stopped half way left Fay held: remove her first, then add again.
      let removed = try await client.removeContact(contactID: fay.id, identityID: identity.id, idempotencyKey: Self.key("remove"))
      _ = try await Self.followed(removed.deviceWrite, on: client)
      added = try await client.addContact(identityID: identity.id, source: .contact(id: fay.id), idempotencyKey: addKey)
    }
    #expect(added.deviceWrite.kind == .contactAdd)
    #expect(added.deviceWrite.target == Target(kind: .contact, id: fay.id))
    #expect(added.contact?.id == fay.id)
    let applied = try await Self.followed(added.deviceWrite, on: client)
    #expect(applied.status == .applied, "detail: \(applied.detail ?? "none")")

    let repeated = try await client.addContact(identityID: identity.id, source: .contact(id: fay.id), idempotencyKey: addKey)
    #expect(repeated.deviceWrite.id == added.deviceWrite.id, "the same key is the same write")
    do {
      _ = try await client.addContact(identityID: identity.id, source: .contact(id: fay.id), idempotencyKey: Self.key("add2"))
      Issue.record("adding a contact the Companion holds must be refused")
    } catch let error as ReaderAPIError {
      #expect(Self.code(error) == "already_held", "got \(error)")
    }

    let remove = try await client.removeContact(contactID: fay.id, identityID: identity.id, idempotencyKey: Self.key("remove"))
    #expect(remove.deviceWrite.kind == .contactRemove)
    let removed = try await Self.followed(remove.deviceWrite, on: client)
    #expect(removed.status == .applied, "detail: \(removed.detail ?? "none")")
    do {
      _ = try await client.removeContact(contactID: fay.id, identityID: identity.id, idempotencyKey: Self.key("remove2"))
      Issue.record("removing a contact the Companion no longer holds must be refused")
    } catch let error as ReaderAPIError {
      #expect(Self.code(error) == "not_held", "got \(error)")
    }
    await account.signOut()
  }

  @Test func `a contact's label and favourite are set, guarded by revision and cleared`() async throws {
    let (account, client, _) = try await signedIn(Self.alice)
    let bob = try #require(try await client.contacts().items.first { $0.displayName.hasPrefix("Bob") })
    let label = "journey label (synthetic)"

    let set = try await client.updateContact(contactID: bob.id, ContactUpdate(label: .set(label), favourite: true))
    #expect(set.label == label)
    #expect(set.favourite == true)
    let revision = try #require(set.revision)
    let listed = try #require(try await client.contacts().items.first { $0.id == bob.id })
    #expect(listed.label == label)
    #expect(listed.favourite == true)

    // A write against an older revision changes nothing.
    do {
      _ = try await client.updateContact(contactID: bob.id, ContactUpdate(favourite: false, expectedRevision: revision - 1))
      Issue.record("a stale expected_revision must be refused")
    } catch let error as ReaderAPIError {
      #expect(Self.code(error) == "revision_conflict", "got \(error)")
    }
    #expect(try await client.contacts().items.first { $0.id == bob.id }?.favourite == true)

    let cleared = try await client.updateContact(contactID: bob.id, ContactUpdate(label: .clear, favourite: false, expectedRevision: revision))
    #expect(cleared.label == nil)
    #expect(cleared.favourite == false)
    #expect(cleared.revision == revision + 1)
    await account.signOut()
  }

  /// Alice shares Ops; Carol, in the other fleet, joins it by the invite alone and leaves
  /// again. Alice's own Companion is untouched.
  @Test func `a channel invite is redeemed once by another user and the channel is left again`() async throws {
    let (alice, aliceClient, _) = try await signedIn(Self.alice)
    let ops = try #require(try await aliceClient.channels().items.first { $0.name.hasPrefix("Ops") && $0.canShare == true })
    let invite = try await aliceClient.createChannelInvite(channelID: ops.id, ChannelInviteRequest(expiresInSeconds: 600, maxUses: 1))
    #expect(invite.channelID == ops.id)
    #expect(invite.maxUses == 1)
    #expect(invite.invite.hasPrefix("mecon-channel:v1?invite="))
    // Public is on every Companion and shared by no one.
    if let pub = try await aliceClient.channels().items.first(where: { $0.visibility == .public }) {
      do {
        _ = try await aliceClient.createChannelInvite(channelID: pub.id)
        Issue.record("a channel the caller may not share must be refused")
      } catch let error as ReaderAPIError {
        #expect(Self.code(error) == "channel_not_shareable", "got \(error)")
      }
    }
    await alice.signOut()

    let (carol, carolClient, _) = try await signedIn(Self.carol)
    let identity = try await sendingIdentity(carolClient)
    let join = try await carolClient.addChannel(identityID: identity.id, source: .invite(invite.invite), idempotencyKey: Self.key("invite"))
    #expect(join.deviceWrite.kind == .channelAdd)
    let joined = try await Self.followed(join.deviceWrite, on: carolClient)
    #expect(joined.status == .applied, "detail: \(joined.detail ?? "none")")
    let channelID = join.deviceWrite.target.id
    let carried = try #require(try await carolClient.channels().items.first { $0.id == channelID })
    #expect(carried.canShare != true, "a redeemer is not a sharer")

    // The invite allowed one redemption and is used up.
    do {
      _ = try await carolClient.addChannel(identityID: identity.id, source: .invite(invite.invite), idempotencyKey: Self.key("invite2"))
      Issue.record("a used-up invite must be refused")
    } catch let error as ReaderAPIError {
      guard case .notFound = error else { Issue.record("expected 404, got \(error)"); return }
    }

    let leave = try await carolClient.leaveChannel(channelID: channelID, identityID: identity.id, idempotencyKey: Self.key("leave"))
    let left = try await Self.followed(leave.deviceWrite, on: carolClient)
    #expect(left.status == .applied, "detail: \(left.detail ?? "none")")
    #expect(try await !carolClient.channels().items.contains { $0.id == channelID })
    await carol.signOut()
  }

  /// Dora's Companion carries north's channels but none of her identities: she reads, and
  /// every write names an identity no Companion carries.
  @Test func `a write for an identity no Companion carries is refused`() async throws {
    let (account, client, _) = try await signedIn(Self.dora)
    #expect(try await client.capabilities(refresh: true).isAvailable(.contactChannelWrites))
    let identity = try #require(try await client.identities().items.first)
    #expect(!identity.canSend)
    #expect(try await !client.channels().items.isEmpty, "Dora reads what her Companion carries")

    let social = try #require(try await client.listChannelCatalogue().items.first { $0.name.hasPrefix("Social") })
    do {
      _ = try await client.addChannel(identityID: identity.id, source: .catalogue(channelID: social.id), idempotencyKey: Self.key("dora"))
      Issue.record("a channel write for an identity no Companion carries must be refused")
    } catch let error as ReaderAPIError {
      guard case .forbidden = error else { Issue.record("expected 403, got \(error)"); return }
      #expect(Self.code(error) == "identity_device_absent", "got \(error)")
    }
    let fay = try #require(try await client.contacts().items.first { $0.displayName.hasPrefix("Fay") })
    do {
      _ = try await client.addContact(identityID: identity.id, source: .contact(id: fay.id), idempotencyKey: Self.key("dora"))
      Issue.record("a contact write for an identity no Companion carries must be refused")
    } catch let error as ReaderAPIError {
      guard case .forbidden = error else { Issue.record("expected 403, got \(error)"); return }
      #expect(Self.code(error) == "identity_device_absent", "got \(error)")
    }
    #expect(try await client.listChannelCatalogue().items.first { $0.id == social.id }?.joined == false)
    await account.signOut()
  }
}
