import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum HTTPMethod: String, Sendable {
    case get = "GET"
    case post = "POST"
}

/// A fully built request. Header names are compared case-insensitively by
/// `header(_:)`; the stored dictionary keeps the casing it was given.
public struct HTTPRequest: Sendable, Equatable {
    public var method: HTTPMethod
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    /// Upper bound for the whole exchange (for a stream: until the response head).
    public var timeout: Duration

    public init(
        method: HTTPMethod, url: URL, headers: [String: String] = [:],
        body: Data? = nil, timeout: Duration = .seconds(30)
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

public struct HTTPResponse: Sendable, Equatable {
    public var status: Int
    /// Header names lowercased.
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        self.body = body
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// Request/response transport. Implementations must honour task cancellation
/// by throwing promptly (`CancellationError` or `URLError.cancelled`).
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// The head of a streaming response plus its body bytes as they arrive.
public struct HTTPStreamResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var bytes: AsyncThrowingStream<Data, Error>

    public init(status: Int, headers: [String: String] = [:], bytes: AsyncThrowingStream<Data, Error>) {
        self.status = status
        self.headers = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        self.bytes = bytes
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// Opens a long-lived byte stream (server-sent events).
public protocol EventStreamTransport: Sendable {
    func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse
}

/// Suspends for a duration. Injectable so backoff and timeouts are testable.
public protocol Sleeper: Sendable {
    func sleep(for duration: Duration) async throws
}

public struct SystemSleeper: Sleeper {
    public init() {}
    public func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

/// `URLSession` implementation of both transports. The session's cookie
/// storage carries the session cookie; this type adds no credential handling.
public final class URLSessionTransport: HTTPTransport, EventStreamTransport, Sendable {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.httpCookieAcceptPolicy = .always
            configuration.httpShouldSetCookies = true
            self.session = URLSession(configuration: configuration)
        }
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let (data, response) = try await session.data(for: Self.urlRequest(request))
        guard let http = response as? HTTPURLResponse else {
            throw ReaderAPIError.transport("response was not HTTP")
        }
        return HTTPResponse(status: http.statusCode, headers: Self.headers(http), body: data)
    }

    public func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        #if canImport(FoundationNetworking)
        throw ReaderAPIError.transport("streaming is not implemented for URLSession on this platform")
        #else
        let (bytes, response) = try await session.bytes(for: Self.urlRequest(request))
        guard let http = response as? HTTPURLResponse else {
            throw ReaderAPIError.transport("response was not HTTP")
        }
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                do {
                    var buffer = Data()
                    for try await byte in bytes {
                        buffer.append(byte)
                        // Hand over on line ends so frames are not held back.
                        if byte == 0x0A {
                            continuation.yield(buffer)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return HTTPStreamResponse(status: http.statusCode, headers: Self.headers(http), bytes: stream)
        #endif
    }

    private static func urlRequest(_ request: HTTPRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.httpBody = request.body
        let parts = request.timeout.components
        urlRequest.timeoutInterval = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        return urlRequest
    }

    private static func headers(_ response: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, let value = value as? String { result[key] = value }
        }
        return result
    }
}
