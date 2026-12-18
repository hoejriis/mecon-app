#if canImport(Security)
  import Foundation
  @testable import MECONReaderAPI
  import Testing

  /// A read-only smoke pass against a real Reader API Backend, with the app's own client and
  /// transport and the system's certificate trust. It runs only when both
  /// `MECON_READER_SMOKE_URL` (the API root, `https://<host>/api/reader/v1`) and
  /// `MECON_READER_SMOKE_SESSION_FILE` (a file holding a test user's session cookie value,
  /// mode 600) are set, so it never runs in CI.
  ///
  /// Every check is a GET: nothing is sent, marked read or changed. Each check is counted as
  /// passed or failed, with the error's kind and HTTP status. Item counts are printed, never
  /// content, and the cookie value is never printed. `GET /health` is also read raw: the public
  /// facade adds a `session_lookup` member that the core does not, which names the leg that
  /// answered.
  @Suite(.enabled(if: ReaderSmoke.configured, "set MECON_READER_SMOKE_URL and MECON_READER_SMOKE_SESSION_FILE"))
  struct ReaderSmokeTests {
    @Test func `a test user's read-only pass succeeds on every check`() async throws {
      let baseURL = try #require(ReaderSmoke.baseURL)
      let cookie = try #require(ReaderSmoke.sessionValue(), "the session file is missing or empty")
      let store = InMemorySessionCookieStore()
      try store.save(SessionCookie(value: cookie))
      let client = ReaderAPIClient(baseURL: baseURL, transport: URLSessionTransport(cookieStore: store))
      let host = baseURL.host ?? "?"

      var results: [(String, String?)] = []
      func check(_ name: String, _ body: () async throws -> String) async {
        do {
          let detail = try await body()
          results.append((name, nil))
          print("SMOKE \(host) \(name) ok \(detail)")
        } catch {
          let why = ReaderSmoke.describe(error)
          results.append((name, why))
          print("SMOKE \(host) \(name) FAILED \(why)")
        }
      }

      let leg = await ReaderSmoke.leg(baseURL: baseURL)
      await check("health") { try await "status=\(client.health().status.rawValue)" }
      await check("capabilities") { _ = try await client.capabilities(refresh: true); return "" }
      await check("session") { _ = try await client.session(); return "signed-in" }
      await check("identities") { try await "items=\(client.identities().items.count)" }
      await check("devices") { try await "items=\(client.devices(limit: 50).items.count)" }
      var firstConversation: String?
      await check("conversations") {
        let page = try await client.conversations(limit: 50)
        firstConversation = page.items.first?.id
        return "items=\(page.items.count)"
      }
      if let id = firstConversation {
        await check("conversation") { _ = try await client.conversation(id: id); return "" }
        await check("messages") { try await "items=\(client.messages(conversationID: id, limit: 20).items.count)" }
      }
      await check("contacts") { try await "items=\(client.contacts(limit: 50).items.count)" }
      await check("channels") { try await "items=\(client.channels().items.count)" }

      let failed = results.filter { $0.1 != nil }
      print("SMOKE \(host) leg=\(leg) passed=\(results.count - failed.count) failed=\(failed.count) of \(results.count)")
      #expect(failed.isEmpty, "failed: \(failed.map { "\($0.0) (\($0.1 ?? ""))" }.joined(separator: ", "))")
    }
  }

  enum ReaderSmoke {
    static var baseURL: URL? {
      ProcessInfo.processInfo.environment["MECON_READER_SMOKE_URL"].flatMap(URL.init(string:))
    }

    static var configured: Bool {
      baseURL != nil && ProcessInfo.processInfo.environment["MECON_READER_SMOKE_SESSION_FILE"] != nil
    }

    /// The cookie value from the session file, trimmed. Never printed.
    static func sessionValue() -> String? {
      guard let path = ProcessInfo.processInfo.environment["MECON_READER_SMOKE_SESSION_FILE"],
            let text = try? String(contentsOfFile: path, encoding: .utf8)
      else { return nil }
      let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
      return value.isEmpty ? nil : value
    }

    /// `facade` when the raw health body has `session_lookup`, `core` when it does not, else why not.
    static func leg(baseURL: URL) async -> String {
      let url = baseURL.appendingPathComponent("health")
      guard let (data, response) = try? await URLSession.shared.data(from: url) else { return "unknown(unreachable)" }
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        return "unknown(status \(status))"
      }
      return json["session_lookup"] != nil ? "facade" : "core"
    }

    /// The error's kind and status, with no server message text.
    static func describe(_ error: any Error) -> String {
      guard let api = error as? ReaderAPIError else { return "error=\(type(of: error))" }
      switch api {
      case .unauthenticated: return "unauthenticated(401)"
      case .forbidden: return "forbidden(403)"
      case .notFound: return "notFound(404)"
      case .gone: return "gone(410)"
      case .conflict: return "conflict(409)"
      case .invalidRequest: return "invalidRequest(400/422)"
      case .overBudget: return "overBudget"
      case .rateLimited: return "rateLimited(429)"
      case let .server(status, _): return "server(\(status))"
      case let .unexpectedStatus(status, _): return "unexpectedStatus(\(status))"
      case .decoding: return "decoding"
      case .unsupportedOperation: return "unsupportedOperation"
      case .invalidArgument: return "invalidArgument"
      case .timeout: return "timeout"
      case .transport: return "transport"
      case .insecureBaseURL: return "insecureBaseURL"
      case .limitExceeded: return "limitExceeded"
      }
    }
  }
#endif
