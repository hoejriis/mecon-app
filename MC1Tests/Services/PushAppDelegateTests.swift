import Foundation
@testable import MC1
import MECONReaderAPI
import os
import Testing
import UIKit

@Suite("Push handler")
@MainActor
struct PushAppDelegateTests {
  /// The payloads `scripts/push_sim.sh` sends to a simulator.
  private func payload(_ name: String) throws -> [AnyHashable: Any] {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Fixtures/push/\(name).apns")
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
    return try #require(object as? [String: Any])
  }

  @Test(arguments: ["refresh", "visible"], [true, false])
  func `a payload refreshes its conversation and logs the outcome`(name: String, signedIn: Bool) async throws {
    let backend = FakeBackend(signedIn: signedIn)
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let account = ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: backend, eventTransport: backend) }
    )
    let model = MeconBackendModel(account: account)
    model.pushSettleDelay = .milliseconds(200)
    let delegate = PushAppDelegate()
    delegate.model = { model }
    delegate.isInForeground = { _ in false }
    let userInfo = try payload(name)
    // Signed in, the app is already live when the push comes, as in the background; the push
    // must open the stream again, because a live stream that is left alone reads nothing new.
    var opensBefore = 0
    if signedIn {
      await model.loadIfNeeded()
      for _ in 0..<200 {
        if case .live = model.syncStatus { break }
        try await Task.sleep(for: .milliseconds(25))
      }
      guard case .live = model.syncStatus else {
        Issue.record("Timed out: the model did not go live")
        return
      }
      opensBefore = backend.eventOpens.count
    }

    let lines = OSAllocatedUnfairLock(initialState: [String]())
    let result = await MeconLog.$tap.withValue({ line in lines.withLock { $0.append(line) } }) {
      await withCheckedContinuation { continuation in
        delegate.application(.shared, didReceiveRemoteNotification: userInfo) { continuation.resume(returning: $0) }
      }
    }

    #expect(result == (signedIn ? .newData : .noData))
    // A handler that skipped the read would still log `refreshed`, after the settle delay.
    if signedIn { #expect(backend.eventOpens.count > opensBefore, "the push opened the stream again") }
    let outcome = signedIn ? "refreshed" : "nothing"
    #expect(lines.withLock { $0 }
      .contains("PushAppDelegate: push fetch result=\(outcome) conversation=conv_demo_1"))
    await model.signOut()
  }
}
