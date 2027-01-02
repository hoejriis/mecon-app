import Foundation
@testable import MC1
import MC1Services
import MECONReaderAPI
import Testing

@Suite("Backend and radio in the header")
struct BackendHeaderStateTests {
  private static func signedIn() throws -> ReaderAccount.State {
    let json = #"""
    {"user": {"id": "usr_1", "display_name": "Synthetic"}, "contract_version": "1.0",
     "capabilities": {"devices": "available", "messaging": "available", "send": "available", "events": "available", "observations": "unavailable"},
     "csrf_token": "synthetic-csrf-token", "expires_at": "2030-01-01T00:00:00Z"}
    """#
    return try .signedIn(JSONDecoder().decode(Session.self, from: Data(json.utf8)))
  }

  // MARK: - The Backend's state

  @Test
  func `without a Backend the header names none`() {
    #expect(BackendHeaderState(state: .noEndpoint, syncStatus: nil, isOffline: false) == nil)
  }

  @Test
  func `a joined Deployment is a Backend before an endpoint is chosen`() {
    #expect(BackendHeaderState(state: .noEndpoint, syncStatus: nil, isOffline: false, isJoined: true) == .connecting)
    #expect(BackendHeaderState(state: .noEndpoint, syncStatus: nil, isOffline: true, isJoined: true) == .offline)
  }

  @Test
  func `signed in, the state is the event stream's`() throws {
    let expected: [(SyncStatus?, BackendHeaderState)] = [
      (nil, .connecting),
      (.connecting, .connecting),
      (.loading, .connecting),
      (.live(since: .now), .connected),
      (.reconnecting(attempt: 1, lastSyncedAt: nil), .reconnecting),
      (.reloading, .reconnecting),
      (.ended(.failed(.transport("synthetic"))), .stopped),
      (.ended(.signedOut), .signedOut),
      (.ended(.revoked), .signedOut),
      (.ended(.accountChanged), .signedOut)
    ]
    for (status, state) in expected {
      #expect(try BackendHeaderState(state: Self.signedIn(), syncStatus: status, isOffline: false) == state, "\(String(describing: status))")
    }
  }

  @Test
  func `only an open event stream reads as connected`() throws {
    #expect(try BackendHeaderState(state: Self.signedIn(), syncStatus: .live(since: .now), isOffline: true) == .offline)
    #expect(BackendHeaderState(state: .signedOut, syncStatus: .live(since: .now), isOffline: false) == .signedOut)
  }

  @Test
  func `a sign-in under way or ended is not signed in`() {
    let states: [ReaderAccount.State] = [
      .signedOut, .awaitingApproval(expiresAt: .now), .awaitingCode(expiresAt: .now, attemptsLeft: 2), .ended(.sessionExpired)
    ]
    for state in states {
      #expect(BackendHeaderState(state: state, syncStatus: nil, isOffline: false) == .signedOut)
    }
  }

  @Test
  func `each state reads differently`() {
    let texts = BackendHeaderState.allCases.map(\.text)
    #expect(Set(texts).count == texts.count)
    #expect(!texts.contains(""))
    #expect(BackendHeaderState.connected.title == "MECON Backend, Connected")
  }

  // MARK: - The radio beside a connected Backend

  @Test(arguments: [ConnectionActivity.Phase.reconnecting, .waitingToReconnect])
  func `a radio being looked for reads as not connected only beside a connected Backend`(phase: ConnectionActivity.Phase) {
    #expect(BackendHeaderState.hidesRadioSearch(phase: phase, backend: .connected))
    for backend in BackendHeaderState.allCases where backend != .connected {
      #expect(!BackendHeaderState.hidesRadioSearch(phase: phase, backend: backend), "\(backend)")
    }
    #expect(!BackendHeaderState.hidesRadioSearch(phase: phase, backend: nil))
  }

  @Test(arguments: [ConnectionActivity.Phase.connecting, .connected, .syncing, .ready])
  func `a connection the user started, and a connected radio, are shown as they are`(phase: ConnectionActivity.Phase) {
    #expect(!BackendHeaderState.hidesRadioSearch(phase: phase, backend: .connected))
  }

  @Test
  func `with no radio wanted there is no search to hide`() {
    #expect(!BackendHeaderState.hidesRadioSearch(phase: nil, backend: .connected))
  }

  // MARK: - Pills name their source

  @Test
  func `every pill names its source`() {
    let states: [StatusPillState] = [
      .connecting, .reconnecting, .waitingToReconnect, .syncing, .syncingMessages, .ready, .disconnected, .failed(message: "Synthetic")
    ]
    for state in states {
      #expect(StatusPillSource.radio.title(state) == L10n.Settings.MeconBackend.Header.Pill.radio(state.displayText))
      #expect(StatusPillSource.backend.title(state) == L10n.Settings.MeconBackend.Header.Pill.backend(state.displayText))
      #expect(StatusPillSource.radio.title(state) != StatusPillSource.backend.title(state))
      #expect(StatusPillSource.radio.title(state).contains(state.displayText))
    }
    #expect(StatusPillSource.radio.title(.hidden).isEmpty)
  }
}
