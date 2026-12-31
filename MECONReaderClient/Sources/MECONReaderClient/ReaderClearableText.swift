/// A text of a request that a null clears. The member left out changes nothing.
public enum ReaderClearableText: Codable, Sendable, Hashable {
  case set(String)
  case clear

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    self = container.decodeNil() ? .clear : try .set(container.decode(String.self))
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case let .set(text): try container.encode(text)
    case .clear: try container.encodeNil()
    }
  }
}
