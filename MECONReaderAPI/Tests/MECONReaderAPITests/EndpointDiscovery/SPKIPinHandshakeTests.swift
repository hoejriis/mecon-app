import Foundation
@testable import MECONReaderAPI
import Testing

/// The delegate's decision as a pure function. A mismatch must refuse, not fall back to the system store: with a self-signed certificate
/// both refuse, so the handshake tests below cannot tell them apart.
@Suite(.timeLimit(.minutes(1))) struct PinDecisionTests {
  @Test func `no pin leaves it to the system store; a listed pin accepts; anything else is refused`() {
    expectEqual(EndpointSessionDelegate.decide(listed: [], presented: nil), .systemTrust)
    expectEqual(EndpointSessionDelegate.decide(listed: [], presented: "p1"), .systemTrust)
    expectEqual(EndpointSessionDelegate.decide(listed: ["p1"], presented: "p1"), .accept)
    expectEqual(EndpointSessionDelegate.decide(listed: ["p0", "p1"], presented: "p1"), .accept)
    expectEqual(EndpointSessionDelegate.decide(listed: ["p1"], presented: "p2"), .refuse, "a mismatch never falls back to the system store")
    expectEqual(EndpointSessionDelegate.decide(listed: ["p1"], presented: nil), .refuse, "an unreadable leaf key is refused")
  }
}

#if os(macOS) && canImport(Network) && canImport(CryptoKit)
  import CryptoKit
  import Network
  import Security

  // The pinning delegate of `URLSessionEndpointTransport` through a real TLS handshake on loopback. The server's key and self-signed
  // certificate are made at test time with the system `openssl` in a temporary folder and deleted afterwards; no key is committed.
  // macOS only: the iOS simulator cannot start a process, and Linux has no Security framework (a pinned endpoint is refused there).

  /// A key and self-signed certificate for 127.0.0.1, made fresh, with the identity imported into memory only (never a keychain).
  struct ThrowawayTLSIdentity {
    let identity: SecIdentity
    /// The SHA-256 of the DER SubjectPublicKeyInfo as `openssl` wrote it, base64url: computed apart from the package's own code.
    let pin: String

    static let openssl = "/usr/bin/openssl"

    /// `SecPKCS12Import` occasionally answers `errSecSuccess` with no identity item inside the
    /// test process (never in a standalone loop of the same steps), so a fresh key is made up to
    /// `attempts` times before the setup fails.
    static func make(attempts: Int = 5) throws -> ThrowawayTLSIdentity {
      var lastError: Error?
      for _ in 0..<attempts {
        do {
          return try makeOnce()
        } catch let error as SetupError where error.retryable {
          lastError = error
        }
      }
      throw lastError ?? SetupError("PKCS#12 import made no attempt")
    }

    private static func makeOnce() throws -> ThrowawayTLSIdentity {
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tls-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dir) }
      func path(_ name: String) -> String {
        dir.appendingPathComponent(name).path
      }
      try run(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", path("key.pem")])
      try run(["req", "-new", "-x509", "-sha256", "-days", "1", "-key", path("key.pem"), "-subj", "/CN=127.0.0.1", "-out", path("cert.pem")])
      try run(["ec", "-in", path("key.pem"), "-pubout", "-outform", "DER", "-out", path("spki.der")])
      try run([
        "pkcs12", "-export", "-inkey", path("key.pem"), "-in", path("cert.pem"), "-out", path("id.p12"), "-passout", "pass:throwaway",
        "-certpbe", "PBE-SHA1-3DES", "-keypbe", "PBE-SHA1-3DES", "-macalg", "sha1"
      ])
      let spki = try Data(contentsOf: URL(fileURLWithPath: path("spki.der")))
      let p12 = try Data(contentsOf: URL(fileURLWithPath: path("id.p12")))
      let options: [String: Any] = [kSecImportExportPassphrase as String: "throwaway", kSecImportToMemoryOnly as String: true]
      var items: CFArray?
      let status = SecPKCS12Import(p12 as CFData, options as CFDictionary, &items)
      guard status == errSecSuccess else { throw SetupError("PKCS#12 import failed: \(status)") }
      let imported = (items as? [[String: Any]]) ?? []
      guard let found = imported.first?[kSecImportItemIdentity as String] else {
        let keys = imported.first.map { $0.keys.sorted().joined(separator: ",") } ?? "none"
        throw SetupError("PKCS#12 import gave no identity: \(imported.count) item(s), keys \(keys)", retryable: true)
      }
      // swiftlint:disable:next force_cast
      let identity = found as! SecIdentity
      let pin = Data(CryptoKit.SHA256.hash(data: spki)).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
      return ThrowawayTLSIdentity(identity: identity, pin: pin)
    }

    private static func run(_ arguments: [String]) throws {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: openssl)
      process.arguments = arguments
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { throw SetupError("openssl \(arguments[0]) exited \(process.terminationStatus)") }
    }
  }

  struct SetupError: Error, CustomStringConvertible {
    let description: String
    let retryable: Bool
    init(_ description: String, retryable: Bool = false) {
      self.description = description
      self.retryable = retryable
    }
  }

  /// A one-route HTTPS server on 127.0.0.1 and a free port: every request gets 200 and `{}`. It counts connections opened and requests
  /// that arrived, which only happens after a completed handshake.
  final class LoopbackTLSServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-tls")
    let connections = Lock(0)
    let requests = Lock(0)

    init(identity: SecIdentity) throws {
      let tls = NWProtocolTLS.Options()
      guard let secIdentity = sec_identity_create(identity) else { throw SetupError("sec_identity_create failed") }
      sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
      let parameters = NWParameters(tls: tls)
      parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
      listener = try NWListener(using: parameters)
    }

    /// Starts and returns the port, or throws if the listener is not ready within five seconds.
    func start() async throws -> UInt16 {
      let ready = Lock<CheckedContinuation<UInt16, Error>?>(nil)
      listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
      return try await withCheckedThrowingContinuation { continuation in
        ready.with { $0 = continuation }
        let finish: @Sendable (Result<UInt16, Error>) -> Void = { result in
          ready.with { c in
            c?.resume(with: result)
            c = nil
          }
        }
        listener.stateUpdateHandler = { [listener] state in
          switch state {
          case .ready:
            if let port = listener.port?.rawValue { finish(.success(port)) } else { finish(.failure(SetupError("no port"))) }
          case let .failed(error):
            finish(.failure(error))
          default:
            break
          }
        }
        listener.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { finish(.failure(SetupError("listener not ready in 5 s"))) }
      }
    }

    func stop() {
      listener.cancel()
    }

    private func serve(_ connection: NWConnection) {
      connections.with { $0 += 1 }
      connection.start(queue: queue)
      receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
        guard let self else { return }
        var buffer = buffer
        if let data { buffer.append(data) }
        if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
          requests.with { $0 += 1 }
          let answer = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
          connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
        } else if complete || error != nil {
          connection.cancel()
        } else {
          receive(connection, buffer: buffer)
        }
      }
    }
  }

  @Suite(
    .serialized, .timeLimit(.minutes(1)),
    .enabled(if: FileManager.default.isExecutableFile(atPath: ThrowawayTLSIdentity.openssl), "needs /usr/bin/openssl to make a throwaway certificate")
  )
  struct SPKIPinHandshakeTests {
    private func run(pins: @escaping @Sendable (ThrowawayTLSIdentity) -> [String]) async throws -> (EndpointReply<Void>, connections: Int, requests: Int, pin: String) {
      let identity = try ThrowawayTLSIdentity.make()
      let server = try LoopbackTLSServer(identity: identity.identity)
      let port = try await server.start()
      defer { server.stop() }
      let origin = "https://127.0.0.1:\(port)"
      let listed = pins(identity)
      let transport = URLSessionEndpointTransport(timeout: 10) { $0 == origin ? listed : [] }
      let reply = await transport.checkSession(at: EndpointRef(id: "ep-local", origin: origin), sessionId: "synthetic-session")
      return (reply, server.connections.with { $0 }, server.requests.with { $0 }, identity.pin)
    }

    @Test func `the package computes the same pin as openssl for the server's certificate`() throws {
      let identity = try ThrowawayTLSIdentity.make()
      var certificate: SecCertificate?
      expectEqual(SecIdentityCopyCertificate(identity.identity, &certificate), errSecSuccess)
      let spki = try unwrap(SPKIPin.spki(of: unwrap(certificate)))
      expectEqual(SPKIPin.pin(forSPKI: spki, using: Ed25519DiscoveryVerifier()), identity.pin)
    }

    @Test func `a matching pin accepts the self-signed server`() async throws {
      let (reply, connections, requests, _) = try await run { [$0.pin] }
      expectNil(reply.failure)
      expectEqual(reply.status, 200)
      expectEqual(connections, 1)
      expectEqual(requests, 1, "the request reached the server")
    }

    @Test func `a matching pin among others is accepted`() async throws {
      let (reply, _, requests, _) = try await run { [String(repeating: "A", count: 43), $0.pin] }
      expectEqual(reply.status, 200)
      expectEqual(requests, 1)
    }

    @Test func `a pin that does not match refuses the connection before any request`() async throws {
      let (reply, connections, requests, pin) = try await run { identity in
        // The pin of another key: the right pin with its first character changed.
        [(identity.pin.first == "A" ? "B" : "A") + identity.pin.dropFirst()]
      }
      expectEqual(pin.count, 43)
      expectEqual(reply.failure, .refused)
      expectTrue(connections >= 1, "the client did reach the server")
      expectEqual(requests, 0, "no request crossed a refused handshake")
    }

    @Test func `with no pin, default trust refuses the self-signed certificate`() async throws {
      let (reply, connections, requests, _) = try await run { _ in [] }
      expectEqual(reply.failure, .refused)
      expectTrue(connections >= 1, "the client did reach the server")
      expectEqual(requests, 0, "no request crossed a refused handshake")
    }
  }
#endif
