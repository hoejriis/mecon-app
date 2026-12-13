#if canImport(CryptoKit)
  import CryptoKit
  import Foundation
  @testable import MECONReaderAPI
  import Testing

  /// The real Ed25519 and SPKI-pin vectors of the vendored contract (`fixtures/wire.json`, made with node:crypto from fixed synthetic
  /// seeds), checked with the production code paths: the JCS of the package, `Ed25519DiscoveryVerifier`, the Deployment id derivation
  /// and `SPKIPin`. The conformance cases use a stand-in signature; these are the only tests that hold real signatures.
  @Suite(.timeLimit(.minutes(1))) struct EndpointDiscoveryWireVectorTests {
    private let verifier = Ed25519DiscoveryVerifier()

    private func vectors() throws -> [JSONValue] {
      let root = try DiscoveryFixtures.json(DiscoveryContract.fixtures.appendingPathComponent("wire.json"))
      return try unwrap(root["vectors"]?.arrayValue)
    }

    private func vector(_ id: String) throws -> JSONValue {
      try unwrap(vectors().first { $0["id"]?.stringValue == id })
    }

    private func signed(_ kind: String = "signed_document") throws -> [JSONValue] {
      try vectors().filter { $0["kind"]?.stringValue == kind }
    }

    /// The document without its signature, as the signed bytes are made.
    private func unsigned(_ document: JSONValue) -> JSONValue {
      guard case var .object(o) = document else { return document }
      o["signature"] = nil
      return .object(o)
    }

    @Test func `the file holds five signed documents, a pin and five request shapes`() throws {
      expectEqual(try vectors().count, 12)
      expectEqual(try signed().count, 5)
      expectEqual(try vectors().filter { $0["kind"]?.stringValue == "exchange_shape" }.count, 5)
    }

    @Test func `JCS of each signed document without its signature is the vector's canonical string`() throws {
      for v in try signed() {
        let id = try unwrap(v["id"]?.stringValue)
        let document = try unwrap(v["document"])
        expectEqual(JCS.canonicalize(unsigned(document)), try unwrap(v["jcs"]?.stringValue), "\(id) canonical form")
        expectEqual(JCS.canonicalBytes(unsigned(document)), Array(try unwrap(v["jcs"]?.stringValue).utf8), "\(id) canonical bytes")
      }
    }

    @Test func `every signed vector verifies with its key and the signature is the document's own`() throws {
      for v in try signed() {
        let id = try unwrap(v["id"]?.stringValue)
        let document = try unwrap(v["document"])
        let signature = try unwrap(v["signature"]?.stringValue)
        expectEqual(document["signature"]?.stringValue, signature, "\(id) carries its signature")
        expectEqual(signature.count, 86)
        expectTrue(verifier.verify(signature: signature, publicKey: try unwrap(v["public_key"]?.stringValue), message: JCS.canonicalBytes(unsigned(document))), "\(id) verifies")
      }
    }

    @Test func `the vectors' public keys are the keys of their seeds`() throws {
      for key in try unwrap(vector("w-01")["keys"]?.arrayValue) {
        let label = try unwrap(key["label"]?.stringValue)
        let seed = Data(CryptoKit.SHA256.hash(data: Array("mecon-test-seed:\(label)".utf8)))
        expectEqual(DiscoveryEncoding.hex(Array(seed)), try unwrap(key["seed_hex"]?.stringValue), "\(label) seed")
        let pair = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        expectEqual(DiscoveryEncoding.base64URLEncode(Array(pair.publicKey.rawRepresentation)), try unwrap(key["public_key"]?.stringValue), "\(label) key")
      }
    }

    @Test func `a signature does not verify under another key, another document or after a one-byte change`() throws {
      let signedDocuments = try signed()
      for v in signedDocuments {
        let id = try unwrap(v["id"]?.stringValue)
        let document = try unwrap(v["document"])
        let key = try unwrap(v["public_key"]?.stringValue)
        let signature = try unwrap(v["signature"]?.stringValue)
        let message = JCS.canonicalBytes(unsigned(document))
        // One character of the signature changed: the first, and the last (which carries padding bits, so use the middle too).
        for index in [0, 40] {
          var chars = Array(signature)
          chars[index] = chars[index] == "A" ? "B" : "A"
          expectFalse(verifier.verify(signature: String(chars), publicKey: key, message: message), "\(id) with signature character \(index) changed")
        }
        // One byte of the signed document changed.
        var changed = message
        changed[changed.count / 2] ^= 0x01
        expectFalse(verifier.verify(signature: signature, publicKey: key, message: changed), "\(id) with one byte of the document changed")
        // Another vector's key.
        let other = try unwrap(signedDocuments.first { $0["public_key"]?.stringValue != key }?["public_key"]?.stringValue)
        expectFalse(verifier.verify(signature: signature, publicKey: other, message: message), "\(id) under another key")
        // A signature of the wrong length is refused outright.
        expectFalse(verifier.verify(signature: String(signature.dropLast()), publicKey: key, message: message), "\(id) with a short signature")
      }
    }

    @Test func `the Deployment id is derived from the genesis key's raw bytes as in w-01`() throws {
      let v = try vector("w-01")
      let genesis = try unwrap(v["keys"]?.arrayValue?.first { $0["label"]?.stringValue == v["deployment_genesis"]?.stringValue }?["public_key"]?.stringValue)
      expectEqual(verifier.deploymentID(genesisKey: genesis), try unwrap(v["deployment_id"]?.stringValue))
      expectFalse(try verifier.deploymentID(genesisKey: "mg1_KN19uy2qBgTKeIZlY_EbFRH_-TIBgyKn4AAL504") == unwrap(v["deployment_id"]?.stringValue))
      // The catalogues of the vectors name that Deployment and that genesis key.
      for id in ["w-03", "w-04"] {
        let document = try unwrap(vector(id)["document"])
        expectEqual(document["genesis_key"]?.stringValue, genesis)
        expectEqual(document["deployment_id"]?.stringValue, try unwrap(v["deployment_id"]?.stringValue))
      }
    }

    @Test func `the SPKI pin code recomputes w-07's pin from its DER, and w-03 lists it`() throws {
      let v = try vector("w-07")
      let der = try unwrap(Data(base64Encoded: try unwrap(v["spki_der_base64"]?.stringValue)))
      let pin = SPKIPin.pin(forSPKI: Array(der), using: verifier)
      expectEqual(pin, try unwrap(v["pin"]?.stringValue))
      expectEqual(pin.count, 43)
      expectTrue(SPKIPin.accepts(presented: pin, listed: [pin]))
      expectFalse(SPKIPin.accepts(presented: pin, listed: ["x"]))
      // The raw point rebuilt into an SPKI is the DER of the vector (P-256 header + 65 bytes).
      expectEqual(SPKIPin.spki(rawKey: Array(der.dropFirst(26)), algorithm: .ecP256), Array(der))
      // One byte of the DER gives another pin.
      var changed = Array(der)
      changed[changed.count - 1] ^= 0x01
      expectFalse(SPKIPin.pin(forSPKI: changed, using: verifier) == pin)
      let listed = try unwrap(vector("w-03")["document"]?["endpoints"]?.arrayValue?.compactMap { $0["tls"]?["pins"]?.arrayValue }.flatMap { $0 }.compactMap(\.stringValue))
      expectEqual(listed, [pin])
    }

    @Test func `the catalogues of the vectors pass the production checker with their real signatures and the chain`() throws {
      for id in ["w-03", "w-04"] {
        let doc = try EndpointCatalogue(json: unwrap(vector(id)["document"]))
        let trust = CatalogueTrust.invitation(deploymentId: doc.deploymentId)
        expectNil(CatalogueChecker(verifier: verifier).refusal(doc, trust: trust, now: 1_800_000_100), "\(id) is accepted")
        expectEqual(CatalogueChecker(verifier: verifier).refusal(doc, trust: trust, now: 1_802_592_000 + 1), .expired, "\(id) after expiry")
        // The same document with one endpoint origin changed no longer verifies.
        guard case var .object(o) = doc.json, case var .array(endpoints) = o["endpoints"], case var .object(first) = endpoints[0] else { return failTest("shape") }
        first["origin"] = .string("https://evil.example.org")
        endpoints[0] = .object(first)
        o["endpoints"] = .array(endpoints)
        let tampered = try EndpointCatalogue(json: .object(o))
        expectEqual(CatalogueChecker(verifier: verifier).refusal(tampered, trust: trust, now: 1_800_000_100), .badSignature, "\(id) tampered")
      }
    }

    @Test func `the identity answer of w-05 decodes and verifies under the instance key it names`() throws {
      let answer = try IdentityAnswer(json: unwrap(vector("w-05")["document"]))
      expectEqual(answer.nonce, "n1-wire-vector")
      expectEqual(answer.host, "cloud.example.org")
      expectTrue(verifier.verify(signature: answer.signature, publicKey: "aUScz9IJbyvmEUp1ZGq4IgzGM-MilfL3W3gyKMyve1Y", message: JCS.canonicalBytes(unsigned(answer.json))))
    }

    @Test func `the grant of w-06 is the grant the exchange of w-09 presents`() throws {
      let grant = try GrantDocument(json: unwrap(vector("w-06")["document"]))
      expectEqual(grant.audience, "C1")
      expectEqual(try unwrap(vector("w-09")["request"]?["body"]?["grant"]), grant.json)
    }
  }
#endif
