#if os(Linux)
  import Foundation
  import FoundationNetworking
  import Glibc
  @testable import MECONReaderAPI
  import Testing

  /// A loopback HTTP server that answers one connection at a time with the pieces it is given, each when `next` is called.
  private final class LoopbackServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private var peer: Int32 = -1

    init() throws {
      listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
      var address = sockaddr_in()
      address.sin_family = sa_family_t(AF_INET)
      address.sin_addr.s_addr = inet_addr("127.0.0.1")
      var length = socklen_t(MemoryLayout<sockaddr_in>.size)
      let fd = listener
      let bound = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && listen(fd, 4) == 0 && getsockname(fd, $0, &length) == 0 }
      }
      try #require(bound)
      port = UInt16(bigEndian: address.sin_port)
      var patience = timeval(tv_sec: 60, tv_usec: 0)
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit {
      close(listener)
    }

    var url: URL {
      URL(string: "http://127.0.0.1:\(port)/events")!
    }

    /// Takes the next connection and returns the request's head.
    func accept() async throws -> String {
      try await onThread { [self] in
        peer = Glibc.accept(listener, nil, nil)
        try #require(peer >= 0, "no connection came")
        var patience = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        var head = ""
        while !head.contains("\r\n\r\n") {
          let piece = read()
          if piece.isEmpty { break }
          head += piece
        }
        return head
      }
    }

    func write(_ text: String) {
      _ = text.withCString { send(peer, $0, strlen($0), Int32(MSG_NOSIGNAL)) }
    }

    /// Whether the client closed the connection, waiting for it.
    func closedByClient() async throws -> Bool {
      try await onThread { [self] in read().isEmpty && errno != EAGAIN }
    }

    func hangUp() {
      close(peer)
    }

    private func read() -> String {
      var bytes = [UInt8](repeating: 0, count: 4096)
      errno = 0
      let count = recv(peer, &bytes, bytes.count, 0)
      return String(decoding: bytes.prefix(max(count, 0)), as: UTF8.self)
    }

    private func onThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
      try await withCheckedThrowingContinuation { waiting in
        Thread.detachNewThread { waiting.resume(with: Result(catching: body)) }
      }
    }
  }

  /// What `URLSessionTransport` does itself on Linux, where Foundation does not: streaming, and cookies from a lower-case header.
  private struct UnwritableStore: SessionCookieStore {
    struct Full: Error {}
    func load() throws -> SessionCookie? {
      nil
    }

    func save(_ cookie: SessionCookie) throws {
      throw Full()
    }

    func clear() throws {}
  }

  @Suite(.serialized, .timeLimit(.minutes(1))) struct LinuxTransportTests {
    private static let head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n"

    @Test func `a stream hands over its head and each piece while the response is still open`() async throws {
      let server = try LoopbackServer()
      let transport = URLSessionTransport()
      async let opening = transport.openStream(HTTPRequest(method: .get, url: server.url, headers: ["Accept": "text/event-stream"]))
      let request = try await server.accept()
      expectTrue(request.contains("Accept: text/event-stream"))
      server.write(Self.head + "\r\n")
      let response = try await opening
      expectEqual(response.status, 200)
      expectEqual(response.header("content-type"), "text/event-stream")
      var pieces = response.bytes.makeAsyncIterator()
      server.write("5\r\none\n\n\r\n")
      let first = try await pieces.next()
      expectEqual(first, Data("one\n\n".utf8))
      server.write("5\r\ntwo\n\n\r\n")
      let second = try await pieces.next()
      expectEqual(second, Data("two\n\n".utf8))
      server.write("0\r\n\r\n")
      let end = try await pieces.next()
      expectNil(end)
      server.hangUp()
    }

    @Test func `leaving a stream closes its connection`() async throws {
      let server = try LoopbackServer()
      let transport = URLSessionTransport()
      async let opening = transport.openStream(HTTPRequest(method: .get, url: server.url))
      _ = try await server.accept()
      server.write(Self.head + "\r\n")
      let response = try await opening
      let reader = Task { for try await _ in response.bytes {} }
      reader.cancel()
      let closed = try await server.closedByClient()
      expectTrue(closed)
      server.hangUp()
    }

    @Test func `cancelling before the head ends the call`() async throws {
      let server = try LoopbackServer()
      let transport = URLSessionTransport()
      let url = server.url
      let opening = Task { try await transport.openStream(HTTPRequest(method: .get, url: url)) }
      _ = try await server.accept()
      opening.cancel()
      await #expect(throws: (any Error).self) { _ = try await opening.value }
      server.hangUp()
    }

    @Test func `a caller cancelled before it opens a stream gets an error, not a wait`() async throws {
      let server = try LoopbackServer()
      let transport = URLSessionTransport()
      let url = server.url
      // Many times: the request can end before or after the caller starts to wait, and only one of the two orders was wrong.
      for _ in 0..<200 {
        let opening = Task {
          while !Task.isCancelled {
            await Task.yield()
          }
          return try await transport.openStream(HTTPRequest(method: .get, url: url))
        }
        opening.cancel()
        await #expect(throws: URLError.self) { _ = try await opening.value }
      }
    }

    @Test func `a cookie that cannot be stored closes the stream`() async throws {
      let server = try LoopbackServer()
      let transport = URLSessionTransport(cookieStore: UnwritableStore())
      let url = server.url
      let opening = Task { try await transport.openStream(HTTPRequest(method: .get, url: url)) }
      _ = try await server.accept()
      server.write(Self.head + "set-cookie: \(SessionCookie.name)=synthetic; HttpOnly; Path=/; Secure\r\n\r\n")
      await #expect(throws: UnwritableStore.Full.self) { _ = try await opening.value }
      let closed = try await server.closedByClient()
      expectTrue(closed)
      server.hangUp()
    }

    @Test func `a redirect on the stream is not followed`() async throws {
      let server = try LoopbackServer()
      let transport = URLSessionTransport()
      async let opening = transport.openStream(HTTPRequest(method: .get, url: server.url))
      _ = try await server.accept()
      server.write("HTTP/1.1 302 Found\r\nlocation: \(server.url.absoluteString)/elsewhere\r\ncontent-length: 0\r\n\r\n")
      let response = try await opening
      expectEqual(response.status, 302)
      server.hangUp()
    }

    @Test(arguments: ["set-cookie", "Set-Cookie"])
    func `the session cookie is kept, stored and sent on the stream, whatever the case of its header`(name: String) async throws {
      let server = try LoopbackServer()
      let store = InMemorySessionCookieStore()
      let transport = URLSessionTransport(cookieStore: store)
      async let sending = transport.send(HTTPRequest(method: .get, url: server.url))
      _ = try await server.accept()
      server.write("HTTP/1.1 200 OK\r\n\(name): \(SessionCookie.name)=synthetic; HttpOnly; Path=/; SameSite=lax; Secure\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}")
      _ = try await sending
      server.hangUp()
      try expectEqual(store.load()?.value, "synthetic")
      async let opening = transport.openStream(HTTPRequest(method: .get, url: server.url))
      let request = try await server.accept()
      expectTrue(request.contains("Cookie: \(SessionCookie.name)=synthetic"), "the stream carries the cookie")
      server.write(Self.head + "\r\n0\r\n\r\n")
      _ = try await opening
      server.hangUp()
    }
  }
#endif
