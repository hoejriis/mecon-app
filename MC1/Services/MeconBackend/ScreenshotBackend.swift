#if DEBUG && targetEnvironment(simulator)
  import Foundation
  import MC1Services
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
  /// The acceptance UI tests of the demo data also pass `-screenshotAcceptanceData`. Then the
  /// Backend's identity is the simulated radio's, and it serves a "Public" channel, the
  /// channel and contact lists, contact and channel writes (offered, not carried out), two
  /// offers to assign a device (listed with the devices once accepted), a
  /// conversation the radio holds too, and Backend sends. Without the argument nothing of
  /// this is served, so the screenshots are unchanged.
  ///
  /// With `--push-flow <folder>` (`scripts/push_flow.sh`) it also serves `push_native`, and the
  /// first conversation gains one message once the file `new-message` is in that folder. A
  /// payload put there as `deliver.apns` is handed to the app delegate: `simctl push` does not
  /// call the background fetch handler on the iOS 27.2 simulator.
  enum ScreenshotBackend {
    static let endpoint = URL(string: "https://example.org/api/reader/v1")!
    static let offlineFileArgument = "-screenshotOfflineFile"
    static let acceptanceDataArgument = "-screenshotAcceptanceData"
    fileprivate static let userID = "usr_demo_1"

    private static var servesAcceptanceData: Bool {
      ProcessInfo.processInfo.arguments.contains(acceptanceDataArgument)
    }

    /// The radio's own copy of the message the Backend also lists, under the same packet
    /// hash. It is added to the simulated radio's store, only for the acceptance data.
    static func seedCompanion(into store: PersistenceStore) async {
      guard servesAcceptanceData else { return }
      let received = Date().addingTimeInterval(-180)
      try? await store.saveMessage(MessageDTO(
        id: UUID(uuidString: "80000000-0000-0000-0000-0000000000A1")!,
        radioID: MockDataProvider.simulatorDeviceID, contactID: MockDataProvider.hannahLeeID, channelIndex: nil,
        text: ScreenshotBackendTransport.heardOnBothPaths, timestamp: UInt32(received.timeIntervalSince1970),
        createdAt: received, direction: .incoming, status: .delivered, textType: .plain, ackCode: nil,
        pathLength: 0, snr: nil, senderKeyPrefix: nil, senderNodeName: nil, isRead: true, replyToID: nil,
        roundTripTime: nil, heardRepeats: 0, retryAttempt: 0, maxRetryAttempts: 0,
        readerPacketHash: ScreenshotBackendTransport.sharedPacketHash
      ))
    }

    /// Records the account as linked long ago, in a suite of its own, so the radio's seeded
    /// messages (dated before the launch) belong to the Backend conversation's timeline.
    private static func linkedLongAgo() -> BackendIntegrationStore {
      let store = BackendIntegrationStore(defaults: UserDefaults(suiteName: "screenshot-acceptance") ?? .standard)
      let scope = OfflineCacheScope.host(endpoint.host() ?? "", userID: userID)
      store.forget(scope)
      store.recordIfFirst(scope, now: .distantPast)
      return store
    }

    /// The model `MeconBackendModel.shared` is in screenshot mode: signed in, nothing persisted.
    @MainActor
    static func makeModel() -> MeconBackendModel {
      let arguments = ProcessInfo.processInfo.arguments
      let offlineFile = arguments.firstIndex(of: offlineFileArgument)
        .flatMap { $0 + 1 < arguments.count ? URL(filePath: arguments[$0 + 1]) : nil }
      let acceptance = servesAcceptanceData
      let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "demo-session"))
      let account = ReaderAccount(
        endpointStore: InMemoryEndpointStore(initial: endpoint),
        cookieStores: { _ in cookies },
        makeClient: { baseURL, _ in
          ReaderAPIClient(baseURL: baseURL, transport: ScreenshotBackendTransport(
            pushFlow: pushFlow, acceptance: acceptance, offlineFile: offlineFile
          ))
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
        account: account, offlineCache: offlineCache,
        integrations: acceptance ? linkedLongAgo() : BackendIntegrationStore(),
        nativePush: pushFlow == nil ? nil : .live()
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

  /// The sends the acceptance data's Backend has taken, and those its event stream has yet
  /// to announce.
  private final class ScreenshotSends: @unchecked Sendable {
    struct Send {
      let conversationID: String
      let attemptID: String
      let messageID: String
      let text: String
      let at: Date
    }

    static let shared = ScreenshotSends()

    private let lock = NSLock()
    private var sends: [Send] = []
    private var unannounced: [Send] = []

    func add(conversationID: String, text: String) -> Send {
      lock.withLock {
        let number = sends.count + 1
        let send = Send(
          conversationID: conversationID, attemptID: "sat_demo_\(number)", messageID: "msg_sent_\(number)",
          text: text, at: Date()
        )
        sends.append(send)
        unannounced.append(send)
        return send
      }
    }

    func of(_ conversationID: String) -> [Send] {
      lock.withLock { sends.filter { $0.conversationID == conversationID } }
    }

    func takeUnannounced() -> [Send] {
      lock.withLock {
        defer { unannounced = [] }
        return unannounced
      }
    }
  }

  /// The device offers the acceptance data's Backend makes, and how each was answered.
  private final class ScreenshotOffers: @unchecked Sendable {
    struct Offer {
      let id: String
      let deviceID: String
      let role: String
      let label: String
      var state = "pending"
    }

    static let shared = ScreenshotOffers()

    private let lock = NSLock()
    private var offers = [
      Offer(id: "aoff_demo_1", deviceID: "dev_demo_2", role: "repeater", label: "Ridge Repeater"),
      Offer(id: "aoff_demo_2", deviceID: "dev_demo_3", role: "room_server", label: "Valley Room")
    ]

    func all(_ state: String) -> [Offer] {
      lock.withLock { offers.filter { $0.state == state } }
    }

    /// The offer after the answer; nil when it was answered before or does not exist.
    func answer(_ id: String, _ state: String) -> Offer? {
      lock.withLock {
        guard let index = offers.firstIndex(where: { $0.id == id && $0.state == "pending" }) else { return nil }
        offers[index].state = state
        return offers[index]
      }
    }
  }

  /// Serves canned Reader API v1 answers for `ScreenshotBackend`. Reads are answered by path;
  /// a write is accepted and ignored; the event stream stays open and silent (comment lines
  /// only, so the client's idle timeout never fires and the account reads as live). With the
  /// acceptance data a send is taken, listed in the history and announced on the stream.
  struct ScreenshotBackendTransport: HTTPTransport, EventStreamTransport {
    /// The folder of the push flow, nil for the screenshots.
    var pushFlow: URL?

    /// Serve the acceptance tests' extra data.
    var acceptance = false

    /// The message the radio's store holds too, and the packet hash of both copies.
    static let heardOnBothPaths = "Gate at the north trail is open."
    static let sharedPacketHash = "0123456789ABCDEF"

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
      if acceptance, request.method == .post, segments == ["send-attempts"] {
        return takeSend(request, now)
      }
      if acceptance, request.method == .post, segments.count == 3, segments[0] == "assignment-offers" {
        return Self.answerOffer(segments[1], segments[2], now)
      }
      guard request.method == .get else { return HTTPResponse(status: 204) }
      if acceptance, let answer = acceptanceAnswer(segments, now) { return answer }
      switch segments {
      case ["session"]:
        return Self.json(Self.session(
          now, canSend: offlineFile != nil || acceptance, pushNative: pushFlow != nil, writes: acceptance
        ))
      case ["devices"]:
        return Self.json(Self.page(Self.devices(now, acceptance: acceptance), now))
      case ["identities"]:
        return Self.json(Self.page(Self.identities(acceptance: acceptance), now))
      case ["conversations"]:
        return Self.json(Self.page(Self.conversations(now, acceptance: acceptance), now))
      case ["contacts"], ["channels"]:
        return Self.json(Self.page([], now))
      case let path where path.count == 3 && path[0] == "conversations" && path[2] == "messages":
        let newer = pushed(to: path[1], now) + sent(in: path[1])
        return Self.json(Self.page(newer + Self.messages(of: path[1], now, acceptance: acceptance), now))
      default:
        let error: [String: Any] = ["code": "not_found", "message": "Not found", "request_id": "req_demo_1", "retryable": false]
        return Self.json(error, status: 404)
      }
    }

    func openStream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
      if isOffline { throw URLError(.notConnectedToInternet) }
      // With the switch the stream checks it often, so an open stream drops soon after.
      let heartbeatInterval: Duration = offlineFile == nil && !acceptance ? .seconds(15) : .milliseconds(500)
      let bytes = AsyncThrowingStream<Data, Error> { continuation in
        let heartbeat = Task {
          while !Task.isCancelled {
            if isOffline { return continuation.finish(throwing: URLError(.networkConnectionLost)) }
            continuation.yield(Data(": keep-alive\n\n".utf8))
            if acceptance {
              for send in ScreenshotSends.shared.takeUnannounced() {
                continuation.yield(Self.messageEvent(send))
              }
            }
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

    // MARK: Acceptance data

    /// The reads only the acceptance data answers; nil leaves the read to the others.
    private func acceptanceAnswer(_ segments: [String], _ now: Date) -> HTTPResponse? {
      switch segments {
      case ["contacts"]:
        Self.json(Self.page(Self.contacts, now))
      case ["channels"]:
        Self.json(Self.page(Self.channels, now))
      case ["channel-catalogue"]:
        Self.json(Self.page([], now))
      case ["assignment-offers"]:
        Self.json(Self.page(ScreenshotOffers.shared.all("pending").map { Self.offer($0, now) }, now))
      case let path where path.count == 2 && path[0] == "conversations":
        Self.conversations(now, acceptance: true).first { $0["id"] as? String == path[1] }.map { Self.json($0) }
      default:
        nil
      }
    }

    private static func answerOffer(_ id: String, _ answer: String, _ now: Date) -> HTTPResponse {
      guard ["accept", "decline"].contains(answer) else { return refusal("not_found", status: 404) }
      guard let answered = ScreenshotOffers.shared.answer(id, answer == "accept" ? "accepted" : "declined") else {
        return refusal("offer_answered", status: 409)
      }
      return json(offer(answered, now))
    }

    private static func offer(_ offer: ScreenshotOffers.Offer, _ now: Date) -> [String: Any] {
      [
        "id": offer.id, "device": ["id": offer.deviceID, "role": offer.role, "label": offer.label],
        "offered_by": ["display_name": "Trail Club"], "created_at": stamp(now.addingTimeInterval(-3600)),
        "expires_at": stamp(now.addingTimeInterval(6 * 86400)), "state": offer.state
      ]
    }

    private static func refusal(_ code: String, status: Int) -> HTTPResponse {
      json(["code": code, "message": "Refused", "request_id": "req_demo_1", "retryable": false], status: status)
    }

    private func takeSend(_ request: HTTPRequest, _ now: Date) -> HTTPResponse {
      guard let body = request.body,
            let fields = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
            let target = (fields["target"] as? [String: Any])?["id"] as? String,
            let clientAttemptID = fields["client_attempt_id"] as? String,
            let text = (fields["content"] as? [String: Any])?["text"] as? String
      else { return HTTPResponse(status: 400) }
      let send = ScreenshotSends.shared.add(conversationID: String(target.dropFirst("target_".count)), text: text)
      return Self.json([
        "id": send.attemptID, "client_attempt_id": clientAttemptID, "path": "backend",
        "identity_id": Self.identityID, "status": "transmitted",
        "status_evidence": ["accepted_at": Self.stamp(now), "source": "device"],
        "created_at": Self.stamp(now), "updated_at": Self.stamp(now)
      ], status: 201)
    }

    /// The sends the history holds, newest first.
    private func sent(in conversationID: String) -> [[String: Any]] {
      guard acceptance else { return [] }
      return ScreenshotSends.shared.of(conversationID).reversed().map { send in
        [
          "message_id": send.messageID, "conversation_id": conversationID, "identity_id": Self.identityID,
          "direction": "outbound", "sender_label": NSNull(), "source_path": "backend",
          "observed_at": Self.stamp(send.at), "attempt_id": send.attemptID,
          "content": ["kind": "text", "text": send.text]
        ]
      }
    }

    private static func messageEvent(_ send: ScreenshotSends.Send) -> Data {
      let envelope: [String: Any] = [
        "event_id": "evt_" + send.messageID, "kind": "message", "occurred_at": stamp(send.at),
        "resource_id": send.conversationID, "version": 1
      ]
      let json = (try? JSONSerialization.data(withJSONObject: envelope)) ?? Data()
      return Data("id: evt_\(send.messageID)\ndata: ".utf8) + json + Data("\n\n".utf8)
    }

    /// The contact behind the conversation the radio holds too: the key prefix is that of
    /// the simulated radio's contact of the same name.
    private static var contacts: [[String: Any]] {
      [[
        "id": "target_conv_demo_4", "display_name": "Hannah Lee", "public_key_prefix": "505152535455",
        "last_heard_at": NSNull()
      ]]
    }

    private static var channels: [[String: Any]] {
      [
        ["id": "target_conv_demo_5", "name": "Public", "visibility": "public"],
        ["id": "chan_demo_private", "name": "Ridge Rescue", "visibility": "private"],
        ["id": "chan_demo_hashtag", "name": "#trailwatch", "visibility": "public"]
      ]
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
        var packetHash: String?
      }

      let id: String
      let title: String
      let kind: String
      let unread: Int
      let lines: [Line]
    }

    private static let acceptanceChats: [Chat] = [
      Chat(id: "conv_demo_4", title: "Hannah Lee", kind: "contact", unread: 0, lines: [
        Chat.Line(text: heardOnBothPaths, sender: "Hannah Lee", minutesAgo: 3, outbound: false, packetHash: sharedPacketHash),
        Chat.Line(text: "Signed up for the Saturday walk.", sender: "Hannah Lee", minutesAgo: 30, outbound: false)
      ]),
      Chat(id: "conv_demo_5", title: "Public", kind: "channel", unread: 0, lines: [
        Chat.Line(text: "Good morning from the valley.", sender: "Tomas Berg", minutesAgo: 1, outbound: false)
      ])
    ]

    private static func chats(acceptance: Bool) -> [Chat] {
      acceptance ? chats + acceptanceChats : chats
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

    private static func session(_ now: Date, canSend: Bool, pushNative: Bool, writes: Bool) -> [String: Any] {
      [
        "user": ["id": ScreenshotBackend.userID, "display_name": "alice.chen@example.org"],
        "capabilities": [
          "devices": "available", "messaging": "available", "send": canSend ? "available" : "unavailable",
          "events": "available", "observations": "unavailable",
          "push_native": pushNative ? "available" : "unavailable",
          "contact_channel_writes": writes ? "available" : "unavailable",
          "assignment_offers": writes ? "available" : "unavailable"
        ],
        "contract_version": "1.0",
        "csrf_token": String(repeating: "x", count: 24),
        "expires_at": stamp(now.addingTimeInterval(30 * 86400))
      ]
    }

    private static func devices(_ now: Date, acceptance: Bool) -> [[String: Any]] {
      var devices: [[String: Any]] = [[
        "id": "dev_demo_1", "role": "companion", "label": "Harbor Companion",
        "capability_evidence": ["ble": true, "wifi": false], "battery_pct": 82,
        "reachability": "online", "observed_at": stamp(now.addingTimeInterval(-120))
      ]]
      for offer in acceptance ? ScreenshotOffers.shared.all("accepted") : [] {
        devices.append([
          "id": offer.deviceID, "role": offer.role, "label": offer.label,
          "capability_evidence": ["ble": true, "wifi": false], "battery_pct": 67,
          "reachability": "online", "observed_at": stamp(now.addingTimeInterval(-300))
        ])
      }
      return devices
    }

    /// With the acceptance data the identity is the simulated radio's (its key prefix), so
    /// the radio's messages are reconciled; the direct path is not permitted, so a send
    /// still goes through the Backend.
    private static func identities(acceptance: Bool) -> [[String: Any]] {
      [[
        "id": identityID, "display_name": "Harbor Station", "public_key_prefix": acceptance ? "01020304" : "a1b2c3d4",
        "device_id": "dev_demo_1", "can_send": true, "primary": true, "send_authorization": "authorized",
        "paths": ["backend": "available", "direct": acceptance ? "not_permitted" : "permitted"]
      ]]
    }

    private static func conversations(_ now: Date, acceptance: Bool) -> [[String: Any]] {
      chats(acceptance: acceptance).map { chat -> [String: Any] in
        [
          "id": chat.id, "identity_id": identityID, "title": chat.title, "unread_count": chat.unread,
          "target": ["kind": chat.kind, "id": "target_" + chat.id],
          "last_activity_at": stamp(now.addingTimeInterval(-(chat.lines.first?.minutesAgo ?? 0) * 60))
        ]
      }
    }

    private static func messages(of conversationID: String, _ now: Date, acceptance: Bool) -> [[String: Any]] {
      guard let chat = chats(acceptance: acceptance).first(where: { $0.id == conversationID }) else { return [] }
      return chat.lines.enumerated().map { index, line -> [String: Any] in
        var message: [String: Any] = [
          "message_id": "msg_\(conversationID)_\(index)", "conversation_id": conversationID,
          "identity_id": chat.kind == "channel" ? (NSNull() as Any) : (identityID as Any),
          "direction": line.outbound ? "outbound" : "inbound",
          "sender_label": line.sender.map { $0 as Any } ?? NSNull(),
          "source_path": "backend",
          "observed_at": stamp(now.addingTimeInterval(-line.minutesAgo * 60)),
          "content": ["kind": "text", "text": line.text]
        ]
        if let packetHash = line.packetHash { message["packet_hash"] = packetHash }
        return message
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
