/// Checks a document against the constraints of the contract's JSON schemas. Returns the problems found; empty means valid.
public enum DiscoveryDocumentValidator {
  public static func catalogueIssues(_ doc: JSONValue) -> [String] {
    var p = Problems()
    guard let o = doc.objectValue else { return ["not an object"] }
    p.exactKeys(
      o,
      required: ["contract", "deployment_id", "form", "genesis_key", "root_key", "root_chain", "version", "issued_at", "expires_at", "endpoints", "revoked_instances", "signature"],
      allowed: nil
    )
    p.contract(o["contract"], "contract")
    p.deploymentId(o["deployment_id"], "deployment_id")
    p.oneOf(o["form"], ["public", "full"], "form")
    for k in ["genesis_key", "root_key"] {
      p.publicKey(o[k], k)
    }
    if let chain = o["root_chain"]?.arrayValue {
      if chain.count > 16 { p.add("root_chain has more than 16 links") }
      for link in chain {
        guard let l = link.objectValue else { p.add("a root_chain link is not an object"); continue }
        p.exactKeys(l, required: ["from", "to", "signature"], allowed: nil)
        p.publicKey(l["from"], "link.from")
        p.publicKey(l["to"], "link.to")
        p.nonEmpty(l["signature"], "link.signature")
      }
    } else if o["root_chain"] != nil { p.add("root_chain is not an array") }
    p.integer(o["version"], atLeast: 1, "version")
    p.integer(o["issued_at"], atLeast: 0, "issued_at")
    p.integer(o["expires_at"], atLeast: 1, "expires_at")
    if let list = o["endpoints"]?.arrayValue {
      if list.isEmpty || list.count > 8 { p.add("endpoints must hold 1 to 8 entries") }
      for e in list {
        endpointIssues(e, &p)
      }
    } else if o["endpoints"] != nil { p.add("endpoints is not an array") }
    if let revoked = o["revoked_instances"]?.arrayValue {
      for r in revoked {
        p.instanceId(r, "revoked_instances item")
      }
    } else if o["revoked_instances"] != nil { p.add("revoked_instances is not an array") }
    p.nonEmpty(o["signature"], "signature")
    return p.items
  }

  private static func endpointIssues(_ e: JSONValue, _ p: inout Problems) {
    guard let o = e.objectValue else { p.add("an endpoint is not an object"); return }
    p.exactKeys(o, required: ["id", "kind", "instance_id", "instance_key", "origin", "tls"], allowed: ["rtt_hint_ms"])
    if let id = o["id"]?.stringValue {
      let chars = Array(id)
      let ok = (1...63).contains(chars.count) && chars[0].isLowerAlnum && chars.allSatisfy { $0.isLowerAlnum || $0 == "-" }
      if !ok { p.add("endpoint id \(id) does not match its pattern") }
    } else { p.add("endpoint id is missing") }
    p.oneOf(o["kind"], ["local", "cloud", "proxy"], "kind")
    p.instanceId(o["instance_id"], "instance_id")
    p.publicKey(o["instance_key"], "instance_key")
    if let origin = o["origin"]?.stringValue {
      if !isPlainHTTPSOrigin(origin) { p.add("origin \(origin) is not scheme, host and optional port only") }
    } else { p.add("origin is missing") }
    if let tls = o["tls"]?.objectValue {
      switch tls["mode"]?.stringValue {
      case "public_ca": p.exactKeys(tls, required: ["mode"], allowed: nil)
      case "pinned_spki":
        p.exactKeys(tls, required: ["mode", "pins"], allowed: nil)
        if let pins = tls["pins"]?.arrayValue, !(1...4).contains(pins.count) || pins.contains(where: { ($0.stringValue ?? "").isEmpty }) { p.add("pins must be 1 to 4 non-empty strings") }
      default: p.add("tls mode is not public_ca or pinned_spki")
      }
    } else { p.add("tls is missing") }
    if let hint = o["rtt_hint_ms"] { p.integer(hint, atLeast: 0, "rtt_hint_ms") }
  }

  public static func identityIssues(_ doc: JSONValue) -> [String] {
    var p = Problems()
    guard let o = doc.objectValue else { return ["not an object"] }
    p.exactKeys(o, required: ["contract", "deployment_id", "instance_id", "host", "nonce", "authz_age_s", "id_scope", "catalogue_version", "signature"], allowed: nil)
    p.contract(o["contract"], "contract")
    p.deploymentId(o["deployment_id"], "deployment_id")
    p.instanceId(o["instance_id"], "instance_id")
    p.nonEmpty(o["host"], "host")
    if let n = o["nonce"]?.stringValue {
      if !(8...64).contains(n.count) || !n.allSatisfy(\.isTokenChar) { p.add("nonce does not match its pattern") }
    } else { p.add("nonce is missing") }
    p.integer(o["authz_age_s"], atLeast: 0, "authz_age_s")
    p.integer(o["catalogue_version"], atLeast: 1, "catalogue_version")
    p.oneOf(o["id_scope"], ["deployment", "instance"], "id_scope")
    p.nonEmpty(o["signature"], "signature")
    return p.items
  }

  /// The grant document, or the three bodies of the exchange (`grant`, `grant_request`, `exchange_request`).
  public static func grantBundleIssues(_ doc: JSONValue) -> [String] {
    var p = Problems()
    guard let o = doc.objectValue else { return ["not an object"] }
    p.exactKeys(o, required: ["grant", "grant_request", "exchange_request", "exchange_answer"], allowed: nil)
    if let g = o["grant"] { grantIssues(g, &p) }
    if let r = o["grant_request"]?.objectValue {
      p.exactKeys(r, required: ["audience_instance_id"], allowed: nil)
      p.instanceId(r["audience_instance_id"], "audience_instance_id")
    }
    if let x = o["exchange_request"]?.objectValue {
      p.exactKeys(x, required: ["grant"], allowed: nil)
      if let g = x["grant"] { grantIssues(g, &p) }
    }
    if let a = o["exchange_answer"]?.objectValue {
      p.exactKeys(a, required: ["expires"], allowed: nil)
      p.integer(a["expires"], atLeast: 1, "expires")
    }
    return p.items
  }

  private static func grantIssues(_ g: JSONValue, _ p: inout Problems) {
    guard let o = g.objectValue else { p.add("a grant is not an object"); return }
    p.exactKeys(o, required: ["iss", "aud", "user", "jti", "exp", "session_exp", "deployment_id", "signature"], allowed: nil)
    p.instanceId(o["iss"], "iss")
    p.instanceId(o["aud"], "aud")
    for k in ["user", "jti"] {
      if let s = o[k]?.stringValue, !(1...128).contains(s.count) { p.add("\(k) must be 1 to 128 characters") } else if o[k] != nil, o[k]?.stringValue == nil { p.add("\(k) is not a string") }
    }
    p.integer(o["exp"], atLeast: nil, "exp")
    p.integer(o["session_exp"], atLeast: nil, "session_exp")
    p.deploymentId(o["deployment_id"], "deployment_id")
    p.nonEmpty(o["signature"], "signature")
  }

  public static func handoffIssues(_ doc: JSONValue) -> [String] {
    var p = Problems()
    guard let o = doc.objectValue else { return ["not an object"] }
    p.exactKeys(o, required: ["contract", "deployment_id", "from", "to", "drafts", "attempts"], allowed: nil)
    p.contract(o["contract"], "contract")
    p.deploymentId(o["deployment_id"], "deployment_id")
    for k in ["from", "to"] where o[k]?.stringValue == nil {
      p.add("\(k) is missing")
    }
    if let drafts = o["drafts"]?.arrayValue {
      for d in drafts {
        guard let dd = d.objectValue else { p.add("a draft is not an object"); continue }
        p.exactKeys(dd, required: ["id", "text"], allowed: nil)
        p.nonEmpty(dd["id"], "draft id")
        if dd["text"]?.stringValue == nil { p.add("draft text is not a string") }
      }
    } else { p.add("drafts is not an array") }
    if let attempts = o["attempts"]?.objectValue {
      for (_, a) in attempts {
        guard let ao = a.objectValue else { p.add("an attempt is not an object"); continue }
        p.exactKeys(ao, required: ["state", "instance"], allowed: nil)
        p.oneOf(ao["state"], ["posting", "waiting", "ambiguous", "accepted", "rejected"], "attempt state")
        if ao["instance"]?.stringValue == nil { p.add("attempt instance is not a string") }
      }
    } else { p.add("attempts is not an object") }
    return p.items
  }

  /// `https://` host with an optional port, nothing else.
  static func isPlainHTTPSOrigin(_ origin: String) -> Bool {
    guard origin.hasPrefix("https://") else { return false }
    let rest = origin.dropFirst("https://".count)
    let parts = rest.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    guard let host = parts.first, !host.isEmpty, host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return false }
    if parts.count == 2 { return (1...5).contains(parts[1].count) && parts[1].allSatisfy(\.isASCIIDigit) }
    return true
  }

  private struct Problems {
    var items: [String] = []
    mutating func add(_ s: String) {
      items.append(s)
    }

    mutating func exactKeys(_ o: [String: JSONValue], required: [String], allowed: [String]?) {
      for k in required where o[k] == nil {
        add("missing member \(k)")
      }
      let known = Set(required + (allowed ?? []))
      for k in o.keys where !known.contains(k) {
        add("unexpected member \(k)")
      }
    }

    mutating func contract(_ v: JSONValue?, _ name: String) {
      guard let s = v?.stringValue, s.hasPrefix("mecon-endpoint-discovery/") else { return add("\(name) is not a contract id") }
      let rest = s.dropFirst("mecon-endpoint-discovery/".count)
      let pieces = rest.components(separatedBy: "-draft.")
      let semver = pieces[0].split(separator: ".", omittingEmptySubsequences: false)
      let ok = (pieces.count == 1 || (pieces.count == 2 && !pieces[1].isEmpty && pieces[1].allSatisfy(\.isASCIIDigit)))
        && semver.count == 3 && semver.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }
      if !ok { add("\(name) is not a contract id") }
    }

    mutating func deploymentId(_ v: JSONValue?, _ name: String) {
      guard let s = v?.stringValue, s.hasPrefix("dep_"), s.count == 36, s.dropFirst(4).allSatisfy({ "0123456789abcdef".contains($0) }) else { return add("\(name) is not a Deployment id") }
    }

    mutating func publicKey(_ v: JSONValue?, _ name: String) {
      guard let s = v?.stringValue, s.count == 43, s.allSatisfy(\.isTokenChar) else { return add("\(name) is not a public key") }
    }

    mutating func instanceId(_ v: JSONValue?, _ name: String) {
      guard let s = v?.stringValue, (1...64).contains(s.count), s.allSatisfy(\.isTokenChar) else { return add("\(name) is not an instance id") }
    }

    mutating func oneOf(_ v: JSONValue?, _ values: [String], _ name: String) {
      guard let s = v?.stringValue, values.contains(s) else { return add("\(name) is not one of \(values)") }
    }

    mutating func nonEmpty(_ v: JSONValue?, _ name: String) {
      guard let s = v?.stringValue, !s.isEmpty else { return add("\(name) is missing or empty") }
    }

    mutating func integer(_ v: JSONValue?, atLeast: Int?, _ name: String) {
      guard let n = v?.intValue else { return add("\(name) is not an integer") }
      if let m = atLeast, n < m { add("\(name) is below \(m)") }
    }
  }
}

extension Character {
  var isTokenChar: Bool {
    isASCII && (isLetter || isNumber || self == "_" || self == "-")
  }

  var isLowerAlnum: Bool {
    isASCII && ((self >= "a" && self <= "z") || isNumber)
  }
}
