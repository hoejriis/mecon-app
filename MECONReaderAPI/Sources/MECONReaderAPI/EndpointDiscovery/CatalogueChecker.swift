/// Why a catalogue is refused.
public enum CatalogueRefusal: String, Sendable, Equatable {
  case malformed
  case insecureOrigin = "insecure_origin"
  case originHasPath = "origin_has_path"
  case duplicateEndpoint = "duplicate_endpoint"
  case unknownKind = "unknown_kind"
  case addressInPublicForm = "address_in_public_form"
  case tooManyEndpoints = "too_many_endpoints"
  case validityTooLong = "validity_too_long"
  case deploymentMismatch = "deployment_mismatch"
  case genesisMismatch = "genesis_mismatch"
  case badChain = "bad_chain"
  case badSignature = "bad_signature"
  case unknownRoot = "unknown_root"
  case rollback
  case versionConflict = "version_conflict"
  case expired
}

/// What a client holds to judge later catalogues: the Deployment, the current root key, the version and one digest per form.
public struct PinnedRoot: Sendable, Equatable, Codable {
  public var deploymentId: String
  public var rootKey: String
  public var version: Int
  public var digests: [String: String]
}

public enum CatalogueTrust: Sendable {
  /// Enrolment: trust only what the invitation proves. With a genesis key the catalogue's must equal it, whatever the id is derived
  /// from; without one the Deployment id must be derived from the catalogue's genesis key.
  case invitation(deploymentId: String, genesisKey: String? = nil)
  /// An enrolled client: trust only the root it holds and links from it.
  case pinned(PinnedRoot)
}

/// The checks a client makes on a catalogue document before it adopts it.
public struct CatalogueChecker: Sendable {
  public var verifier: any DiscoveryVerifier
  public var parameters: DiscoveryParameters

  public init(verifier: any DiscoveryVerifier, parameters: DiscoveryParameters = .reference) {
    self.verifier = verifier
    self.parameters = parameters
  }

  /// The first reason to refuse `doc`, or nil when it is acceptable at `now`.
  public func refusal(_ doc: EndpointCatalogue, trust: CatalogueTrust, now: Int) -> CatalogueRefusal? {
    var ids = Set<String>()
    for e in doc.endpoints {
      if !DiscoveryDocumentValidator.isPlainHTTPSOrigin(e.origin) { return e.origin.hasPrefix("https://") ? .originHasPath : .insecureOrigin }
      if !ids.insert(e.id).inserted { return .duplicateEndpoint }
      if EndpointKind(rawValue: e.kind) == nil { return .unknownKind }
    }
    if doc.form == "public", doc.endpoints.contains(where: \.isPrivate) { return .addressInPublicForm }
    if doc.endpoints.count > parameters.maxEndpoints { return .tooManyEndpoints }
    if doc.expiresAt - doc.issuedAt > parameters.catalogueMaxValidity { return .validityTooLong }
    switch trust {
    case let .invitation(deploymentId, invitedGenesis):
      if doc.deploymentId != deploymentId { return .deploymentMismatch }
      if let invitedGenesis {
        if doc.genesisKey != invitedGenesis { return .genesisMismatch }
      } else if verifier.deploymentID(genesisKey: doc.genesisKey) != doc.deploymentId {
        return .genesisMismatch
      }
      guard chainEnds(doc.rootChain[...], from: doc.genesisKey, at: doc.rootKey) else { return .badChain }
      if !signatureValid(doc) { return .badSignature }
    case let .pinned(pin):
      if doc.deploymentId != pin.deploymentId { return .deploymentMismatch }
      if doc.rootKey != pin.rootKey {
        // A new root is accepted only through links, each signed by the key before it, from the root the client holds.
        guard let start = doc.rootChain.firstIndex(where: { $0.from == pin.rootKey }) else { return .unknownRoot }
        guard chainEnds(doc.rootChain[start...], from: pin.rootKey, at: doc.rootKey) else { return .badChain }
      }
      if !signatureValid(doc) { return .badSignature }
      if doc.version < pin.version { return .rollback }
      if doc.version == pin.version, let held = pin.digests[doc.form], held != verifier.digest(of: doc) { return .versionConflict }
    }
    if now >= doc.expiresAt { return .expired }
    return nil
  }

  private func signatureValid(_ doc: EndpointCatalogue) -> Bool {
    verifier.verify(signature: doc.signature, publicKey: doc.rootKey, message: doc.signedPayload)
  }

  /// Every link starts where the last ended, is signed by the key it leaves, and the last one ends at `end`.
  private func chainEnds(_ links: ArraySlice<RootLink>, from start: String, at end: String) -> Bool {
    var at = start
    for l in links {
      let payload = JSONValue.object(["from": .string(l.from), "to": .string(l.to)]).canonicalBytes
      if l.from != at || !verifier.verify(signature: l.signature, publicKey: l.from, message: payload) { return false }
      at = l.to
    }
    return at == end
  }
}
