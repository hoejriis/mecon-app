import Foundation

/// A JSON document value. Numbers are integers only: the discovery documents carry no fractions.
public enum JSONValue: Sendable, Equatable, Codable {
  case null
  case bool(Bool)
  case int(Int)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  public init(from decoder: any Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() {
      self = .null
    } else if let v = try? c.decode(Bool.self) {
      self = .bool(v)
    } else if let v = try? c.decode(Int.self) {
      self = .int(v)
    } else if let v = try? c.decode(String.self) {
      self = .string(v)
    } else if let v = try? c.decode([JSONValue].self) {
      self = .array(v)
    } else if let v = try? c.decode([String: JSONValue].self) {
      self = .object(v)
    } else {
      throw DecodingError.dataCorruptedError(in: c, debugDescription: "not an integer-only JSON value")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .null: try c.encodeNil()
    case let .bool(v): try c.encode(v)
    case let .int(v): try c.encode(v)
    case let .string(v): try c.encode(v)
    case let .array(v): try c.encode(v)
    case let .object(v): try c.encode(v)
    }
  }

  public subscript(key: String) -> JSONValue? {
    if case let .object(o) = self { return o[key] }
    return nil
  }

  public var stringValue: String? {
    if case let .string(v) = self { v } else { nil }
  }

  public var intValue: Int? {
    if case let .int(v) = self { v } else { nil }
  }

  public var arrayValue: [JSONValue]? {
    if case let .array(v) = self { v } else { nil }
  }

  public var objectValue: [String: JSONValue]? {
    if case let .object(v) = self { v } else { nil }
  }

  /// This object without one member (the signed payload of a document is the document without its signature).
  public func removing(_ key: String) -> JSONValue {
    guard case var .object(o) = self else { return self }
    o[key] = nil
    return .object(o)
  }

  /// RFC 8785 canonical form for the values this type can hold: members sorted by UTF-16 code units, no whitespace.
  public var canonicalString: String {
    var out = ""
    appendCanonical(to: &out)
    return out
  }

  public var canonicalBytes: [UInt8] {
    Array(canonicalString.utf8)
  }

  private func appendCanonical(to out: inout String) {
    switch self {
    case .null: out += "null"
    case let .bool(v): out += v ? "true" : "false"
    case let .int(v): out += String(v)
    case let .string(v): JSONValue.appendQuoted(v, to: &out)
    case let .array(items):
      out += "["
      for (i, item) in items.enumerated() {
        if i > 0 { out += "," }
        item.appendCanonical(to: &out)
      }
      out += "]"
    case let .object(members):
      out += "{"
      let keys = members.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
      for (i, key) in keys.enumerated() {
        if i > 0 { out += "," }
        JSONValue.appendQuoted(key, to: &out)
        out += ":"
        members[key]?.appendCanonical(to: &out)
      }
      out += "}"
    }
  }

  private static func appendQuoted(_ s: String, to out: inout String) {
    out += "\""
    for u in s.unicodeScalars {
      switch u {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\u{08}": out += "\\b"
      case "\u{0C}": out += "\\f"
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      default:
        if u.value < 0x20 {
          let hex = String(u.value, radix: 16)
          out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
        } else {
          out.unicodeScalars.append(u)
        }
      }
    }
    out += "\""
  }
}
