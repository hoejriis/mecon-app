import Foundation

/// Why an invitation, or a typed URL, was refused: the closed list of the contract's `inv-result`.
public enum InvitationRefusal: String, Error, Sendable, CaseIterable {
  case notHttps = "not_https"
  case missingField = "missing_field"
  case badField = "bad_field"
  case repeatedField = "repeated_field"
  case unsupportedVersion = "unsupported_version"
  case tooLong = "too_long"
  case badOrigin = "bad_origin"
}

/// A parsed Deployment invitation: the Deployment id, the bootstrap origin and the invite token (`inv-result`).
///
/// The invite token is a credential for one request: it is presented only on the bootstrap catalogue fetch, in the `Mecon-Invite`
/// header, and never logged. Its descriptions redact it, so printing or interpolating the value cannot reveal it.
public struct ParsedInvitation: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var deploymentId: String
  /// `https://host[:port]`, validated on its own; not required to equal the origin of the link.
  public var bootstrapOrigin: String
  /// Base64url, 22 to 86 characters; nil when the invitation carries none.
  public var inviteToken: String?
  /// The Deployment's genesis public key, base64url without padding (43 characters); nil when the invitation carries none.
  public var genesisKey: String?

  public init(deploymentId: String, bootstrapOrigin: String, inviteToken: String?, genesisKey: String? = nil) {
    self.deploymentId = deploymentId
    self.bootstrapOrigin = bootstrapOrigin
    self.inviteToken = inviteToken
    self.genesisKey = genesisKey
  }

  /// The id the bootstrap endpoint is known by before the catalogue names any endpoint.
  public static let bootstrapEndpointID = "bootstrap"

  /// What `EndpointDiscoveryClient.enrol` takes.
  public var invitation: Invitation {
    Invitation(
      deploymentId: deploymentId, bootstrap: EndpointRef(id: Self.bootstrapEndpointID, origin: bootstrapOrigin), inviteToken: inviteToken,
      genesisKey: genesisKey
    )
  }

  public var description: String {
    "ParsedInvitation(\(deploymentId), \(bootstrapOrigin), genesis: \(genesisKey ?? "none"), token: \(inviteToken == nil ? "none" : "<redacted>"))"
  }

  public var debugDescription: String {
    description
  }

  public var customMirror: Mirror {
    Mirror(self, children: ["deploymentId": deploymentId, "bootstrapOrigin": bootstrapOrigin, "genesisKey": genesisKey ?? "none", "inviteToken": inviteToken == nil ? "none" : "<redacted>"])
  }
}

/// What a typed URL is (`inv-typed`): one self-hosted endpoint outside the signed-catalogue flow, or an invitation.
public enum TypedBackendURL: Sendable, Equatable {
  /// An https URL with no `d` field in its fragment: its origin, `https://host[:port]`.
  case singleEndpoint(origin: String)
  case invitation(ParsedInvitation)
}

/// Reads invitations as endpoint-discovery v1 defines them (rules `inv-format` to `inv-result`).
///
/// An invitation is an https URL of at most 2048 characters whose fields sit in the fragment as `&` separated `name=value` pairs,
/// values percent-encoded: `v=1`, `d=dep_<32 hex>`, `o=<https origin>` and optionally `i=<invite token>` and `g=<genesis key>`. The host and path of the link
/// are not read, and the query is ignored. Names are matched as they are written (a percent-encoded name is not a known name); a
/// known name that appears twice is refused, an unknown one is ignored. The checks run in the contract's order: https, length,
/// version, repeats, `d`, `o`, `i`, `g`.
public enum InvitationParser {
  public static let formatVersion = "1"
  public static let maxLength = 2048
  /// The request header that carries the invite token, on the bootstrap catalogue fetch only.
  public static let tokenHeader = "Mecon-Invite"

  /// Parses an invitation link, or the text of a QR code (the same URL).
  public static func parse(_ text: String) -> Result<ParsedInvitation, InvitationRefusal> {
    guard text.hasPrefix("https://") else { return .failure(.notHttps) }
    guard text.utf16.count <= maxLength else { return .failure(.tooLong) }
    var seen: [String: [String]] = [:]
    for (name, value) in pairs(of: fragment(of: text)) {
      seen[name, default: []].append(value)
    }
    guard let versions = seen["v"] else { return .failure(.missingField) }
    guard versions.count == 1 else { return .failure(.repeatedField) }
    guard decode(versions[0]) == formatVersion else { return .failure(.unsupportedVersion) }
    for name in ["d", "o", "i", "g"] where (seen[name]?.count ?? 0) > 1 {
      return .failure(.repeatedField)
    }
    guard let rawD = seen["d"]?.first else { return .failure(.missingField) }
    guard let d = decode(rawD), isDeploymentID(d) else { return .failure(.badField) }
    guard let rawO = seen["o"]?.first else { return .failure(.missingField) }
    guard let o = decode(rawO) else { return .failure(.badField) }
    guard isInvitationOrigin(o) else { return .failure(.badOrigin) }
    var token: String?
    if let rawI = seen["i"]?.first {
      guard let i = decode(rawI), isInviteToken(i) else { return .failure(.badField) }
      token = i
    }
    var genesis: String?
    if let rawG = seen["g"]?.first {
      guard let g = decode(rawG), isGenesisKey(g) else { return .failure(.badField) }
      genesis = g
    }
    return .success(ParsedInvitation(deploymentId: d, bootstrapOrigin: o, inviteToken: token, genesisKey: genesis))
  }

  /// The payload of a QR code for an invitation: the invitation URL itself, as text (`inv-qr`).
  public static func qrPayload(for link: String) -> String {
    link
  }

  /// Reads a URL the user typed (`inv-typed`): with a `d` field in its fragment it is an invitation; otherwise its origin is one
  /// self-hosted endpoint. An http URL is refused.
  public static func parseTyped(_ text: String) -> Result<TypedBackendURL, InvitationRefusal> {
    guard text.hasPrefix("https://") else { return .failure(.notHttps) }
    guard text.utf16.count <= maxLength else { return .failure(.tooLong) }
    if pairs(of: fragment(of: text)).contains(where: { $0.0 == "d" }) {
      return parse(text).map { .invitation($0) }
    }
    guard let origin = typedOrigin(text) else { return .failure(.badOrigin) }
    return .success(.singleEndpoint(origin: origin))
  }

  // MARK: Pieces

  static func fragment(of text: String) -> Substring {
    guard let hash = text.firstIndex(of: "#") else { return "" }
    return text[text.index(after: hash)...]
  }

  /// The pairs of a fragment, in order. A piece with no equals sign has an empty value; an empty piece is skipped.
  static func pairs(of fragment: Substring) -> [(String, String)] {
    fragment.split(separator: "&", omittingEmptySubsequences: true).map { piece in
      guard let eq = piece.firstIndex(of: "=") else { return (String(piece), "") }
      return (String(piece[..<eq]), String(piece[piece.index(after: eq)...]))
    }
  }

  /// Percent-decodes once (RFC 3986): nil for a broken escape or bytes that are not UTF-8. A `+` stays a `+`.
  static func decode(_ value: String) -> String? {
    value.removingPercentEncoding
  }

  static func isDeploymentID(_ s: String) -> Bool {
    let lowerHex = Set("0123456789abcdef")
    return s.hasPrefix("dep_") && s.utf8.count == 36 && s.dropFirst(4).allSatisfy { lowerHex.contains($0) }
  }

  /// A public key: base64url without padding, exactly 43 characters.
  /// Bytes, not characters: a `Character` comparison is by canonical equivalence (the Kelvin sign equals "K").
  static func isGenesisKey(_ s: String) -> Bool {
    s.utf8.count == 43 && s.utf8.allSatisfy(isBase64URLByte)
  }

  static func isBase64URLByte(_ b: UInt8) -> Bool {
    (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x5F || b == 0x2D
  }

  /// `https://`, a host of lower case letters, digits, dots and hyphens, and an optional port of one to five digits; nothing else.
  static func isInvitationOrigin(_ s: String) -> Bool {
    guard s.hasPrefix("https://") else { return false }
    let rest = s.dropFirst("https://".count)
    let parts = rest.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let hostChars = Set("abcdefghijklmnopqrstuvwxyz0123456789.-")
    guard let host = parts.first, !host.isEmpty, host.allSatisfy({ hostChars.contains($0) }) else { return false }
    guard parts.count == 2 else { return true }
    let port = parts[1]
    return (1...5).contains(port.count) && port.allSatisfy { $0.isASCII && $0.isNumber }
  }

  /// Base64url without padding, 22 to 86 characters.
  static func isInviteToken(_ s: String) -> Bool {
    (22...86).contains(s.utf8.count) && s.utf8.allSatisfy(isBase64URLByte)
  }

  /// The origin of a typed https URL: the host lower-cased, a default port dropped; nil with user information, a port out of range
  /// or a host outside `[a-z0-9.-]`.
  static func typedOrigin(_ text: String) -> String? {
    let afterScheme = text.dropFirst("https://".count)
    let authority = afterScheme.prefix { !"/?#\\".contains($0) }
    guard !authority.contains("@") else { return nil }
    var host = Substring(authority)
    var port: Substring?
    if let colon = authority.lastIndex(of: ":") {
      host = authority[..<colon]
      port = authority[authority.index(after: colon)...]
    }
    let lowered = host.lowercased()
    var origin = "https://" + lowered
    if let port, !port.isEmpty {
      guard port.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(port), n <= 65535 else { return nil }
      if n != 443 { origin += ":\(n)" }
    }
    return isInvitationOrigin(origin) ? origin : nil
  }
}
