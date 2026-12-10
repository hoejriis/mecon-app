#if canImport(CryptoKit)
  import CryptoKit
  import Foundation
  @testable import MECONReaderAPI

  /// Ed25519 keys made from a fixed seed (the SHA-256 of a label), so every signed document in the tests is reproducible.
  struct RealKey {
    let label: String
    let privateKey: Curve25519.Signing.PrivateKey

    init(_ label: String) {
      self.label = label
      let seed = Data(CryptoKit.SHA256.hash(data: Data("mecon-test-seed:\(label)".utf8)))
      guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { preconditionFailure("a 32-byte seed always makes a key") }
      privateKey = key
    }

    var pub: String {
      DiscoveryEncoding.base64URLEncode([UInt8](privateKey.publicKey.rawRepresentation))
    }

    func sign(_ message: [UInt8]) -> String {
      guard let signature = try? privateKey.signature(for: message) else { preconditionFailure("Ed25519 signing does not fail") }
      return DiscoveryEncoding.base64URLEncode([UInt8](signature))
    }

    /// Signs the canonical form of a document without its signature, as the contract says.
    func sign(document: JSONValue) -> String {
      sign(document.removing("signature").canonicalBytes)
    }

    /// The Deployment id this key proves as a genesis key.
    var deploymentID: String {
      Ed25519DiscoveryVerifier().deploymentID(genesisKey: pub)!
    }
  }

  enum RealWorld {
    static let contract = "mecon-endpoint-discovery/1.0.0-draft.1"
    static let genesis = RealKey("genesis")
    static let root2 = RealKey("root-2")
    static let root3 = RealKey("root-3")
    static let cloudInstance = RealKey("instance-cloud")
    static let cloudOrigin = "https://cloud.example.test"

    static func link(from: RealKey, to: RealKey) -> JSONValue {
      let body: [String: JSONValue] = ["from": .string(from.pub), "to": .string(to.pub)]
      var withSignature = body
      withSignature["signature"] = .string(from.sign(JSONValue.object(body).canonicalBytes))
      return .object(withSignature)
    }

    /// A catalogue document body (unsigned) for one cloud endpoint.
    static func catalogueBody(root: RealKey, chain: [JSONValue] = [], deploymentID: String? = nil, genesisKey: String? = nil, version: Int = 1) -> JSONValue {
      .object([
        "contract": .string(contract), "deployment_id": .string(deploymentID ?? genesis.deploymentID), "form": .string("full"),
        "genesis_key": .string(genesisKey ?? genesis.pub), "root_key": .string(root.pub), "root_chain": .array(chain),
        "version": .int(version), "issued_at": .int(0), "expires_at": .int(100_000),
        "endpoints": .array([.object([
          "id": .string("ep-cloud"), "kind": .string("cloud"), "instance_id": .string("C1"), "instance_key": .string(cloudInstance.pub),
          "origin": .string(cloudOrigin), "tls": .object(["mode": .string("public_ca")]),
        ])]),
        "revoked_instances": .array([]),
      ])
    }

    static func signed(_ body: JSONValue, by key: RealKey) -> JSONValue {
      guard case var .object(o) = body else { return body }
      o["signature"] = .string(key.sign(document: body))
      return .object(o)
    }

    static func catalogue(root: RealKey = genesis, chain: [JSONValue] = [], by signer: RealKey? = nil) throws -> EndpointCatalogue {
      try EndpointCatalogue(json: signed(catalogueBody(root: root, chain: chain), by: signer ?? root))
    }

    static func identityBody(nonce: String, host: String = "cloud.example.test", deployment: String? = nil, instance: String = "C1") -> JSONValue {
      .object([
        "contract": .string(contract), "deployment_id": .string(deployment ?? genesis.deploymentID), "instance_id": .string(instance), "host": .string(host),
        "nonce": .string(nonce), "authz_age_s": .int(0), "id_scope": .string("deployment"), "catalogue_version": .int(1),
      ])
    }

    /// The JSON text of a document with its members in reverse sorted order and spaces everywhere: the same document, not its canonical form.
    static func scrambledText(_ value: JSONValue) -> String {
      switch value {
      case let .object(o): "{ " + o.keys.sorted(by: >).map { "\"\($0)\" : \(scrambledText(o[$0]!))" }.joined(separator: " , ") + " }"
      case let .array(items): "[ " + items.map(scrambledText).joined(separator: " , ") + " ]"
      default: JCS.canonicalize(value)
      }
    }
  }

  /// A transport that serves fixed real documents; every other route is unreachable.
  struct RealDocumentTransport: EndpointTransport {
    var catalogueDocument: EndpointCatalogue
    var identityFor: @Sendable (String) -> JSONValue

    func catalogue(from endpoint: EndpointRef, entitlement: CatalogueEntitlement) async -> EndpointReply<EndpointCatalogue> {
      .ok(catalogueDocument)
    }

    func identity(from endpoint: EndpointRef, nonce: String) async -> EndpointReply<IdentityResponse> {
      guard let answer = try? IdentityAnswer(json: identityFor(nonce)) else { return .failed(.malformed) }
      return .ok(IdentityResponse(answer: answer, presentedPin: nil))
    }

    func checkSession(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
      .failed(.refused)
    }

    func requestGrant(at endpoint: EndpointRef, sessionId: String, audienceInstance: String) async -> EndpointReply<GrantDocument> {
      .failed(.refused)
    }

    func exchange(at endpoint: EndpointRef, grant: GrantDocument) async -> EndpointReply<ExchangedSession> {
      .failed(.refused)
    }

    func signOut(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void> {
      .failed(.refused)
    }

    func send(to endpoint: EndpointRef, request: DiscoverySendRequest) async -> DiscoverySendReply {
      .noAnswer
    }

    func events(at endpoint: EndpointRef, sessionId: String, cursor: String?) async -> EndpointReply<EventPage> {
      .failed(.refused)
    }

    func connectionRefused(at endpoint: EndpointRef) async -> Bool {
      false
    }
  }
#endif
