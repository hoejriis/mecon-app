#if DEBUG && targetEnvironment(simulator)
  import Foundation
  import MECONReaderAPI
  import UIKit
  import UserNotifications

  /// A synthetic MECON Backend for the demo screenshots (`-screenshotMode` in the simulator).
  ///
  /// The model is the real `MeconBackendModel` over a real `ReaderAPIClient`; only the transport
  /// differs: it answers the Reader API v1 reads in-process, so nothing leaves the device and no
  /// real account, host or person is involved. The endpoint is `example.org`, the session is
  /// signed in as an invented user, and every name and message below is invented.
  ///
  /// The acceptance UI tests also pass `-screenshotOfflineFile <path>`. Then the Backend offers
  /// sending, keeps an offline cache in memory that unlocks without a prompt, and is unreachable
  /// for as long as a file exists at that path, so a test can take it offline and back.
  ///
  /// With `--push-flow <folder>` (`scripts/push_flow.sh`) it also serves `push_native`, and the
  /// first conversation gains one message once the file `new-message` is in that folder. A
  /// payload put there as `deliver.apns` is handed to the app delegate: `simctl push` does not
  /// call the background fetch handler on the iOS 27.2 simulator.
  enum ScreenshotBackend {
    static let endpoint = URL(string: "https://example.org/api/reader/v1")!
    static let offlineFileArgument = "-screenshotOfflineFile"

    /// The model `MeconBackendModel.shared` is in screenshot mode: signed in, nothing persisted.
    @MainActor
    static func makeModel() -> MeconBackendModel {
      let arguments = ProcessInfo.processInfo.arguments
      let offlineFile = arguments.firstIndex(of: offlineFileArgument)
        .flatMap { $0 + 1 < arguments.count ? URL(filePath: arguments[$0 + 1]) : nil }
      let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "demo-session"))
      let account = ReaderAccount(
        endpointStore: InMemoryEndpointStore(initial: endpoint),
        cookieStores: { _ in cookies },
        makeClient: { baseURL, _ in
          ReaderAPIClient(baseURL: baseURL, transport: ScreenshotBackendTransport(pushFlow: pushFlow, offlineFile: offlineFile))
        }
      )
      // `simctl push` delivers only to an app that may notify, and screenshot mode skips the
      // onboarding step that asks.
      if let pushFlow {
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge]) }
        deliverPush(from: pushFlow)
      }
      let offlineCache = offlineFile.map { _ in
        OfflineCache(
          keys: InMemoryOfflineCacheKeyStore(), files: InMemoryOfflineCacheFileStorage(),
          cipher: AESGCMOfflineCacheCipher(), unlocker: ScreenshotUnlocker(), verifier: LeaseVerifier()
        )
      }
      return MeconBackendModel(
        account: account, offlineCache: offlineCache, nativePush: pushFlow == nil ? nil : .live()
      )
    }

    /// Waits for `deliver.apns` and gives it to the delegate as UIKit would a remote
    /// notification, through SwiftUI's adaptor. A background task keeps the app running for it.
    private static func deliverPush(from folder: URL) {
      NotificationCenter.default.addObserver(
        forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
      ) { _ in
        MainActor.assumeIsolated {
          guard backgroundTask == .invalid else { return }
          // Ended when its time runs out, so iOS does not kill the app mid-test for an expired task.
          backgroundTask = UIApplication.shared.beginBackgroundTask {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
          }
        }
      }
      let file = folder.appending(path: "deliver.apns")
      Task { @MainActor in
        while !FileManager.default.fileExists(atPath: file.path) {
          try? await Task.sleep(for: .milliseconds(200))
        }
        guard let data = try? Data(contentsOf: file),
              let userInfo = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        UIApplication.shared.delegate?.application?(
          .shared, didReceiveRemoteNotification: userInfo, fetchCompletionHandler: { _ in }
        )
      }
    }

    @MainActor private static var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private static var pushFlow: URL? {
      let arguments = ProcessInfo.processInfo.arguments
      guard let flag = arguments.firstIndex(of: "--push-flow"), flag + 1 < arguments.count else { return nil }
      return URL(filePath: arguments[flag + 1], directoryHint: .isDirectory)
    }
  }

  /// Unlocks the synthetic offline cache with no system prompt: there is nothing to protect.
  private struct ScreenshotUnlocker: OfflineCacheUnlocker {
    func unlock(reason _: String) async -> Bool {
      true
    }
  }

  /// Serves canned Reader API v1 answers for `ScreenshotBackend`. Reads are answered by path;
  /// a write is accepted and ignored; the event stream stays open and silent (comment lines
  /// only, so the client's idle timeout never fires and the account reads as live).
  struct ScreenshotBackendTransport: HTTPTransport, EventStreamTransport {
    /// The folder of the push flow, nil for the screenshots.
    var pushFlow: URL?

    private static let userID = "usr_demo_1"
    private static let identityID = "ident_demo_1"

    /// While a file exists here the Backend is unreachable. Nil: always reachable.
    var offlineFile: URL?

    private var isOffline: Bool {
      offlineFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
      if isOffline { throw URLError(.notConnectedToInternet) }
      let now = Date()
      let segments = Array(request.url.pathComponents.drop(while: { $0 != "v1" }).dropFirst())
      if pushFlow != nil, request.method == .put, segments == ["push", "native"] {
        return Self.json(Self.registration(now), status: 201)
      }
      guard request.method == .get else { return HTTPResponse(status: 204) }
      switch segments {
      case ["session"]:
        return Self.json(Self.session(now, canSend: offlineFile != nil, pushNative: pushFlow != nil))
      case ["devices"]:
        return Self.json(Self.page(Self.devices(now), now))
      case ["identities"]:
        return Self.json(Self.page(Self.identities(), now))
      case ["conversations"]:
        return Self.json(Self.page(Self.conversations(now), now))
      case ["contacts"], ["channels"]:
        return Self.json(Self.page([], now))
      case let path where path.count == 3 && path[0] == "conversations" && path[2] == "messages":
        return Self.json(Self.page(pushed(to: path[1], now) + Self.messages(of: path[1], now), now))
      default:
        let error: [String: Any] = ["code": "not_found", "message": "Not found", "request_id": "req_demo_1", "retryable": false]
        return Self.json(error, status: 404)
      }
    }

    func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
      if isOffline { throw URLError(.notConnectedToInternet) }
      // With the switch the stream checks it often, so an open stream drops soon after.
      let heartbeatInterval: Duration = offlineFile == nil ? .seconds(15) : .milliseconds(500)
      let bytes = AsyncThrowingStream<Data, Error> { continuation in
        let heartbeat = Task {
          while !Task.isCancelled {
            if isOffline { return continuation.finish(throwing: URLError(.networkConnectionLost)) }
            continuation.yield(Data(": keep-alive\n\n".utf8))
            try? await Task.sleep(for: heartbeatInterval)
          }
          continuation.finish()
        }
        continuation.onTermination = { _ in heartbeat.cancel() }
      }
      return HTTPStreamResponse(status: 200, headers: ["content-type": "text/event-stream"], bytes: bytes)
    }

    // MARK: Push flow

    /// The message that arrives before the push, newest first; the file `served` says a read
    /// has had it.
    private func pushed(to conversationID: String, _ now: Date) -> [[String: Any]] {
      guard let pushFlow, conversationID == "conv_demo_1",
            FileManager.default.fileExists(atPath: pushFlow.appending(path: "new-message").path)
      else { return [] }
      try? Data().write(to: pushFlow.appending(path: "served"))
      return [[
        "message_id": "msg_\(conversationID)_pushed", "conversation_id": conversationID,
        "identity_id": Self.identityID, "direction": "inbound", "sender_label": "Maya Okafor",
        "source_path": "backend", "observed_at": Self.stamp(now),
        "content": ["kind": "text", "text": "Arrived with a push."]
      ]]
    }

    private static func registration(_ now: Date) -> [String: Any] {
      [
        "platform": "apns", "app_id": Bundle.main.bundleIdentifier ?? "", "environment": "sandbox",
        "registered_at": stamp(now)
      ]
    }

    // MARK: Canned data

    /// One conversation and its messages, newest first.
    private struct Chat {
      struct Line {
        let text: String
        let sender: String?
        let minutesAgo: Double
        let outbound: Bool
      }

      let id: String
      let title: String
      let kind: String
      let unread: Int
      let lines: [Line]
    }

    private static let chats: [Chat] = [
      Chat(id: "conv_demo_1", title: "Maya Okafor", kind: "contact", unread: 2, lines: [
        Chat.Line(text: "Are we still meeting at the trailhead at noon?", sender: "Maya Okafor", minutesAgo: 6, outbound: false),
        Chat.Line(text: "I will bring the spare battery pack.", sender: nil, minutesAgo: 22, outbound: true)
      ]),
      Chat(id: "conv_demo_2", title: "Hill Walkers", kind: "channel", unread: 12, lines: [
        Chat.Line(text: "Trail is clear past the second ridge.", sender: "Tomas Berg", minutesAgo: 41, outbound: false),
        Chat.Line(text: "Fog is lifting on the north side.", sender: "Lena Park", minutesAgo: 58, outbound: false)
      ]),
      Chat(id: "conv_demo_3", title: "Priya Nair", kind: "contact", unread: 0, lines: [
        Chat.Line(text: "Thanks, got the route.", sender: "Priya Nair", minutesAgo: 190, outbound: false)
      ])
    ]

    private static func session(_ now: Date, canSend: Bool, pushNative: Bool) -> [String: Any] {
      [
        "user": ["id": userID, "display_name": "alice.chen@example.org"],
        "capabilities": [
          "devices": "available", "messaging": "available", "send": canSend ? "available" : "unavailable",
          "events": "available", "observations": "unavailable",
          "push_native": pushNative ? "available" : "unavailable"
        ],
        "contract_version": "1.0",
        "csrf_token": String(repeating: "x", count: 24),
        "expires_at": stamp(now.addingTimeInterval(30 * 86400))
      ]
    }

    private static func devices(_ now: Date) -> [[String: Any]] {
      [[
        "id": "dev_demo_1", "role": "companion", "label": "Harbor Companion",
        "capability_evidence": ["ble": true, "wifi": false], "battery_pct": 82,
        "reachability": "online", "observed_at": stamp(now.addingTimeInterval(-120))
      ]]
    }

    private static func identities() -> [[String: Any]] {
      [[
        "id": identityID, "display_name": "Harbor Station", "public_key_prefix": "a1b2c3d4",
        "device_id": "dev_demo_1", "can_send": true, "primary": true, "send_authorization": "authorized",
        "paths": ["backend": "available", "direct": "permitted"]
      ]]
    }

    private static func conversations(_ now: Date) -> [[String: Any]] {
      chats.map { chat -> [String: Any] in
        [
          "id": chat.id, "identity_id": identityID, "title": chat.title, "unread_count": chat.unread,
          "target": ["kind": chat.kind, "id": "target_" + chat.id],
          "last_activity_at": stamp(now.addingTimeInterval(-(chat.lines.first?.minutesAgo ?? 0) * 60))
        ]
      }
    }

    private static func messages(of conversationID: String, _ now: Date) -> [[String: Any]] {
      guard let chat = chats.first(where: { $0.id == conversationID }) else { return [] }
      return chat.lines.enumerated().map { index, line -> [String: Any] in
        [
          "message_id": "msg_\(conversationID)_\(index)", "conversation_id": conversationID,
          "identity_id": chat.kind == "channel" ? (NSNull() as Any) : (identityID as Any),
          "direction": line.outbound ? "outbound" : "inbound",
          "sender_label": line.sender.map { $0 as Any } ?? NSNull(),
          "source_path": "backend",
          "observed_at": stamp(now.addingTimeInterval(-line.minutesAgo * 60)),
          "content": ["kind": "text", "text": line.text]
        ]
      }
    }

    // MARK: Encoding

    private static func page(_ items: [[String: Any]], _ now: Date) -> [String: Any] {
      ["items": items, "next_cursor": NSNull(), "as_of": stamp(now)]
    }

    private static func stamp(_ date: Date) -> String {
      date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    private static func json(_ object: [String: Any], status: Int = 200) -> HTTPResponse {
      let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
      return HTTPResponse(status: status, headers: ["content-type": "application/json"], body: body)
    }
  }
#endif
