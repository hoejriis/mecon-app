import Foundation
import HTTPTypes
import MECONReaderClient
import OpenAPIRuntime

/// A model of this package made from what the generated client decoded. `init(_:)` checks what the generated types do not: patterns, bounds and
/// conditions between members. Decoding one from JSON goes through the generated type too, so there is no second description of the wire.
public protocol ReaderAPIAnswer: Decodable, Sendable, Equatable {
  associatedtype Answer: Decodable & Sendable
  init(_ answer: Answer) throws
}

public extension ReaderAPIAnswer {
  init(from decoder: Decoder) throws {
    try self.init(Answer(from: decoder))
  }
}

/// Refuses an answer the generated type takes and the contract does not allow.
func check(_ allowed: Bool, _ message: String) throws {
  guard allowed else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: message)) }
}

/// The app's name for a value of a closed enum of the contract.
func same<Value: RawRepresentable>(_ value: some RawRepresentable<String>) throws -> Value where Value.RawValue == String {
  guard let same = Value(rawValue: value.rawValue) else {
    throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "\(Value.self) has no \(value.rawValue)"))
  }
  return same
}

func isLowerHex(_ text: String) -> Bool {
  text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

extension ReaderAPIClient {
  /// One call of the generated client that needs no CSRF token: every read, and the two posts of a sign-in. The generated client builds the
  /// request and decodes the answer. Everything else (timeout, size cap, exchange log, the status mapping to `ReaderAPIError`) is `exchange`, so
  /// the generated code only ever sees a 2xx.
  func read<Answer: Sendable, Model>(_ model: (Answer) throws -> Model, _ call: @Sendable (Client) async throws -> Answer) async throws -> Model {
    // Sorted keys, so a repeated send is byte for byte the same body.
    let configuration = Configuration(jsonEncodingOptions: .sortedKeys)
    let client = Client(serverURL: builder.baseURL, configuration: configuration, transport: ExchangeTransport(builder: builder) { try await self.exchange($0) })
    do {
      return try await model(call(client))
    } catch {
      // The generated client wraps what its transport and its decoding throw. What it says of a 2xx the contract does not have, it does not wrap.
      switch (error as? ClientError)?.underlyingError ?? error {
      case let error as ReaderAPIError: throw error
      case let error as CancellationError: throw error
      case let error as DecodingError: throw ReaderAPIError.decoding(Self.describe(error))
      case let other: throw ReaderAPIError.decoding(String(describing: other))
      }
    }
  }
}

/// The package's own exchange as the generated client's transport.
private struct ExchangeTransport: ClientTransport {
  let builder: RequestBuilder
  let exchange: @Sendable (HTTPRequest) async throws -> HTTPResponse

  func send(_ request: HTTPTypes.HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws
    -> (HTTPTypes.HTTPResponse, HTTPBody?) {
    guard let method = HTTPMethod(rawValue: request.method.rawValue) else { throw ReaderAPIError.unsupportedOperation(operationID) }
    var headers = RequestBuilder.jsonHeaders
    for name in ["X-CSRF-Token", "Idempotency-Key"] {
      headers[name] = request.decodedHeader(name)
    }
    if method != .get { headers["Origin"] = builder.origin }
    var data: Data?
    if let body {
      data = try await Data(collecting: body, upTo: .max)
      headers["Content-Type"] = "application/json"
    }
    let url = try request.url(under: baseURL)
    let answer = try await exchange(HTTPRequest(method: method, url: url, headers: headers, body: data, timeout: builder.timeout))
    // The generated client checks every header the contract declares, such as `Cache-Control: no-store`; only the content type says how to read the body.
    var fields = HTTPFields()
    fields[.contentType] = answer.header("Content-Type")
    return (HTTPTypes.HTTPResponse(status: .init(code: answer.status), headerFields: fields), HTTPBody(answer.body))
  }
}

extension HTTPTypes.HTTPRequest {
  /// Where the generated client's request goes: its path under the base URL.
  func url(under baseURL: URL) throws -> URL {
    var base = baseURL.absoluteString
    while base.hasSuffix("/") {
      base.removeLast()
    }
    guard let url = URL(string: base + (path ?? "")) else { throw ReaderAPIError.invalidArgument("could not build URL") }
    return url
  }

  /// A header's value as it was given: the generated client percent-encodes it as it does a path's, and the Backend compares it as given.
  func decodedHeader(_ name: String) -> String? {
    HTTPField.Name(name).flatMap { headerFields[$0]?.removingPercentEncoding }
  }
}

/// What a transport saw, for the caller of the generated client to read after the call.
actor Captured<Value: Sendable> {
  private(set) var value: Value?
  func set(_ value: Value) {
    self.value = value
  }
}
