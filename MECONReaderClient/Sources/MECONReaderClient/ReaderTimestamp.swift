import Foundation

/// The contract's `Timestamp`: RFC 3339 / ISO-8601 in UTC, with or without fractional seconds.
public struct ReaderTimestamp: Codable, Sendable, Hashable {
  public var date: Date

  public init(_ date: Date) {
    self.date = date
  }

  public init(from decoder: Decoder) throws {
    let text = try decoder.singleValueContainer().decode(String.self)
    guard let date = Self.parse(text) else {
      throw DecodingError.dataCorrupted(.init(
        codingPath: decoder.codingPath, debugDescription: "not an ISO-8601 timestamp: \(text)"
      ))
    }
    self.date = date
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
  }

  public static func parse(_ text: String) -> Date? {
    if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
    return try? Date(text, strategy: Date.ISO8601FormatStyle())
  }
}
