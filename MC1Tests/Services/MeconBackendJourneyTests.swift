import Foundation
@testable import MC1
import MECONReaderAPI
import Security
import SwiftUI
import Testing
import UIKit

/// The app's MECON Backend screens against a running Reader API Backend: the public facade
/// on its synthetic `two-fleets` world, with logins approved at once (`ci/backend-journey`).
/// Runs only when `MECON_READER_JOURNEY_URL` names the API root and
/// `MECON_READER_JOURNEY_CA` the facade's throwaway certificate (PEM); on CI they reach the
/// test host through xcodebuild's `TEST_RUNNER_` prefix.
private enum AppJourney {
  static var environment: [String: String] {
    ProcessInfo.processInfo.environment
  }

  static var baseURL: URL? {
    environment["MECON_READER_JOURNEY_URL"].flatMap(URL.init(string:))
  }

  static var anchor: SecCertificate? {
    guard let path = environment["MECON_READER_JOURNEY_CA"],
          let pem = try? String(contentsOfFile: path, encoding: .utf8)
    else { return nil }
    let base64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
    return Data(base64Encoded: base64).flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
  }

  static var isConfigured: Bool {
    baseURL != nil && environment["MECON_READER_JOURNEY_CA"] != nil
  }

  /// The app's model over an account that keeps its cookie in memory (the Keychain is not
  /// usable on the unsigned CI simulator) and trusts only the journey certificate.
  @MainActor
  static func model(anchor: SecCertificate) -> MeconBackendModel {
    let cookies = InMemorySessionCookieStore()
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(), cookieStores: { _ in cookies },
      makeClient: { baseURL, cookies in
        // The same settings as the transport's own session: ephemeral, private cookie jar.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .always
        configuration.httpShouldSetCookies = true
        configuration.urlCache = nil
        let session = URLSession(
          configuration: configuration, delegate: JourneyPinnedTrust(anchor: anchor), delegateQueue: nil
        )
        return ReaderAPIClient(baseURL: baseURL, transport: URLSessionTransport(cookieStore: cookies, session: session))
      }
    )
    return MeconBackendModel(account: account)
  }
}

/// Accepts a server whose chain ends in the one given certificate.
private final class JourneyPinnedTrust: NSObject, URLSessionDelegate, Sendable {
  let anchor: SecCertificate
  init(anchor: SecCertificate) {
    self.anchor = anchor
  }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
  ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
          let trust = challenge.protectionSpace.serverTrust
    else { return (.performDefaultHandling, nil) }
    SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
    SecTrustSetAnchorCertificatesOnly(trust, true)
    guard SecTrustEvaluateWithError(trust, nil) else { return (.cancelAuthenticationChallenge, nil) }
    return (.useCredential, URLCredential(trust: trust))
  }
}

@Suite(
  .enabled(if: AppJourney.isConfigured, "set MECON_READER_JOURNEY_URL and MECON_READER_JOURNEY_CA to run against a Backend"),
  .serialized
)
@MainActor
struct MeconBackendJourneyTests {
  /// Text only Alice may read in the synthetic world, and the title of her conversation with it.
  static let domain = ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_DOMAIN"] ?? "example.test"
  static let aliceOnly = ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_ALICE_TEXT"] ?? "hello alice (synthetic)"
  static let aliceConversation = "Bob (synthetic)"

  private func signedIn(_ email: String) async throws -> MeconBackendModel {
    let url = try #require(AppJourney.baseURL)
    let anchor = try #require(AppJourney.anchor, "MECON_READER_JOURNEY_CA is not a readable PEM certificate")
    let model = AppJourney.model(anchor: anchor)
    let saved = await model.useEndpoint(url.absoluteString)
    try #require(saved, "endpoint refused: \(model.errorText ?? "")")
    model.signIn(email: email)
    let deadline = ContinuousClock.now + .seconds(30)
    var confirmed = false
    while model.snapshot == nil, model.errorText == nil, ContinuousClock.now < deadline {
      if !confirmed, case .awaitingCode = model.state {
        // Draft 19: the test launcher relays the code the confirmed link's page would show.
        let code = try await Self.relayedCode(for: email)
        await model.confirm(code: code)
        confirmed = true
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    try #require(model.snapshot != nil, "no snapshot for \(email): \(model.state), \(model.errorText ?? "no error")")
    return model
  }

  /// The confirmation code the test launcher wrote for `email` (never logged).
  private static func relayedCode(for email: String) async throws -> String {
    let directory = try #require(
      ProcessInfo.processInfo.environment["MECON_READER_JOURNEY_CODES"],
      "sign-in asks for a code but MECON_READER_JOURNEY_CODES is not set"
    )
    let file = URL(fileURLWithPath: directory).appendingPathComponent(email)
    for _ in 0..<100 {
      if let code = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
         !code.isEmpty {
        return code
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("no relayed code for \(email)")
    throw CancellationError()
  }

  /// Hosts `view` in a window and returns the text it renders once `ready` holds.
  private func rendered(_ view: some View, until ready: ([String]) -> Bool) async throws -> [String] {
    let host = try SettingsTabHarness.make(connected: false)
    defer { host.tearDown() }
    host.window.rootViewController = UIHostingController(rootView: NavigationStack { view })
    host.window.makeKeyAndVisible()
    host.window.layoutIfNeeded()
    let read = { host.labels(in: host.window) + Self.accessibilityLabels(in: host.window) }
    _ = try await host.waitUntil { ready(read()) }
    return read()
  }

  /// Labels from the accessibility tree. SwiftUI text in a scroll view is there and not a
  /// subview, so the subview walk above misses a scrolling list's rows.
  private static func accessibilityLabels(in root: NSObject) -> [String] {
    var labels: [String] = []
    var seen = Set<ObjectIdentifier>()
    func visit(_ object: NSObject) {
      guard seen.insert(ObjectIdentifier(object)).inserted else { return }
      if let view = object as? UIView, view.accessibilityElementsHidden || view.isHidden { return }
      if let label = object.accessibilityLabel, !label.isEmpty { labels.append(label) }
      let count = object.accessibilityElementCount()
      if count != NSNotFound, count > 0 {
        for index in 0..<count {
          if let child = object.accessibilityElement(at: index) as? NSObject, child !== object { visit(child) }
        }
        return
      }
      if let elements = object.accessibilityElements, !elements.isEmpty {
        for case let child as NSObject in elements where child !== object {
          visit(child)
        }
        return
      }
      guard let view = object as? UIView else { return }
      for subview in view.subviews where subview.alpha > 0 {
        visit(subview)
      }
    }
    visit(root)
    return labels
  }

  private static func shows(_ labels: [String], _ text: String) -> Bool {
    labels.contains { $0.contains(text) }
  }

  @Test func `the Backend page and conversation show only the signed-in user's history`() async throws {
    let alice = try await signedIn("alice@\(Self.domain)")
    let carol = try await signedIn("carol@\(Self.domain)")

    // Alice's Backend page lists her conversation, and the conversation shows her message.
    let page = try await rendered(MeconBackendView(model: alice)) { Self.shows($0, Self.aliceConversation) }
    #expect(Self.shows(page, Self.aliceConversation))
    let conversation = try #require(alice.snapshot?.conversations.first { $0.title == Self.aliceConversation })
    let history = try await rendered(MeconConversationView(model: alice, conversationID: conversation.id)) {
      Self.shows($0, Self.aliceOnly)
    }
    #expect(Self.shows(history, Self.aliceOnly))

    // Carol, in the other fleet, sees neither on her page nor in any of her conversations.
    let carolSnapshot = try #require(carol.snapshot)
    #expect(!carolSnapshot.conversations.isEmpty)
    let carolPage = try await rendered(MeconBackendView(model: carol)) { labels in
      carolSnapshot.conversations.allSatisfy { Self.shows(labels, $0.title) }
    }
    #expect(!Self.shows(carolPage, Self.aliceConversation))
    for other in carolSnapshot.conversations {
      // Wait for her own messages, so the absence of Alice's is read from a rendered page.
      let own = carolSnapshot.history(of: other.id).map(\.content.text)
      #expect(!own.isEmpty)
      let labels = try await rendered(MeconConversationView(model: carol, conversationID: other.id)) { labels in
        own.allSatisfy { Self.shows(labels, $0) }
      }
      #expect(own.allSatisfy { Self.shows(labels, $0) })
      #expect(!Self.shows(labels, Self.aliceOnly))
    }

    await alice.signOut()
    await carol.signOut()
    #expect(alice.snapshot == nil)
    #expect(carol.snapshot == nil)
  }

  @Test func `Chats lists each user's Backend conversations and opening an unread one marks it read`() async throws {
    let alice = try await signedIn("alice@\(Self.domain)")
    let carol = try await signedIn("carol@\(Self.domain)")

    // With no Companion connected, Chats still lists the Backend's conversations.
    let aliceList = try await rendered(
      ChatsContentColumn(viewModel: ChatViewModel(), backendModel: alice).environment(\.appState, AppState())
    ) { Self.shows($0, Self.aliceConversation) }
    #expect(aliceList.contains(L10n.Chats.Chats.Backend.section), "labels: \(aliceList)")
    #expect(Self.shows(aliceList, Self.aliceConversation), "labels: \(aliceList); chats: \(alice.chats.map(\.title))")
    let carolChats = carol.chats
    #expect(!carolChats.isEmpty)
    let carolList = try await rendered(
      ChatsContentColumn(viewModel: ChatViewModel(), backendModel: carol).environment(\.appState, AppState())
    ) { labels in carolChats.allSatisfy { Self.shows(labels, $0.title) } }
    #expect(!Self.shows(carolList, Self.aliceConversation))

    // Opening an unread conversation shows its history, newest last, and marks it read.
    let unread = try #require(alice.chats.first { $0.unreadCount > 0 }, "the world gives each account an unread conversation")
    let newest = try #require(alice.snapshot?.history(of: unread.conversationID).first)
    // Wait while the view is on screen: its mark-read task ends when it disappears.
    let history = try await rendered(BackendChatView(model: alice, conversationID: unread.conversationID)) {
      Self.shows($0, newest.content.text) && alice.chats.first { $0.id == unread.id }?.unreadCount == 0
    }
    #expect(Self.shows(history, newest.content.text))
    #expect(Self.shows(history, L10n.Chats.Chats.Backend.readOnly))
    #expect(alice.chats.first { $0.id == unread.id }?.unreadCount == 0)

    await alice.signOut()
    await carol.signOut()
    #expect(alice.chats.isEmpty)
    #expect(carol.chats.isEmpty)
  }
}
