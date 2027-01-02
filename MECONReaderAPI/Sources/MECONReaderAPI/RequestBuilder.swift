import Foundation
import MECONReaderClient
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// What every request to one Reader API has in common. The generated client builds the requests themselves. Pure and `Sendable`.
struct RequestBuilder: Sendable {
  var baseURL: URL
  /// Value of the `Origin` header sent with state-changing requests.
  var origin: String
  var timeout: Duration

  static let jsonHeaders = ["Accept": "application/json"]

  static func checkPage(cursor: String?, limit: Int?) throws {
    guard (cursor?.count ?? 0) <= 512 else { throw ReaderAPIError.invalidArgument("cursor longer than 512") }
    guard limit.map((1...200).contains) ?? true else { throw ReaderAPIError.invalidArgument("limit must be 1...200") }
  }
}

/// Maps whatever a transport throws to the typed error (cancellation stays cancellation).
func mapTransportError(_ error: Error) -> Error {
  if error is CancellationError || error is ReaderAPIError { return error }
  if let urlError = error as? URLError {
    switch urlError.code {
    case .cancelled: return CancellationError()
    case .timedOut: return ReaderAPIError.timeout
    default: return ReaderAPIError.transport("\(urlError.code.rawValue): \(urlError.localizedDescription)")
    }
  }
  return ReaderAPIError.transport(String(describing: error))
}

/// The contract's `Error` body, decoded with the generated type; nil for a body that is not one.
func errorBody(_ body: Data) -> APIErrorBody? {
  (try? JSONDecoder().decode(Components.Schemas._Error.self, from: body)).map(APIErrorBody.init)
}

func apiError(for response: HTTPResponse) -> ReaderAPIError {
  apiError(status: response.status, headers: response.headers, body: response.body)
}

func apiError(status: Int, headers: [String: String], body: Data) -> ReaderAPIError {
  let parsed = errorBody(body)
  switch status {
  case 401: return .unauthenticated(parsed)
  case 403: return .forbidden(parsed)
  case 404: return .notFound(parsed)
  case 409: return .conflict(parsed)
  case 410: return .gone(parsed)
  case 422:
    if parsed?.code == "over_budget" {
      let refusal = try? JSONDecoder().decode(Components.Schemas.SendRefusal.self, from: body)
      return .overBudget(budget: refusal?.budget.flatMap { try? SendBudget($0) }, usedBytes: refusal?.usedBytes, parsed)
    }
    return .invalidRequest(parsed)
  case 429:
    // The contract declares an integer number of seconds.
    let seconds = headers["retry-after"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    return .rateLimited(retryAfter: seconds.map(TimeInterval.init), parsed)
  case 500...599: return .server(status: status, parsed)
  default: return .unexpectedStatus(status, parsed)
  }
}

private enum Race<V: Sendable>: Sendable { case value(V), timedOut }

func withTimeout<T: Sendable>(
  _ duration: Duration, sleeper: any Sleeper,
  _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
  try await withThrowingTaskGroup(of: Race<T>.self) { group in
    group.addTask { try await .value(operation()) }
    group.addTask { try await sleeper.sleep(for: duration); return .timedOut }
    defer { group.cancelAll() }
    guard let first = try await group.next() else { throw ReaderAPIError.timeout }
    switch first {
    case let .value(value): return value
    case .timedOut: throw ReaderAPIError.timeout
    }
  }
}
