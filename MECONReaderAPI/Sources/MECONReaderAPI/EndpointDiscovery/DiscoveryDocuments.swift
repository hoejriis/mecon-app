import Foundation

public struct DiscoveryDocumentError: Error, Equatable, Sendable {
  public var message: String
  public init(_ message: String) {
    self.message = message
  }
}

public struct EndpointTLS: Sendable, Equatable {
  /// `public_ca` or `pinned_spki`.
  public var mode: String
  public var pins: [String]
  public var isPinned: Bool {
    mode == "pinned_spki"
  }
}

public struct CatalogueEndpoint: Sendable, Equatable {
  public var id: String
  /// Kept as written: an unknown kind is a refusal of the whole catalogue, not a decoding failure.
  public var kind: String
  public var instanceId: String
  public var instanceKey: String
  public var origin: String
  public var tls: EndpointTLS
  public var rttHintMs: Int?

  /// An endpoint that is not for a public catalogue: a pinned key, or an address literal for a host.
  public var isPrivate: Bool {
    Self.isPrivateEntry(origin: origin, tls: tls)
  }

  static func isPrivateEntry(origin: String, tls: EndpointTLS) -> Bool {
    if tls.isPinned { return true }
    guard origin.hasPrefix("https://") else { return false }
    var rest = Substring(origin.dropFirst("https://".count))
    if let colon = rest.firstIndex(of: ":") {
      let port = rest[rest.index(after: colon)...]
      guard !port.isEmpty, port.allSatisfy(\.isASCIIDigit) else { return false }
      rest = rest[..<colon]
    }
    let parts = rest.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4 && parts.allSatisfy { (1...3).contains($0.count) && $0.allSatisfy(\.isASCIIDigit) }
  }

  /// The host of the origin, without a port.
  public var host: String {
    Self.host(ofOrigin: origin)
  }

  static func host(ofOrigin origin: String) -> String {
    var s = origin
    if s.hasPrefix("https://") { s.removeFirst("https://".count) }
    if let colon = s.lastIndex(of: ":"), s[s.index(after: colon)...].allSatisfy(\.isASCIIDigit), s.index(after: colon) != s.endIndex { s = String(s[..<colon]) }
    return s
  }
}

public struct RootLink: Sendable, Equatable {
  public var from: String
  public var to: String
  public var signature: String
}

/// A signed endpoint catalogue. The original JSON is kept: the signature covers it, not the typed fields.
public struct EndpointCatalogue: Sendable, Equatable, Codable {
  public let json: JSONValue
  public let contract: String
  public let deploymentId: String
  public let form: String
  public let genesisKey: String
  public let rootKey: String
  public let rootChain: [RootLink]
  public let version: Int
  public let issuedAt: Int
  public let expiresAt: Int
  public let endpoints: [CatalogueEndpoint]
  public let revokedInstances: [String]
  public let signature: String

  public init(json: JSONValue) throws {
    func str(_ v: JSONValue, _ k: String) throws -> String {
      guard let s = v[k]?.stringValue else { throw DiscoveryDocumentError("catalogue member \(k) is missing or not a string") }
      return s
    }
    func num(_ v: JSONValue, _ k: String) throws -> Int {
      guard let n = v[k]?.intValue else { throw DiscoveryDocumentError("catalogue member \(k) is missing or not an integer") }
      return n
    }
    guard case .object = json, let endpointValues = json["endpoints"]?.arrayValue else { throw DiscoveryDocumentError("catalogue has no endpoints list") }
    self.json = json
    contract = try str(json, "contract")
    deploymentId = try str(json, "deployment_id")
    form = try str(json, "form")
    genesisKey = try str(json, "genesis_key")
    rootKey = try str(json, "root_key")
    version = try num(json, "version")
    issuedAt = try num(json, "issued_at")
    expiresAt = try num(json, "expires_at")
    signature = try str(json, "signature")
    revokedInstances = (json["revoked_instances"]?.arrayValue ?? []).compactMap(\.stringValue)
    rootChain = try (json["root_chain"]?.arrayValue ?? []).map { try RootLink(from: str($0, "from"), to: str($0, "to"), signature: str($0, "signature")) }
    endpoints = try endpointValues.map { e in
      guard let tls = e["tls"], let mode = tls["mode"]?.stringValue else { throw DiscoveryDocumentError("endpoint has no tls mode") }
      return try CatalogueEndpoint(
        id: str(e, "id"), kind: str(e, "kind"), instanceId: str(e, "instance_id"), instanceKey: str(e, "instance_key"), origin: str(e, "origin"),
        tls: EndpointTLS(mode: mode, pins: (tls["pins"]?.arrayValue ?? []).compactMap(\.stringValue)), rttHintMs: e["rtt_hint_ms"]?.intValue
      )
    }
  }

  public init(from decoder: any Decoder) throws {
    try self.init(json: JSONValue(from: decoder))
  }

  public func encode(to encoder: any Encoder) throws {
    try json.encode(to: encoder)
  }

  /// The signed payload: the document without its signature.
  public var signedPayload: [UInt8] {
    json.removing("signature").canonicalBytes
  }
}

/// An instance's signed answer to a challenge.
public struct IdentityAnswer: Sendable, Equatable {
  public let json: JSONValue
  public let deploymentId: String
  public let instanceId: String
  public let host: String
  public let nonce: String
  public let authzAgeSeconds: Int
  public let idScope: String
  public let catalogueVersion: Int
  public let signature: String

  public init(json: JSONValue) throws {
    func str(_ k: String) throws -> String {
      guard let s = json[k]?.stringValue else { throw DiscoveryDocumentError("identity member \(k) is missing") }
      return s
    }
    func num(_ k: String) throws -> Int {
      guard let n = json[k]?.intValue else { throw DiscoveryDocumentError("identity member \(k) is missing") }
      return n
    }
    self.json = json
    deploymentId = try str("deployment_id")
    instanceId = try str("instance_id")
    host = try str("host")
    nonce = try str("nonce")
    idScope = try str("id_scope")
    signature = try str("signature")
    authzAgeSeconds = try num("authz_age_s")
    catalogueVersion = try num("catalogue_version")
  }

  public var signedPayload: [UInt8] {
    json.removing("signature").canonicalBytes
  }
}

/// A one-use grant that lets a session of one instance be exchanged for a session of another.
public struct GrantDocument: Sendable, Equatable {
  public let json: JSONValue
  public let issuer: String
  public let audience: String
  public let jti: String

  public init(json: JSONValue) throws {
    guard let iss = json["iss"]?.stringValue, let aud = json["aud"]?.stringValue, let jti = json["jti"]?.stringValue else { throw DiscoveryDocumentError("grant lacks iss, aud or jti") }
    self.json = json
    issuer = iss
    audience = aud
    self.jti = jti
  }
}

/// What a web Reader hands to the next origin: drafts and attempt states, never a credential or a cursor.
public struct Handoff: Sendable, Equatable {
  public struct Draft: Sendable, Equatable { public var id: String; public var text: String }
  public struct Attempt: Sendable, Equatable { public var state: AttemptState; public var instance: String }
  public var contract: String
  public var deploymentId: String
  public var from: String
  public var to: String
  public var drafts: [Draft]
  public var attempts: [String: Attempt]

  public var json: JSONValue {
    .object([
      "contract": .string(contract), "deployment_id": .string(deploymentId), "from": .string(from), "to": .string(to),
      "drafts": .array(drafts.map { .object(["id": .string($0.id), "text": .string($0.text)]) }),
      "attempts": .object(attempts.mapValues { .object(["state": .string($0.state.rawValue), "instance": .string($0.instance)]) })
    ])
  }
}

extension Character {
  var isASCIIDigit: Bool {
    ("0"..."9").contains(self)
  }
}
