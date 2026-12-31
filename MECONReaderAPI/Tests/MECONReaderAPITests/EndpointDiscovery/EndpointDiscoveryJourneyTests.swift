import Foundation
@testable import MECONReaderAPI
import Testing
#if canImport(CryptoKit)
  import CryptoKit
#else
  import Crypto
#endif
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif
#if canImport(Security)
  import Security
#endif

/// Journey against the app test endpoint of mecon-backend (`mecon_reader_backend.app_test`), which serves endpoint discovery for a
/// synthetic Deployment when its origin is https: the signed catalogue and the identity answer, with real Ed25519 signatures.
/// Runs only when `MECON_READER_JOURNEY_URL` names the endpoint's Reader API root (`ci/backend-journey/run.sh ... -- swift test`
/// sets it, with `MECON_READER_JOURNEY_CA`, the endpoint's throwaway certificate). Everything goes through the app's own code:
/// `URLSessionEndpointTransport`, `CatalogueChecker`, `Ed25519DiscoveryVerifier` and `EndpointDiscoveryClient`. The only test-only
/// part is the trust anchor of the TLS session. On macOS it is the run's certificate and nothing else, never added to any store; on Linux
/// the certificate is in the CA bundle of the job's container for the length of the run.
///
/// The Deployment's keys come from the public label rule of the contract (seed = SHA-256 of `mecon-test-seed:<label>`), so the test
/// derives the Deployment id itself instead of reading it from the endpoint it is checking.
enum DiscoveryJourney {
  static var origin: String? {
    guard let url = JourneyBackend.baseURL, url.scheme == "https", let host = url.host else { return nil }
    return "https://\(host)" + (url.port.map { ":\($0)" } ?? "")
  }

  static var endpointHost: String {
    JourneyBackend.baseURL?.host ?? ""
  }

  /// The raw public key text of a label's Ed25519 key, by the contract's seed rule.
  static func publicKey(label: String) throws -> String {
    let seed = Data(PlatformSHA256.hash(data: Array("mecon-test-seed:\(label)".utf8)))
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    return DiscoveryEncoding.base64URLEncode(Array(key.publicKey.rawRepresentation))
  }

  static func deploymentId() throws -> String {
    try #require(Ed25519DiscoveryVerifier().deploymentID(genesisKey: publicKey(label: "app-test-genesis")))
  }

  /// The production transport, over a URLSession that trusts the run's certificate only. Redirects stay refused as in production.
  static func transport() throws -> URLSessionEndpointTransport {
    let anchor = try #require(JourneyBackend.anchor, "MECON_READER_JOURNEY_CA must name the endpoint's PEM certificate")
    #if canImport(Security)
      return URLSessionEndpointTransport(timeout: 10, pinsFor: { _ in [] }) { production in
        URLSession(
          configuration: URLSessionEndpointTransport.makeConfiguration(),
          delegate: AnchoredDelegate(anchor: anchor, production: production), delegateQueue: nil
        )
      }
    #else
      _ = anchor // the CA bundle holds it, so this is the production session itself
      return URLSessionEndpointTransport(timeout: 10)
    #endif
  }

  static func now() -> Int {
    Int(Date().timeIntervalSince1970)
  }
}

#if canImport(Security)
  /// The production delegate (it refuses every redirect) with the system trust replaced by one anchor for the server-trust challenge.
  final class AnchoredDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let anchor: SecCertificate
    let production: EndpointSessionDelegate
    init(anchor: SecCertificate, production: EndpointSessionDelegate) {
      self.anchor = anchor
      self.production = production
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      production.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(
      _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
      completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
      guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = challenge.protectionSpace.serverTrust else {
        completionHandler(.performDefaultHandling, nil)
        return
      }
      SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
      SecTrustSetAnchorCertificatesOnly(trust, true)
      if SecTrustEvaluateWithError(trust, nil) { completionHandler(.useCredential, URLCredential(trust: trust)) } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
  }
#endif

/// The production transport, except that the nonce of every identity probe is altered on its way out: the endpoint then signs a
/// nonce the client never sent, which is what a replayed or relayed answer looks like.
struct NonceTamperingTransport: EndpointTransport {
  let inner: any EndpointTransport

  func identity(from endpoint: EndpointRef, nonce: String) async -> EndpointReply<IdentityResponse> {
    await inner.identity(from: endpoint, nonce: nonce + "x")
  }

  func catalogue(from endpoint: EndpointRef, entitlement: CatalogueEntitlement) async -> EndpointReply<EndpointCatalogue> {
    await inner.catalogue(from: endpoint, entitlement: entitlement)
  }

  func checkSession(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
    await inner.checkSession(at: endpoint, sessionId: sessionId)
  }

  func requestGrant(at endpoint: EndpointRef, sessionId: String, audienceInstance: String) async -> EndpointReply<GrantDocument> {
    await inner.requestGrant(at: endpoint, sessionId: sessionId, audienceInstance: audienceInstance)
  }

  func exchange(at endpoint: EndpointRef, grant: GrantDocument) async -> EndpointReply<ExchangedSession> {
    await inner.exchange(at: endpoint, grant: grant)
  }

  func signOut(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
    await inner.signOut(at: endpoint, sessionId: sessionId)
  }

  func send(to endpoint: EndpointRef, request: DiscoverySendRequest) async -> DiscoverySendReply {
    await inner.send(to: endpoint, request: request)
  }

  func events(at endpoint: EndpointRef, sessionId: String, cursor: String?) async -> EndpointReply<EventPage> {
    await inner.events(at: endpoint, sessionId: sessionId, cursor: cursor)
  }

  func connectionRefused(at endpoint: EndpointRef) async -> Bool {
    await inner.connectionRefused(at: endpoint)
  }
}

@Suite(
  .enabled(if: DiscoveryJourney.origin != nil, "set MECON_READER_JOURNEY_URL (https) to run against the app test endpoint"),
  .serialized,
  .timeLimit(.minutes(2))
)
struct EndpointDiscoveryJourneyTests {
  private let verifier = Ed25519DiscoveryVerifier()

  private func bootstrap() throws -> EndpointRef {
    try EndpointRef(id: "bootstrap", origin: #require(DiscoveryJourney.origin))
  }

  private func fetchPublicCatalogue() async throws -> EndpointCatalogue {
    let transport = try DiscoveryJourney.transport()
    let reply = try await transport.catalogue(from: bootstrap(), entitlement: .none)
    expectEqual(reply.status, 200, "catalogue: \(reply.reason)")
    return try #require(reply.body)
  }

  @Test func `the public catalogue verifies for real: Deployment id, genesis key, chain and Ed25519 signature`() async throws {
    let doc = try await fetchPublicCatalogue()
    let deploymentId = try DiscoveryJourney.deploymentId()
    expectEqual(doc.form, "public")
    expectEqual(doc.deploymentId, deploymentId)
    try expectEqual(doc.genesisKey, DiscoveryJourney.publicKey(label: "app-test-genesis"))
    try expectEqual(doc.rootKey, DiscoveryJourney.publicKey(label: "app-test-root"))
    expectEqual(doc.signature.count, 86)
    expectEqual(doc.endpoints.count, 1)
    expectEqual(doc.endpoints.first?.origin, DiscoveryJourney.origin)
    expectEqual(doc.endpoints.first?.kind, "cloud")
    try expectEqual(doc.endpoints.first?.instanceKey, DiscoveryJourney.publicKey(label: "app-test-instance"))
    // Genesis to root: one signed link, then the catalogue signed by the root.
    expectEqual(doc.rootChain.count, 1)
    let checker = CatalogueChecker(verifier: verifier)
    expectNil(checker.refusal(doc, trust: .invitation(deploymentId: deploymentId), now: DiscoveryJourney.now()))
    // The same document checked against another Deployment, and with one signature character changed, is refused.
    expectEqual(checker.refusal(doc, trust: .invitation(deploymentId: "dep_" + String(repeating: "0", count: 32)), now: DiscoveryJourney.now()), .deploymentMismatch)
    guard case var .object(o) = doc.json, let sig = o["signature"]?.stringValue else { return failTest("no signature") }
    o["signature"] = .string((sig.first == "A" ? "B" : "A") + sig.dropFirst())
    let tampered = try EndpointCatalogue(json: .object(o))
    expectEqual(checker.refusal(tampered, trust: .invitation(deploymentId: deploymentId), now: DiscoveryJourney.now()), .badSignature)
  }

  @Test func `an identity probe with a fresh nonce is answered and verified: Deployment, instance, host, nonce and signature`() async throws {
    let doc = try await fetchPublicCatalogue()
    let endpoint = try #require(doc.endpoints.first)
    let ref = EndpointRef(id: endpoint.id, origin: endpoint.origin)
    let transport = try DiscoveryJourney.transport()
    let nonce = "journey-" + UUID().uuidString.lowercased()
    let reply = await transport.identity(from: ref, nonce: nonce)
    expectEqual(reply.status, 200, "identity: \(reply.reason)")
    let answer = try #require(reply.body?.answer)
    try expectEqual(answer.deploymentId, DiscoveryJourney.deploymentId())
    expectEqual(answer.instanceId, endpoint.instanceId)
    expectEqual(answer.host, DiscoveryJourney.endpointHost.lowercased())
    expectEqual(answer.nonce, nonce)
    expectEqual(answer.signature.count, 86)
    expectTrue(verifier.verify(signature: answer.signature, publicKey: endpoint.instanceKey, message: answer.signedPayload), "the answer verifies under the catalogue's instance key")
    // The signature is for this answer: another nonce in the same document, or another key, does not verify.
    guard case var .object(o) = answer.json else { return failTest("not an object") }
    o["nonce"] = .string(nonce + "x")
    let replayed = try IdentityAnswer(json: .object(o))
    expectFalse(verifier.verify(signature: answer.signature, publicKey: endpoint.instanceKey, message: replayed.signedPayload))
    expectFalse(verifier.verify(signature: answer.signature, publicKey: doc.rootKey, message: answer.signedPayload))
    // Two probes with two nonces give two answers, each bound to its own.
    let second = await transport.identity(from: ref, nonce: nonce + "-2")
    expectEqual(second.body?.answer.nonce, nonce + "-2")
    expectFalse(second.body?.answer.signature == answer.signature)
  }

  @Test func `the discovery client enrols from the public catalogue and finds the endpoint up`() async throws {
    let client = try EndpointDiscoveryClient(
      kind: .native, user: "journey", transport: DiscoveryJourney.transport(), verifier: verifier, now: DiscoveryJourney.now()
    )
    let invitation = try Invitation(deploymentId: DiscoveryJourney.deploymentId(), bootstrap: bootstrap())
    let enrolled = await client.enrol(invitation)
    expectTrue(enrolled.accepted, "enrolment: \(enrolled.reason ?? "")")
    await client.tick(now: DiscoveryJourney.now())
    let snapshot = client.snapshot()
    expectEqual(snapshot.catalogue.state, .valid)
    expectEqual(snapshot.catalogue.endpoints.count, 1)
    let id = try #require(snapshot.catalogue.endpoints.first)
    expectEqual(snapshot.status[id], .up)
    expectTrue(snapshot.refused.isEmpty, "nothing refused: \(snapshot.refused)")
  }

  @Test func `a tampered nonce is refused and the endpoint is sent nothing`() async throws {
    let client = try EndpointDiscoveryClient(
      kind: .native, user: "journey", transport: NonceTamperingTransport(inner: DiscoveryJourney.transport()), verifier: verifier,
      now: DiscoveryJourney.now()
    )
    let invitation = try Invitation(deploymentId: DiscoveryJourney.deploymentId(), bootstrap: bootstrap())
    let enrolled = await client.enrol(invitation)
    expectTrue(enrolled.accepted, "the catalogue itself is genuine: \(enrolled.reason ?? "")")
    await client.tick(now: DiscoveryJourney.now())
    let snapshot = client.snapshot()
    let id = try #require(snapshot.catalogue.endpoints.first)
    expectEqual(snapshot.refused[id], "nonce_mismatch")
    expectEqual(snapshot.status[id], .refused)
    expectNil(snapshot.active, "a refused endpoint is not chosen")
  }

  @Test func `a client that expects another Deployment refuses the catalogue`() async throws {
    let client = try EndpointDiscoveryClient(
      kind: .native, user: "journey", transport: DiscoveryJourney.transport(), verifier: verifier, now: DiscoveryJourney.now()
    )
    let other = try Invitation(deploymentId: "dep_" + String(repeating: "1", count: 32), bootstrap: bootstrap())
    let enrolled = await client.enrol(other)
    expectFalse(enrolled.accepted)
    expectEqual(enrolled.reason, CatalogueRefusal.deploymentMismatch.rawValue)
  }

  @Test func `a client that does not hold the run's certificate gets no answer`() async throws {
    /// The default transport trusts the system store, which does not hold the throwaway certificate: nothing is read from the endpoint.
    func check() async throws {
      let plain = URLSessionEndpointTransport(timeout: 10)
      let reply = try await plain.catalogue(from: bootstrap(), entitlement: .none)
      expectEqual(reply.failure, .refused)
      expectNil(reply.body)
    }
    #if canImport(Security)
      try await check()
    #else
      try await JourneyBackend.withoutTheCertificate(check)
      // The endpoint was there: with the certificate back, a new client is answered.
      _ = try await fetchPublicCatalogue()
    #endif
  }
}
