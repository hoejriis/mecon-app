#if canImport(CryptoKit)
  import CryptoKit
  import Foundation
  @testable import MECONReaderAPI
  import Testing

  @Suite(.timeLimit(.minutes(1))) struct Ed25519DiscoveryVerifierTests {
    let verifier = Ed25519DiscoveryVerifier()
    let key = RealWorld.genesis

    @Test func `sha256 matches the standard vectors`() {
      expectEqual(DiscoveryEncoding.hex(verifier.sha256([])), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
      expectEqual(DiscoveryEncoding.hex(verifier.sha256(Array("abc".utf8))), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func `keys are 43 characters and signatures 86, both without padding`() {
      expectEqual(key.pub.count, 43)
      expectEqual(key.sign([1, 2, 3]).count, 86)
      expectFalse(key.pub.contains("="))
    }

    @Test func `a good signature verifies and the same bytes under another key do not`() {
      let message = Array("hello".utf8)
      let signature = key.sign(message)
      expectTrue(verifier.verify(signature: signature, publicKey: key.pub, message: message))
      expectFalse(verifier.verify(signature: signature, publicKey: RealWorld.root2.pub, message: message))
      expectFalse(verifier.verify(signature: signature, publicKey: key.pub, message: Array("hellp".utf8)))
    }

    @Test func `a key of 42 or 44 characters, or with padding, is refused`() {
      let message = [UInt8(1)]
      let signature = key.sign(message)
      expectFalse(verifier.verify(signature: signature, publicKey: String(key.pub.dropLast()), message: message))
      expectFalse(verifier.verify(signature: signature, publicKey: key.pub + "=", message: message))
      expectFalse(verifier.verify(signature: signature, publicKey: key.pub + "A", message: message))
      expectNil(verifier.deploymentID(genesisKey: String(key.pub.dropLast())))
      expectNil(verifier.deploymentID(genesisKey: key.pub + "="))
      // 44 characters name 33 bytes and 41 + "A" names 31 bytes with clean trailing bits: both decode, neither is a key.
      expectNil(verifier.deploymentID(genesisKey: key.pub + "A"))
      expectNil(verifier.deploymentID(genesisKey: String(key.pub.prefix(41)) + "A"))
      expectFalse(verifier.verify(signature: signature, publicKey: String(key.pub.prefix(41)) + "A", message: message))
      expectNotNil(verifier.deploymentID(genesisKey: key.pub))
    }

    @Test func `a signature with padding or the standard alphabet or a wrong length is refused`() throws {
      let message = [UInt8(1)]
      let signature = key.sign(message)
      expectFalse(verifier.verify(signature: signature + "==", publicKey: key.pub, message: message))
      expectFalse(verifier.verify(signature: String(signature.dropLast()), publicKey: key.pub, message: message))
      expectFalse(verifier.verify(signature: "", publicKey: key.pub, message: message))
      // The key is random per run, so sign messages until a signature has a URL-safe
      // character; only then does the standard alphabet spell it differently.
      let urlSafe = (UInt8(0)...UInt8.max).lazy.map { [$0] }.map { (message: $0, signature: key.sign($0)) }
        .first { $0.signature.contains("-") || $0.signature.contains("_") }
      let found = try #require(urlSafe)
      let standard = found.signature.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
      expectTrue(standard != found.signature)
      expectTrue(verifier.verify(signature: found.signature, publicKey: key.pub, message: found.message))
      expectFalse(verifier.verify(signature: standard, publicKey: key.pub, message: found.message))
    }

    @Test func `base64url decoding is strict`() {
      expectNil(DiscoveryEncoding.base64URLDecode("QQ=="))
      expectNil(DiscoveryEncoding.base64URLDecode("Q"))
      expectNil(DiscoveryEncoding.base64URLDecode("QR"))
      expectNil(DiscoveryEncoding.base64URLDecode("a+b/"))
      expectEqual(DiscoveryEncoding.base64URLDecode("QQ"), [0x41])
      expectEqual(DiscoveryEncoding.base64URLEncode([0xFB, 0xFF]), "-_8")
    }

    @Test func `the deployment id is dep_ and the first 32 hex digits of the sha256 of the raw key`() {
      let raw = [UInt8](key.privateKey.publicKey.rawRepresentation)
      let expected = "dep_" + String(DiscoveryEncoding.hex(Array(CryptoKit.SHA256.hash(data: raw))).prefix(32))
      expectEqual(key.deploymentID, expected)
      expectEqual(key.deploymentID.count, 36)
      // The hash of the key text is another id: the id covers the decoded bytes.
      let ofText = "dep_" + String(DiscoveryEncoding.hex(Array(CryptoKit.SHA256.hash(data: Array(key.pub.utf8)))).prefix(32))
      expectTrue(key.deploymentID != ofText)
    }

    // MARK: Signed documents

    @Test func `a signed catalogue verifies under its root key`() throws {
      let doc = try RealWorld.catalogue()
      expectTrue(verifier.verify(signature: doc.signature, publicKey: doc.rootKey, message: doc.signedPayload))
      expectNil(CatalogueChecker(verifier: verifier).refusal(doc, trust: .invitation(deploymentId: key.deploymentID), now: 0))
    }

    @Test func `a signed identity answer verifies under the instance key`() throws {
      let answer = try IdentityAnswer(json: RealWorld.signed(RealWorld.identityBody(nonce: "nonce-0001"), by: RealWorld.cloudInstance))
      expectTrue(verifier.verify(signature: answer.signature, publicKey: RealWorld.cloudInstance.pub, message: answer.signedPayload))
      expectFalse(verifier.verify(signature: answer.signature, publicKey: RealWorld.root2.pub, message: answer.signedPayload))
    }

    @Test func `a catalogue signed by the wrong key is refused`() throws {
      let doc = try RealWorld.catalogue(by: RealWorld.root2)
      expectEqual(CatalogueChecker(verifier: verifier).refusal(doc, trust: .invitation(deploymentId: key.deploymentID), now: 0), .badSignature)
    }

    @Test func `a tampered field breaks the signature`() throws {
      guard case var .object(o) = RealWorld.signed(RealWorld.catalogueBody(root: key), by: key) else { return }
      o["version"] = .int(2)
      let doc = try EndpointCatalogue(json: .object(o))
      expectEqual(CatalogueChecker(verifier: verifier).refusal(doc, trust: .invitation(deploymentId: key.deploymentID), now: 0), .badSignature)
      // The same for an endpoint's origin, deep inside the document.
      let text = JCS.canonicalize(RealWorld.signed(RealWorld.catalogueBody(root: key), by: key)).replacingOccurrences(of: "cloud.example.test", with: "evil.example.test")
      let tampered = try EndpointCatalogue(json: JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)))
      expectEqual(CatalogueChecker(verifier: verifier).refusal(tampered, trust: .invitation(deploymentId: key.deploymentID), now: 0), .badSignature)
    }

    @Test func `a document with its members in another order still verifies, since the signature covers the canonical form`() throws {
      let doc = RealWorld.signed(RealWorld.catalogueBody(root: key), by: key)
      let scrambled = RealWorld.scrambledText(doc)
      expectTrue(scrambled != JCS.canonicalize(doc))
      let reread = try EndpointCatalogue(json: JSONDecoder().decode(JSONValue.self, from: Data(scrambled.utf8)))
      expectNil(CatalogueChecker(verifier: verifier).refusal(reread, trust: .invitation(deploymentId: key.deploymentID), now: 0))
    }

    @Test func `a signature over the non-canonical text does not verify`() throws {
      let body = RealWorld.catalogueBody(root: key)
      let signature = key.sign(Array(RealWorld.scrambledText(body).utf8))
      guard case var .object(o) = body else { return }
      o["signature"] = .string(signature)
      let doc = try EndpointCatalogue(json: .object(o))
      expectEqual(CatalogueChecker(verifier: verifier).refusal(doc, trust: .invitation(deploymentId: key.deploymentID), now: 0), .badSignature)
    }

    @Test func `a catalogue naming the wrong deployment id is refused as a genesis mismatch`() throws {
      let other = RealKey("another-deployment").deploymentID
      let body = RealWorld.catalogueBody(root: key, deploymentID: other)
      let doc = try EndpointCatalogue(json: RealWorld.signed(body, by: key))
      expectEqual(CatalogueChecker(verifier: verifier).refusal(doc, trust: .invitation(deploymentId: other), now: 0), .genesisMismatch)
      expectEqual(CatalogueChecker(verifier: verifier).refusal(doc, trust: .invitation(deploymentId: key.deploymentID), now: 0), .deploymentMismatch)
    }

    @Test func `a catalogue carrying a key of the wrong length is refused`() throws {
      let long = key.pub + "A"
      let body = RealWorld.catalogueBody(root: key, genesisKey: long)
      let doc = try EndpointCatalogue(json: RealWorld.signed(body, by: key))
      expectNotNil(CatalogueChecker(verifier: verifier).refusal(doc, trust: .invitation(deploymentId: key.deploymentID), now: 0))
      let short = RealWorld.catalogueBody(root: key, genesisKey: String(key.pub.dropLast()))
      let shortDoc = try EndpointCatalogue(json: RealWorld.signed(short, by: key))
      expectNotNil(CatalogueChecker(verifier: verifier).refusal(shortDoc, trust: .invitation(deploymentId: key.deploymentID), now: 0))
    }

    // MARK: Rotation

    private var twoLinks: [JSONValue] {
      [RealWorld.link(from: RealWorld.genesis, to: RealWorld.root2), RealWorld.link(from: RealWorld.root2, to: RealWorld.root3)]
    }

    @Test func `a two-link rotation chain from the genesis key to the current root verifies`() throws {
      let doc = try RealWorld.catalogue(root: RealWorld.root3, chain: twoLinks)
      expectNil(CatalogueChecker(verifier: verifier).refusal(doc, trust: .invitation(deploymentId: key.deploymentID), now: 0))
    }

    @Test func `a client holding the first rotated root follows the second link only`() throws {
      let doc = try RealWorld.catalogue(root: RealWorld.root3, chain: twoLinks)
      let held = PinnedRoot(deploymentId: key.deploymentID, rootKey: RealWorld.root2.pub, version: 0, digests: [:])
      expectNil(CatalogueChecker(verifier: verifier).refusal(doc, trust: .pinned(held), now: 0))
    }

    @Test func `a chain with a link signed by the wrong key is refused`() throws {
      let forged = RealWorld.link(from: RealWorld.root3, to: RealWorld.root3)
      guard case var .object(o) = RealWorld.link(from: RealWorld.genesis, to: RealWorld.root2) else { return }
      o["signature"] = forged["signature"]
      let doc = try RealWorld.catalogue(root: RealWorld.root3, chain: [.object(o), RealWorld.link(from: RealWorld.root2, to: RealWorld.root3)])
      expectEqual(CatalogueChecker(verifier: verifier).refusal(doc, trust: .invitation(deploymentId: key.deploymentID), now: 0), .badChain)
    }

    @Test func `a chain that skips a link, or a root with no chain, is refused`() throws {
      let skipped = try RealWorld.catalogue(root: RealWorld.root3, chain: [twoLinks[1]])
      expectEqual(CatalogueChecker(verifier: verifier).refusal(skipped, trust: .invitation(deploymentId: key.deploymentID), now: 0), .badChain)
      let none = try RealWorld.catalogue(root: RealWorld.root3, chain: [])
      expectEqual(CatalogueChecker(verifier: verifier).refusal(none, trust: .invitation(deploymentId: key.deploymentID), now: 0), .badChain)
    }

    // MARK: The client, with the real verifier

    private func client(identity: @escaping @Sendable (String) -> JSONValue, doc: EndpointCatalogue) -> EndpointDiscoveryClient {
      EndpointDiscoveryClient(kind: .native, user: "u1", transport: RealDocumentTransport(catalogueDocument: doc, identityFor: identity), verifier: verifier, now: 0)
    }

    private var invitation: Invitation {
      Invitation(deploymentId: key.deploymentID, bootstrap: EndpointRef(id: "ep-cloud", origin: RealWorld.cloudOrigin))
    }

    private func genuine(_ nonce: String) -> JSONValue {
      RealWorld.signed(RealWorld.identityBody(nonce: nonce), by: RealWorld.cloudInstance)
    }

    @Test func `enrol, probe and identity succeed with genuine signed documents`() async throws {
      let c = try client(identity: genuine, doc: RealWorld.catalogue())
      let enrolled = await c.enrol(invitation)
      expectTrue(enrolled.accepted)
      expectEqual(enrolled.version, 1)
      for now in 0..<8 {
        await c.tick(now: now)
      }
      expectEqual(c.snapshot().status["ep-cloud"], .up)
      expectEqual(c.snapshot().active, "ep-cloud")
    }

    @Test func `enrolment refuses a catalogue signed by another key`() async throws {
      let c = try client(identity: genuine, doc: RealWorld.catalogue(by: RealWorld.root2))
      let enrolled = await c.enrol(invitation)
      expectFalse(enrolled.accepted)
      expectEqual(enrolled.reason, "bad_signature")
    }

    @Test func `enrolment refuses a catalogue whose genesis key the deployment id does not prove`() async throws {
      let doc = try EndpointCatalogue(json: RealWorld.signed(RealWorld.catalogueBody(root: RealWorld.root2, genesisKey: RealWorld.root2.pub), by: RealWorld.root2))
      let c = client(identity: genuine, doc: doc)
      let enrolled = await c.enrol(invitation)
      expectFalse(enrolled.accepted)
      expectEqual(enrolled.reason, "genesis_mismatch")
    }

    @Test func `a probe refuses an identity answer signed by the wrong instance key`() async throws {
      let c = try client(identity: { RealWorld.signed(RealWorld.identityBody(nonce: $0), by: RealWorld.root2) }, doc: RealWorld.catalogue())
      _ = await c.enrol(invitation)
      await c.tick(now: 0)
      expectEqual(c.snapshot().status["ep-cloud"], .refused)
      expectEqual(c.snapshot().refused["ep-cloud"], "bad_signature")
    }

    @Test func `a probe refuses a replayed answer, a relayed answer and another deployment's answer`() async throws {
      let replayed = try client(identity: { _ in RealWorld.signed(RealWorld.identityBody(nonce: "an-old-nonce"), by: RealWorld.cloudInstance) }, doc: RealWorld.catalogue())
      _ = await replayed.enrol(invitation)
      await replayed.tick(now: 0)
      expectEqual(replayed.snapshot().refused["ep-cloud"], "nonce_mismatch")

      let relayed = try client(identity: { RealWorld.signed(RealWorld.identityBody(nonce: $0, host: "other.example.test"), by: RealWorld.cloudInstance) }, doc: RealWorld.catalogue())
      _ = await relayed.enrol(invitation)
      await relayed.tick(now: 0)
      expectEqual(relayed.snapshot().refused["ep-cloud"], "host_mismatch")

      let foreign = RealKey("another-deployment").deploymentID
      let other = try client(identity: { RealWorld.signed(RealWorld.identityBody(nonce: $0, deployment: foreign), by: RealWorld.cloudInstance) }, doc: RealWorld.catalogue())
      _ = await other.enrol(invitation)
      await other.tick(now: 0)
      expectEqual(other.snapshot().refused["ep-cloud"], "deployment_mismatch")
    }

    @Test func `a tampered identity answer is refused`() async throws {
      let c = try client(identity: { nonce in
        guard case var .object(o) = RealWorld.signed(RealWorld.identityBody(nonce: nonce), by: RealWorld.cloudInstance) else { return .null }
        o["catalogue_version"] = .int(1)
        o["authz_age_s"] = .int(5)
        return .object(o)
      }, doc: RealWorld.catalogue())
      _ = await c.enrol(invitation)
      await c.tick(now: 0)
      expectEqual(c.snapshot().refused["ep-cloud"], "bad_signature")
    }
  }
#endif
