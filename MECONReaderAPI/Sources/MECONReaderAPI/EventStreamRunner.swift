import Foundation
import HTTPTypes
import MECONReaderClient
import OpenAPIRuntime

/// Holds what must survive a reconnect: the last event id and the server's retry hint.
actor StreamState {
  private(set) var lastEventID: String?
  private(set) var retryHint: Duration?
  private var parser = ServerSentEventParser()
  private var progressed = false

  private let limits: ResponseLimits

  init(lastEventID: String?, limits: ResponseLimits = ResponseLimits()) {
    self.lastEventID = lastEventID
    self.limits = limits
    parser = ServerSentEventParser(limits: limits)
  }

  func beginConnection() {
    parser = ServerSentEventParser(limits: limits); progressed = false
  }

  func feed(_ chunk: Data) throws -> [ServerSentEvent] {
    progressed = true
    let frames = try parser.feedChecked(chunk)
    if let ms = frames.last?.retryMilliseconds { retryHint = .milliseconds(ms) }
    return frames
  }

  func record(frameID: String?, envelope: EventEnvelope) {
    lastEventID = frameID ?? envelope.eventID
  }

  /// Whether the connection that just ended delivered bytes. Read once per connection: a
  /// failed open after it does not open a new connection, so the flag must not carry over.
  func takeProgress() -> Bool {
    defer { progressed = false }
    return progressed
  }
}

actor Activity {
  private var count = 0
  func bump() {
    count += 1
  }

  var value: Int {
    count
  }
}

/// Hands the generated client's request to `open`.
private struct StreamRequestTransport: ClientTransport {
  let open: @Sendable (HTTPMethod, URL, _ lastEventID: String?) async throws -> Void

  func send(_ request: HTTPTypes.HTTPRequest, body _: HTTPBody?, baseURL: URL, operationID: String) async throws
    -> (HTTPTypes.HTTPResponse, HTTPBody?) {
    guard let method = HTTPMethod(rawValue: request.method.rawValue) else { throw ReaderAPIError.unsupportedOperation(operationID) }
    try await open(method, request.url(under: baseURL), request.decodedHeader("Last-Event-ID"))
    var fields = HTTPFields()
    fields[.contentType] = "text/event-stream"
    return (HTTPTypes.HTTPResponse(status: .ok, headerFields: fields), HTTPBody())
  }
}

struct EventStreamRunner: Sendable {
  let transport: any EventStreamTransport
  let sleeper: any Sleeper
  let backoffSleeper: any Sleeper
  let builder: RequestBuilder
  let configuration: EventStreamConfiguration

  func run(resumeFrom: String?, yield: @escaping @Sendable (StreamUpdate) -> Void) async throws {
    let state = StreamState(lastEventID: resumeFrom, limits: configuration.limits)
    var failures = 0
    var wasLive = false
    while true {
      try Task.checkCancellation()
      let resumed = await state.lastEventID
      var reason: ReaderAPIError
      var extraDelay: Duration?
      do {
        let response = try await subscribe(lastEventID: resumed)
        yield(.connected(resumedFrom: resumed))
        await state.beginConnection()
        if try await consume(response, state: state, yield: yield) { return } // session_revoked
        // A cancelled consumer ends the byte stream too; that is not a lost connection.
        try Task.checkCancellation()
        reason = .transport("stream ended")
      } catch {
        let mapped = mapTransportError(error)
        // A request the system cancelled (not the consumer) is a lost connection.
        if mapped is CancellationError { try Task.checkCancellation() }
        let dropped = mapped is CancellationError ? ReaderAPIError.transport("request cancelled") : mapped
        guard let api = dropped as? ReaderAPIError else { throw dropped }
        switch api {
        case let .rateLimited(retryAfter, _):
          extraDelay = retryAfter.map { .seconds($0) }
        case .server, .timeout, .transport:
          break
        default:
          throw api // 401, 403, 404, 410, 422, decoding ...: reconnecting cannot help
        }
        reason = api
      }
      let progressed = await state.takeProgress()
      wasLive = wasLive || progressed
      failures = progressed ? 1 : failures + 1
      if failures > configuration.maxConsecutiveFailures, !wasLive { throw reason }
      var delay = await max(state.retryHint ?? configuration.initialBackoff, configuration.minimumBackoff)
      // Stops at the cap: after a live stream `failures` has no bound, and doubling past it would overflow.
      for _ in 1..<max(failures, 1) where delay < configuration.maxBackoff {
        delay *= configuration.backoffMultiplier
      }
      delay = min(delay, configuration.maxBackoff)
      if let extraDelay { delay = max(delay, extraDelay) }
      yield(.reconnecting(attempt: failures, delay: delay, reason: reason))
      try await backoffSleeper.sleep(for: delay)
    }
  }

  /// `GET /events` of the generated client, which builds the request. The stream itself is opened by `open`, and its bytes are read here:
  /// the generated client gets an empty body in their place.
  private func subscribe(lastEventID: String?) async throws -> HTTPStreamResponse {
    let opened = Captured<HTTPStreamResponse>()
    let transport = StreamRequestTransport { method, url, lastEventID in
      var headers = ["Accept": "text/event-stream", "Cache-Control": "no-cache"]
      // The header wins over the `cursor` query parameter when both are sent; send one.
      if let lastEventID { headers["Last-Event-ID"] = lastEventID }
      try await opened.set(open(HTTPRequest(method: method, url: url, headers: headers, timeout: configuration.connectTimeout)))
    }
    do {
      let client = Client(serverURL: builder.baseURL, transport: transport)
      _ = try await client.streamEvents(headers: .init(lastEventID: lastEventID))
    } catch {
      throw (error as? ClientError)?.underlyingError ?? error
    }
    guard let response = await opened.value else { throw ReaderAPIError.transport("no event stream") }
    return response
  }

  /// Opens the stream and reports it as an exchange whose duration ends at the response head.
  /// A status outside 2xx is thrown as its typed error.
  private func open(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
    let transport = self.transport
    let requestID = RequestID.make()
    var named = request
    named.headers[RequestID.header] = requestID
    let sent = named
    let path = ReaderAPIExchangeLog.path(of: sent.url, under: builder.baseURL)
    let start = ContinuousClock.now
    func report(status: Int?, duration: Duration, error: (any Error)?) {
      ReaderAPIExchangeLog.observer?(ReaderAPIExchange(
        method: sent.method, path: path, status: status, duration: duration,
        error: error as? ReaderAPIError, cancelled: error is CancellationError, requestID: requestID
      ))
    }
    let response: HTTPStreamResponse
    do {
      response = try await withTimeout(sent.timeout, sleeper: sleeper) { try await transport.openStream(sent) }
    } catch {
      report(status: nil, duration: ContinuousClock.now - start, error: mapTransportError(error))
      throw error
    }
    let duration = ContinuousClock.now - start
    guard (200..<300).contains(response.status) else {
      let error = await apiError(status: response.status, headers: response.headers, body: collect(response))
      report(status: response.status, duration: duration, error: error)
      throw error
    }
    report(status: response.status, duration: duration, error: nil)
    return response
  }

  private func collect(_ response: HTTPStreamResponse) async -> Data {
    var data = Data()
    do {
      for try await chunk in response.bytes {
        data.append(chunk)
        if data.count > 65536 { break }
      }
    } catch {}
    return data
  }

  /// Reads frames until the stream ends (false) or `session_revoked` arrives (true).
  private func consume(
    _ response: HTTPStreamResponse, state: StreamState,
    yield: @escaping @Sendable (StreamUpdate) -> Void
  ) async throws -> Bool {
    let activity = Activity()
    let idle = configuration.idleTimeout
    let firstByte = configuration.firstByteTimeout
    let sleeper = self.sleeper
    return try await withThrowingTaskGroup(of: Bool?.self) { group in
      group.addTask {
        for try await chunk in response.bytes {
          await activity.bump()
          for frame in try await state.feed(chunk) {
            let envelope: EventEnvelope
            do {
              envelope = try EventEnvelope(JSONDecoder().decode(Components.Schemas.EventEnvelope.self, from: Data(frame.data.utf8)))
            } catch let error as DecodingError {
              throw ReaderAPIError.decoding(ReaderAPIClient.describe(error))
            }
            await state.record(frameID: frame.id, envelope: envelope)
            yield(.envelope(envelope))
            if envelope.kind == .sessionRevoked { return true }
          }
        }
        return false
      }
      group.addTask {
        try await sleeper.sleep(for: firstByte)
        if await activity.value == 0 { throw ReaderAPIError.timeout }
        return nil // bytes arrived: the idle watchdog takes it from here
      }
      group.addTask {
        while true {
          let seen = await activity.value
          try await sleeper.sleep(for: idle)
          if await activity.value == seen { throw ReaderAPIError.timeout }
        }
      }
      defer { group.cancelAll() }
      while let result = try await group.next() {
        if let result { return result }
      }
      return false
    }
  }
}
