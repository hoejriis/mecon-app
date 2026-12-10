import Foundation

/// A JSON document value. The discovery documents carry integers only and decoding refuses a fraction; `double` exists so the RFC 8785 number
/// rules can be exercised (a value built in code) and is never produced by decoding.
public enum JSONValue: Sendable, Equatable, Codable {
  case null
  case bool(Bool)
  case int(Int)
  case double(Double)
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
    case let .double(v): try c.encode(v)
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

  /// RFC 8785 canonical form (see `JCS`).
  public var canonicalString: String {
    JCS.canonicalize(self)
  }

  public var canonicalBytes: [UInt8] {
    Array(canonicalString.utf8)
  }
}
