import Foundation
@testable import MC1
@testable import MC1Services
import MECONReaderAPI
import Testing

/// What the header shows while the app searches for a radio it lost (Issue #145), from an
/// `AppState` whose connection is really in its reconnect phase.
@Suite("The header while a radio is searched for", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct BackendHeaderRadioSearchTests {
  @Test
  func `beside a live Backend a lost radio reads as disconnected, without one as reconnecting`() async throws {
    let backend = try liveBackend()
    await backend.loadIfNeeded()
    try await waitUntil("the Backend is live") { backend.headerState == .connected }
    let live = backend.headerState

    let env = try await ConnectionLinkSwitchHarness.make()
    do {
      await env.bluetooth.simulateAutoReconnecting(deviceID: env.device.id)
      try await waitUntil("the lost radio is searched for") {
        env.manager.currentConnection == nil && env.manager.connectionActivity?.phase == .reconnecting
      }
      let app = env.appState
      let activity = try #require(env.manager.connectionActivity)
      let name = try #require(activity.targetName)

      // The search is there: with no Backend, or one that is not connected, the header shows it.
      for state in [nil, BackendHeaderState.offline, .reconnecting, .signedOut] {
        #expect(app.headerPillState(beside: state) == .reconnecting, "\(String(describing: state))")
        #expect(app.headerConnectionState(beside: state) == .connecting, "\(String(describing: state))")
        #expect(app.headerRadioTitle(beside: state) == activity.accessibilityValue, "\(String(describing: state))")
      }

      #expect(app.headerPillState(beside: live) == .disconnected)
      #expect(app.headerConnectionState(beside: live) == .disconnected)
      let title = L10n.Settings.BleStatus.accessibilityValue(name, L10n.Settings.BleStatus.Status.disconnected)
      #expect(app.headerRadioTitle(beside: live) == title)
      // The search itself goes on, and can still be stopped.
      #expect(env.manager.connectionActivity == activity)
      #expect(activity.stopTitle == L10n.Settings.BleStatus.stopReconnecting)
    } catch {
      await env.close()
      await backend.signOut()
      throw error
    }
    await env.close()
    await backend.signOut()
  }

  private func liveBackend() throws -> MeconBackendModel {
    let endpoint = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    let cookies = InMemorySessionCookieStore(initial: SessionCookie(value: "synthetic"))
    let fake = FakeBackend()
    return MeconBackendModel(account: ReaderAccount(
      endpointStore: InMemoryEndpointStore(initial: endpoint),
      cookieStores: { _ in cookies },
      makeClient: { url, _ in ReaderAPIClient(baseURL: url, transport: fake, eventTransport: fake) }
    ))
  }
}
