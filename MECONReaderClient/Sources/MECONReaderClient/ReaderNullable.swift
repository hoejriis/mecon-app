/// The value of a member that must be there and may be null. An absent member does not decode: only a member of an optional type may be absent.
public struct ReaderNullable<Value: Codable & Sendable & Hashable>: Codable, Sendable, Hashable {
  public var value: Value?

  public init(_ value: Value?) {
    self.value = value
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    value = container.decodeNil() ? nil : try container.decode(Value.self)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    if let value { try container.encode(value) } else { try container.encodeNil() }
  }
}
