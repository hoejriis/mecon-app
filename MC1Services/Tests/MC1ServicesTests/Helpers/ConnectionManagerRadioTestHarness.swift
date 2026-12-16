import Foundation
@testable import MC1Services
import MeshCoreTestSupport
import os
import Testing

@MainActor
final class ConnectionManagerRadioTestHarness {
  let manager: ConnectionManager
  let ble: ConnectionTestRadioTransport
  let wifi: ConnectionTestRadioTransport
  let stateMachine = MockBLEStateMachine()
  let pairing = MockAccessorySetupKitService()
  let deviceID = UUID()
  /// Resync and reconnect delays. Session command timeouts must be enqueued per-session
  /// via `manager.enqueueSessionClockForTesting` and advanced through matched observation.
  let clock: TestClock?
  private let suite = "test.\(UUID().uuidString)"

  init(
    sameRadio: Bool = true,
    publicKey: Data = Data(repeating: 1, count: 32),
    clock: TestClock? = nil,
    firmwareVersion: UInt8 = 14,
    receptionStore: FileReceptionStore? = nil
  ) throws {
    self.clock = clock
    let store = try PersistenceStore.createContainer(inMemory: true)
    ble = ConnectionTestRadioTransport(publicKey: publicKey, firmwareVersion: firmwareVersion)
    let wifi = ConnectionTestRadioTransport(
      publicKey: sameRadio ? publicKey : Data(repeating: 2, count: 32), firmwareVersion: firmwareVersion
    )
    self.wifi = wifi
    pairing.isSessionActive = false
    let defaults = try #require(UserDefaults(suiteName: suite))
    manager = ConnectionManager(
      modelContainer: store, defaults: defaults, stateMachine: stateMachine, transport: ble,
      pairing: AccessorySetupPairingService(accessorySetupKit: pairing),
      reconnectionClock: clock, makeWiFiTransport: { wifi }, receptionStore: receptionStore
    )
  }

  /// Runs work whose backoff delays park on `clock` and, when a scoped `sessionClock` + `radio`
  /// are passed, advances only matched/unmatched session timeouts on that radio.
  func resultAdvancingClock<T: Sendable>(
    sessionClock: TestClock? = nil,
    radio: ConnectionTestRadioTransport? = nil,
    _ work: @escaping @MainActor @Sendable () async throws -> T
  ) async throws -> T {
    guard clock != nil || (sessionClock != nil && radio != nil) else { return try await work() }
    let slot = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
    let task = Task { @MainActor in
      let outcome: Result<T, Error>
      do { outcome = try await .success(work()) } catch { outcome = .failure(error) }
      slot.withLock { $0 = outcome }
    }
    try await waitUntil(timeout: .seconds(15), "clocked connection work should finish") { [clock, manager] in
      if slot.withLock({ $0 != nil }) { return true }
      if let clock, clock.sleeperCount > 0 { clock.advanceToNextSleep() }
      if let sessionClock, let radio {
        let session = manager.desiredRequest?.attempt?.resource?.session ?? manager.session
        let observation = await sessionClockObservation(radio: radio, session: session)
        advanceElapsedSessionTimeout(sessionClock, observation: observation)
      }
      return false
    }
    task.cancel()
    return try slot.withLock { try $0!.get() }
  }

  func connect(_ type: TransportType) async throws -> ConnectionResult {
    if type == .bluetooth { return try await manager.connect(to: deviceID, forceFullSync: true, forceReconnect: true) }
    return try await manager.connectViaWiFi(host: "radio.test", port: 5123, forceFullSync: true)
  }

  func close() async {
    await ble.releaseAllGates()
    await wifi.releaseAllGates()
    _ = await manager.disconnect(reason: .userInitiated)
    await manager.retirementTask?.value
    await manager.metadataCommitTask?.value
    UserDefaults().removePersistentDomain(forName: suite)
  }
}
