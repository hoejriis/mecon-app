import Foundation
@testable import MC1
import MC1Services
import MECONReaderAPI
import SwiftUI
import Testing

/// Answers every request with an error full of what a record must never carry.
private struct HostileBackend: HTTPTransport, EventStreamTransport {
  static let secrets = [
    "synthetic message text", "Alice (synthetic)", "alice@example.org", "12 Synthetic Street",
    "fake-token-5f2c9d", "q=private", "conv_synthetic_private",
  ]

  func send(_: HTTPRequest) async throws -> HTTPResponse {
    let text = Self.secrets.joined(separator: " ")
    let body = try JSONSerialization.data(withJSONObject: [
      "code": "fake-token-5f2c9d", "message": text, "request_id": "alice@example.org", "retryable": false,
    ] as [String: Any])
    return HTTPResponse(status: 500, body: body)
  }

  func openStream(_: HTTPRequest) async throws -> HTTPStreamResponse {
    throw ReaderAPIError.transport("-1009: synthetic message text")
  }
}

@Suite("MECON work log", .serialized)
@MainActor
struct MeconWorkLogTests {
  private func exchange(_ path: String, error: ReaderAPIError? = nil, cancelled: Bool = false,
                        requestID: String = "0f8fad5b-d9cb-469f-a165-70867728950e") -> ReaderAPIExchange {
    ReaderAPIExchange(method: .get, path: path, status: 200, duration: .milliseconds(12),
                      error: error, cancelled: cancelled, requestID: requestID)
  }

  private func section() throws -> String {
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: nil),
      cookieStores: { _ in InMemorySessionCookieStore() },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: HostileBackend(), eventTransport: HostileBackend()) }
    )
    return MeconDiagnostics.section(model: MeconBackendModel(account: account, offlineCache: nil), coverage: nil)
  }

  @Test
  func `the oldest entries are dropped past the capacity`() {
    let log = MeconWorkLog(capacity: 3)
    for count in 1...5 {
      log.add(ReaderAPIPhase(name: .contacts, duration: .zero, count: count))
    }
    #expect(log.entries.map(\.work) == [3, 4, 5].map { .phase(.contacts, count: $0) })
  }

  @Test
  func `no server text, path part, query or foreign id reaches an entry`() async throws {
    let log = MeconWorkLog()
    let body = APIErrorBody(code: "fake-token-5f2c9d", message: HostileBackend.secrets.joined(separator: " "),
                            requestID: "alice@example.org", retryable: false)
    let errors: [ReaderAPIError] = [
      .server(status: 500, body), .decoding("synthetic message text"), .transport("-1009: 12 Synthetic Street"),
      .invalidArgument("Alice (synthetic)"), .unsupportedOperation("alice@example.org"),
    ]
    for error in errors {
      log.add(exchange("conversations/:id", error: error))
      log.add(ReaderAPIPhase(name: .history, duration: .zero, outcome: .failed(error)))
    }
    log.add(exchange("conversations/conv_synthetic_private/fake-token-5f2c9d?q=private"))
    log.add(exchange("contacts?q=private", requestID: "fake-token-5f2c9d"))

    // And as the client reports them, against a Backend that puts the same into every answer.
    MeconLog.observeReaderAPI()
    let base = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let client = ReaderAPIClient(baseURL: base, transport: HostileBackend(), eventTransport: HostileBackend())
    let sink = try MeconLogSink(store: PersistenceStore(modelContainer: PersistenceStore.createContainer(inMemory: true)))
    await MeconLog.$sink.withValue(sink) {
      await MeconWorkLog.$current.withValue(log) {
        _ = try? await client.pollLogin(requestID: "conv_synthetic_private")
        _ = try? await ReadModelLoader(client: client).load()
      }
    }

    let rendered = log.entries.map(\.line).joined(separator: "\n")
    #expect(log.entries.count >= 15)
    #expect(rendered.contains(" request GET login/:id status=500 "))
    #expect(rendered.contains(" phase session outcome=server "))
    #expect(rendered.contains(" request GET unmatched "))
    #expect(rendered.contains("error=transport"))
    for secret in HostileBackend.secrets + ["?"] {
      #expect(!rendered.contains(secret), "\(secret)")
    }
  }

  @Test
  func `the observers feed the log, and the exchange keeps its id and error kind`() async throws {
    MeconLog.observeReaderAPI()
    let log = MeconWorkLog()
    let base = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let client = ReaderAPIClient(baseURL: base, transport: HostileBackend(), eventTransport: HostileBackend())
    let sink = try MeconLogSink(store: PersistenceStore(modelContainer: PersistenceStore.createContainer(inMemory: true)))
    await MeconLog.$sink.withValue(sink) {
      await MeconWorkLog.$current.withValue(log) {
        _ = try? await ReadModelLoader(client: client).load()
      }
    }

    let entries = log.entries
    try #require(entries.count == 2)
    guard case let .request(method, path, status, requestID) = entries[0].work else {
      Issue.record("not a request")
      return
    }
    #expect(method == .get && path == "session" && status == 500)
    #expect(requestID.flatMap(UUID.init(uuidString:)) != nil)
    #expect(entries[0].failure == "server")
    #expect(entries[1].work == .phase(.session, count: nil))
    #expect(entries[1].failure == "server")
  }

  @Test
  func `the Backend section of the export lists the entries, newest last`() throws {
    let log = MeconWorkLog()
    log.add(exchange("devices"), at: Date(timeIntervalSince1970: 1_900_000_000))
    log.add(ReaderAPIPhase(name: .devices, duration: .milliseconds(20), count: 2),
            at: Date(timeIntervalSince1970: 1_900_000_001))
    let text = try MeconWorkLog.$current.withValue(log) { try section() }

    let lines = text.split(separator: "\n").map(String.init)
    #expect(lines.suffix(3) == [
      "Recent requests and sync steps (oldest first): 2",
      "2030-03-17T17:46:40.000Z request GET devices status=200 duration_ms=12 error=none "
        + "client_request_id=0f8fad5b-d9cb-469f-a165-70867728950e",
      "2030-03-17T17:46:41.000Z phase devices outcome=ok duration_ms=20 count=2",
    ])
  }

  @Test(arguments: [false, true])
  func `clearing or switching off the debug logs empties it`(disabling: Bool) async throws {
    let key = AppStorageKey.collectDebugLogs.rawValue
    let previous = UserDefaults.standard.object(forKey: key)
    defer { UserDefaults.standard.set(previous, forKey: key) }
    let store = try PersistenceStore(modelContainer: PersistenceStore.createContainer(inMemory: true))
    let section = DiagnosticsSection(exportedFile: .constant(nil), isSidebar: false)
    let log = MeconWorkLog()
    log.add(exchange("devices"))

    await MeconLog.$sink.withValue(MeconLogSink(store: store)) {
      await MeconWorkLog.$current.withValue(log) {
        if disabling {
          await section.disableCollection(using: store)
        } else {
          await section.clearDebugLogs(using: store)
        }
      }
    }

    #expect(log.entries.isEmpty)
  }
}
