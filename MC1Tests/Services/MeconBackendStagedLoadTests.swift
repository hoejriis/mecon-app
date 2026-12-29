import Foundation
@testable import MC1
@testable import MC1Services
import MECONReaderAPI
import MeshCore
import SwiftUI
import Testing
import UIKit
import Vision

/// The staged load as the app shows it: the lists come first, and a history that is not
/// read yet is never shown as empty, failed or unchanged.
@Suite("MECON Backend staged load", .serialized)
@MainActor
struct MeconBackendStagedLoadTests {
  private func makeModel(_ backend: FakeBackend) throws -> MeconBackendModel {
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    return MeconBackendModel(account: account)
  }

  private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<400 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Timed out: \(what)")
    throw CancellationError()
  }

  /// The text drawn in the window, read from its pixels: SwiftUI text has no `UILabel`, and
  /// the accessibility tree is not built on every simulator.
  private static func drawnText(in window: UIWindow) -> String {
    window.layoutIfNeeded()
    let image = UIGraphicsImageRenderer(bounds: window.bounds).image { window.layer.render(in: $0.cgContext) }
    guard let pixels = image.cgImage else { return "" }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.minimumTextHeight = 0.008
    try? VNImageRequestHandler(cgImage: pixels, options: [:]).perform([request])
    return plain((request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " "))
  }

  /// Without case, dots and ellipses, which the recognition reads either way.
  private static func plain(_ text: String) -> String {
    text.lowercased().replacingOccurrences(of: "\u{2026}", with: "").replacingOccurrences(of: ".", with: "")
  }

  private static func shows(_ drawn: String, _ text: String) -> Bool {
    drawn.contains(plain(text))
  }

  /// Hosts `view` and returns its drawn text once `ready` holds, or at the limit.
  private func rendered(_ view: some View, in host: SettingsTabHarness,
                        until ready: (String) -> Bool) async throws -> String {
    host.window.rootViewController = UIHostingController(rootView: NavigationStack { view })
    host.window.makeKeyAndVisible()
    var drawn = ""
    let deadline = ContinuousClock.now + .seconds(10)
    repeat {
      try await Task.sleep(for: .milliseconds(100))
      drawn = Self.drawnText(in: host.window)
      if ready(drawn) { break }
    } while ContinuousClock.now < deadline
    return drawn
  }

  @Test
  func `a row reads as loading while its history is unread, and as empty only once read`() async throws {
    let backend = FakeBackend()
    // Ten more recent conversations: they are read in the background, `conv_1` is not.
    backend.stage { $0.extraConversations = 10 }
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("the recent histories are read") {
      (0..<10).allSatisfy { model.snapshot?.isHistoryLoaded("conv_extra_\($0)") == true }
    }
    let unread = try #require(model.chats.first { $0.conversationID == "conv_1" })
    let empty = try #require(model.chats.first { $0.conversationID == "conv_extra_0" })
    let loading = L10n.Chats.Chats.Backend.Row.loading
    let noMessages = L10n.Chats.Chats.Row.noMessages

    let host = try SettingsTabHarness.make(connected: false)
    defer { host.tearDown() }
    let unreadRow = try await rendered(List { BackendChatRow(chat: unread) }, in: host) { Self.shows($0, loading) }
    #expect(Self.shows(unreadRow, loading), "drawn: \(unreadRow)")
    #expect(!Self.shows(unreadRow, noMessages), "drawn: \(unreadRow)")
    let emptyRow = try await rendered(List { BackendChatRow(chat: empty) }, in: host) { Self.shows($0, noMessages) }
    #expect(Self.shows(emptyRow, noMessages), "drawn: \(emptyRow)")
    await model.signOut()
  }

  @Test(arguments: [true, false])
  func `a push refresh reads the pushed conversation's history before it answers`(readBefore: Bool) async throws {
    let backend = FakeBackend()
    // Outside the background reads, so only the push refresh reads it after the reload.
    backend.stage { $0.extraConversations = 10 }
    let model = try makeModel(backend)
    model.pushSettleDelay = .seconds(1)
    await model.loadIfNeeded()
    try await waitUntil("stream live") { if case .live = model.syncStatus { true } else { false } }
    if readBefore {
      #expect(await model.loadHistory(conversationID: "conv_1"))
      try await waitUntil("history read") { model.snapshot?.isHistoryLoaded("conv_1") == true }
    }
    backend.stage { $0.secondMessage = true }

    let outcome = await PushRefreshOutcome.bounded(.seconds(10)) {
      await model.refreshForPush(conversationID: "conv_1", inForeground: false)
    }
    #expect(outcome == .refreshed)
    #expect(model.snapshot?.history(of: "conv_1").first?.messageID == "m2")
    await model.signOut()
  }

  @Test
  func `a conversation opened while the lists load keeps loading, then shows its history`() async throws {
    let backend = FakeBackend()
    backend.stage { $0.holdingLists = true }
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    let failed = L10n.Chats.Chats.Backend.History.failed
    let loading = L10n.Chats.Chats.Backend.History.loading

    let host = try SettingsTabHarness.make(connected: false)
    defer { host.tearDown() }
    let view = MeconConversationView(model: model, conversationID: "conv_1")
    _ = try await rendered(view, in: host) { Self.shows($0, loading) }
    try await Task.sleep(for: .milliseconds(500))
    let waiting = Self.drawnText(in: host.window)
    #expect(Self.shows(waiting, loading), "drawn: \(waiting)")
    #expect(!Self.shows(waiting, failed), "drawn: \(waiting)")

    backend.stage { $0.holdingLists = false }
    try await waitUntil("history shown") { Self.shows(Self.drawnText(in: host.window), "Synthetic hello") }
    await model.signOut()
  }

  @Test
  func `the Companion's copies show while the Backend history is not read`() async throws {
    let backend = FakeBackend()
    backend.stage {
      $0.holdingMessages = true
      $0.identityPrefix = "ab12cd"
      $0.contactPrefix = "9f9f9f"
    }
    let model = try makeModel(backend)
    await model.loadIfNeeded()
    try await waitUntil("lists read") { model.snapshot?.contacts.isEmpty == false }

    let radioID = UUID()
    let services = try await ServiceContainer.forTesting(session: MeshCoreSession(transport: MockTransport()), radioID: radioID)
    let device = DeviceDTO(from: Device(
      id: radioID, radioID: radioID,
      publicKey: Data([0xAB, 0x12, 0xCD]) + Data(repeating: 0x22, count: 29), nodeName: "Radio"
    ))
    try await services.dataStore.saveDevice(device)
    let contact = ContactDTO(from: Contact(
      radioID: radioID, publicKey: Data(repeating: 0x9F, count: 32), name: "Peer",
      typeRawValue: ContactType.chat.rawValue, lastHeardTimestamp: 40
    ))
    try await services.dataStore.saveContact(contact)
    try await services.dataStore.saveMessage(MessageDTO(
      id: UUID(), radioID: radioID, contactID: contact.id, channelIndex: nil, text: "Companion copy", timestamp: 1,
      createdAt: Date().addingTimeInterval(1), direction: .incoming, status: .delivered, textType: .plain, ackCode: nil,
      pathLength: 2, snr: 6.5, senderKeyPrefix: nil, senderNodeName: "Peer", isRead: false, replyToID: nil,
      roundTripTime: nil, heardRepeats: 0, retryAttempt: 0, maxRetryAttempts: 0
    ))

    let host = try SettingsTabHarness.make(connected: false)
    defer { host.tearDown() }
    host.appState.connectionManager.setTestState(connectionState: .ready, services: services, connectedDevice: device)
    let view = BackendChatView(model: model, conversationID: "conv_1").environment(\.appState, host.appState)
    let labels = try await rendered(view, in: host) { Self.shows($0, "Companion copy") }
    #expect(model.snapshot?.isHistoryLoaded("conv_1") == false)
    #expect(Self.shows(labels, "Companion copy"), "drawn: \(labels)")
    #expect(Self.shows(labels, L10n.Chats.Chats.Backend.History.loading), "drawn: \(labels)")

    backend.stage { $0.holdingMessages = false }
    try await waitUntil("history read") { model.snapshot?.isHistoryLoaded("conv_1") == true }
    await model.signOut()
  }
}
