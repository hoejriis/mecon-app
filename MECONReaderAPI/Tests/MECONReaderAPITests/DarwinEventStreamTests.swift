#if os(macOS)
  import Darwin
  import Foundation
  @testable import MECONReaderAPI
  import Testing

  // `URLSessionTransport.openStream` on Darwin (`URLSession.bytes(for:)` and the loop that hands lines over), the path the shipped
  // app uses, against a real HTTP connection on loopback. Each step waits for what the step before it sent, so a frame is split
  // where the test says and not where the socket happens to.

  private struct StreamTestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) {
      self.description = description
    }
  }

  /// An HTTP server on 127.0.0.1 and a free port that serves one connection, writing only what the test tells it to.
  private final class ScriptedServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private var peer: Int32 = -1

    init() throws {
      let fd = socket(AF_INET, SOCK_STREAM, 0)
      guard fd >= 0 else { throw StreamTestError("no socket: \(errno)") }
      var address = sockaddr_in()
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      address.sin_family = sa_family_t(AF_INET)
      address.sin_addr.s_addr = inet_addr("127.0.0.1")
      var length = socklen_t(MemoryLayout<sockaddr_in>.size)
      let listening = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && listen(fd, 1) == 0 && getsockname(fd, $0, &length) == 0 }
      }
      guard listening else {
        let failure = errno
        close(fd)
        throw StreamTestError("not listening: \(failure)")
      }
      listener = fd
      port = UInt16(bigEndian: address.sin_port)
      Self.limitWaits(on: fd)
    }

    deinit {
      if peer >= 0 { close(peer) }
      close(listener)
    }

    /// Takes the connection, reads the request and answers with the head of an event stream and `first` as the first chunk of its body.
    /// `URLSession.bytes(for:)` returns only once the first bytes of the body are there, not at the head. The Backend sends a frame or
    /// a heartbeat at once.
    func accept(first: String) async throws {
      try await onThread { [self] in
        peer = Darwin.accept(listener, nil, nil)
        guard peer >= 0 else { throw StreamTestError("no connection came: \(errno)") }
        Self.limitWaits(on: peer)
        var on: Int32 = 1
        setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var request = Data()
        while request.range(of: Data("\r\n\r\n".utf8)) == nil {
          var bytes = [UInt8](repeating: 0, count: 4096)
          let count = recv(peer, &bytes, bytes.count, 0)
          guard count > 0 else { throw StreamTestError("the request did not arrive whole") }
          request.append(contentsOf: bytes.prefix(count))
        }
        try write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
        try sendChunk(first)
      }
    }

    /// Sends `text` as one chunk of the body.
    func sendChunk(_ text: String) throws {
      try write(String(text.utf8.count, radix: 16) + "\r\n" + text + "\r\n")
    }

    /// Sends the last, empty chunk: the body is complete.
    func endBody() throws {
      try write("0\r\n\r\n")
    }

    /// Waits for the client to close the connection. False if it is still open after the wait, which is shorter than the request's own
    /// timeout (30 s): that one closes the connection too.
    func clientClosed() async throws -> Bool {
      try await onThread { [self] in
        var byte: UInt8 = 0
        let count = recv(peer, &byte, 1, 0)
        let failure = errno
        return count == 0 || (count < 0 && failure == ECONNRESET)
      }
    }

    private func write(_ text: String) throws {
      var rest = Data(text.utf8)
      while !rest.isEmpty {
        let count = rest.withUnsafeBytes { send(peer, $0.baseAddress, $0.count, 0) }
        guard count > 0 else { throw StreamTestError("could not send: \(errno)") }
        rest = Data(rest.dropFirst(count))
      }
    }

    private static func limitWaits(on fd: Int32) {
      var limit = timeval(tv_sec: 15, tv_usec: 0)
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Runs a blocking call off the cooperative threads.
    private func onThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
      try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread { continuation.resume(with: Result(catching: body)) }
      }
    }
  }

  /// A stream opened against a `ScriptedServer`, read by a task of its own that records every piece as it comes.
  private struct OpenStream {
    let server: ScriptedServer
    let response: HTTPStreamResponse
    let reader: Task<Void, Error>
    private let pieces = Lock<[Data]>([])

    init(first: String) async throws {
      let server = try ScriptedServer()
      let url = try unwrap(URL(string: "http://127.0.0.1:\(server.port)/events"))
      let transport = URLSessionTransport()
      async let opening = transport.openStream(HTTPRequest(method: .get, url: url, headers: ["Accept": "text/event-stream"]))
      try await server.accept(first: first)
      let response = try await opening
      self.server = server
      self.response = response
      reader = Task { [pieces] in
        for try await piece in response.bytes {
          pieces.with { $0.append(piece) }
        }
      }
    }

    var received: String {
      String(decoding: pieces.with { $0.reduce(Data(), +) }, as: UTF8.self)
    }

    var events: [ServerSentEvent] {
      var parser = ServerSentEventParser()
      return pieces.with { $0 }.flatMap { parser.feed($0) }
    }

    /// Waits, with the response still open, until what was received satisfies `condition`.
    func wait(for what: String, _ condition: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(15)
      while !condition() {
        guard ContinuousClock.now < deadline else { throw StreamTestError("never received \(what); got \(received.prefix(300).debugDescription)") }
        try await Task.sleep(for: .milliseconds(5))
      }
    }
  }

  @Suite(.serialized, .timeLimit(.minutes(1))) struct DarwinEventStreamTests {
    @Test func `events arrive in order while the response is open, however the frames are split`() async throws {
      let chunks = [
        ": heartbeat\n\nid: 1\nevent: message\ndata: {\"n\":", "1}\n\n",
        "id: 2\ndata: two\n\nid: 3\ndata: three\ndata: more\n\n",
        "id: 4\r\ndata: four\r", "\n\r\n",
        ": heartbeat\n\ndata: cut off"
      ]

      // A frame split in the middle of a line, after a heartbeat: its first lines are here before the rest is sent.
      let stream = try await OpenStream(first: chunks[0])
      defer { stream.reader.cancel() }
      expectEqual(stream.response.status, 200)
      expectEqual(stream.response.header("content-type"), "text/event-stream")
      try await stream.wait(for: "the first half of a frame") { stream.received.hasSuffix("event: message\n") }
      expectEqual(stream.events, [])
      try stream.server.sendChunk(chunks[1])
      try await stream.wait(for: "event 1") { stream.events.count == 1 }

      // Two frames in one chunk.
      try stream.server.sendChunk(chunks[2])
      try await stream.wait(for: "events 2 and 3") { stream.events.count == 3 }

      // CRLF line ends, one of them split between its two bytes.
      try stream.server.sendChunk(chunks[3])
      try await stream.wait(for: "the first line of event 4") { stream.received.hasSuffix("id: 4\r\n") }
      try stream.server.sendChunk(chunks[4])
      try await stream.wait(for: "event 4") { stream.events.count == 4 }

      // The body ends inside a line: those bytes are handed over too, and are no event.
      try stream.server.sendChunk(chunks[5])
      try stream.server.endBody()
      try await stream.reader.value

      expectEqual(stream.received, chunks.joined(), "every byte once, in order")
      expectEqual(stream.events.map(\.data), ["{\"n\":1}", "two", "three\nmore", "four"])
      expectEqual(stream.events.map(\.id), ["1", "2", "3", "4"])
      expectEqual(stream.events.map(\.event), ["message", nil, nil, nil])
    }

    @Test func `a long line is handed over in parts while the response is open`() async throws {
      let line = "data: " + String(repeating: "x", count: 20000)
      let stream = try await OpenStream(first: line)
      defer { stream.reader.cancel() }
      try await stream.wait(for: "a part of a line that has not ended") { stream.received.utf8.count == 16 * 1024 }
      try stream.server.sendChunk("\n\n")
      try stream.server.endBody()
      try await stream.reader.value
      expectEqual(stream.received, line + "\n\n")
      expectEqual(stream.events.count, 1)
    }

    @Test func `cancelling the consumer closes the connection`() async throws {
      let stream = try await OpenStream(first: "data: one\n\n")
      try await stream.wait(for: "the event") { stream.events.count == 1 }
      stream.reader.cancel()
      let closed = try await stream.server.clientClosed()
      expectTrue(closed, "the server saw the connection close")
    }
  }
#endif
