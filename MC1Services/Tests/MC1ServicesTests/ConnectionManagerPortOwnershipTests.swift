@preconcurrency import CoreBluetooth
import Foundation
@testable import MC1Services
@testable import MeshCore
import Testing

@Suite("ConnectionManager port ownership")
@MainActor
struct ConnectionManagerPortOwnershipTests {
  enum Entry: CaseIterable {
    case connect
    case bluetooth
    case wifi
    case simulator
  }

  enum LaunchOutcome: CaseIterable {
    case success
    case failure
    case cancellation
  }

  enum LaunchChoice: CaseIterable {
    case sameRadio
    case differentRadio
    case disconnect
  }

  @Test(.timeLimit(.minutes(1)), arguments: Entry.allCases)
  func `an older explicit entry waiting for retirement cannot replace a newer choice`(entry: Entry) async throws {
    let env = try ConnectionManagerRadioTestHarness()
    let retirement = MainActorTestGate()
    var older: Task<ConnectionResult, Error>?
    var newer: Task<ConnectionResult, Error>?
    do {
      _ = try await env.connect(.bluetooth)
      let initial = try #require(env.manager.currentConnection)
      env.manager.testConnectionTeardownHandler = { await retirement.wait() }
      older = Task {
        switch entry {
        case .connect:
          try await env.manager.connect(to: env.deviceID, forceFullSync: true, forceReconnect: true)
        case .bluetooth:
          try await env.manager.connectViaBluetooth(peripheralID: env.deviceID, forceFullSync: true)
        case .wifi:
          try await env.manager.connectViaWiFi(host: "older.test", port: 5123, forceFullSync: true)
        case .simulator:
          try await env.manager.simulatorConnect()
        }
      }
      try await waitUntil("the older choice must claim retirement before the newer choice arrives") { retirement.isWaiting }
      let oldRequest = try #require(env.manager.desiredRequest)
      #expect(oldRequest.id != initial.requestID)
      let nextID = UUID()
      newer = Task { try await env.manager.connect(to: nextID, forceFullSync: true, forceReconnect: true) }
      try await waitUntil("the newer choice must be admitted while predecessor retirement is held") {
        env.manager.desiredRequest?.target == .bluetooth(nextID)
      }
      let nextRequestID = env.manager.connectionRequestID
      #expect(env.manager.currentConnection == nil)
      #expect(env.manager.connectionIntent.wantsConnection)
      #expect(await env.ble.connectCount == 1)
      #expect(await env.wifi.connectCount == 0)
      retirement.open()
      let oldResult = try await #require(older).value
      #expect(!env.manager.isCurrent(oldResult))
      let result = try await #require(newer).value
      #expect(env.manager.isCurrent(result))
      #expect(env.manager.connectionRequestID == nextRequestID)
      #expect(env.manager.connectedDevice?.id == nextID)
      #expect(env.manager.lastConnectedDeviceID == nextID)
      #expect(env.manager.connectionState == .ready)
      #expect(env.manager.connectionTeardownCount == 0)
      #expect(await env.ble.connectCount == 2)
      #expect(await env.wifi.connectCount == 0)
      let current = try #require(env.manager.currentConnection)
      #expect(try await current.services.session.getTime().timeIntervalSince1970 > 0)
    } catch {
      retirement.open()
      older?.cancel()
      newer?.cancel()
      env.manager.testConnectionTeardownHandler = nil
      await env.ble.releaseAllGates()
      await env.wifi.releaseAllGates()
      _ = await older?.result
      _ = await newer?.result
      await env.close()
      throw error
    }
    env.manager.testConnectionTeardownHandler = nil
    await env.close()
  }

  @Test(.timeLimit(.minutes(1)))
  func `late capabilities drain before the same-radio successor sets its platform and pacing`() async throws {
    let env = try ConnectionManagerRadioTestHarness()
    let saved = DeviceDTO.testDevice(id: env.deviceID)
    try await env.manager.persistenceStore.saveDevice(saved)
    await env.ble.setResponsePackets(for: .deviceQuery, packets: [capabilities(model: "T1000-E")])
    await env.ble.holdReplies(for: .deviceQuery)
    let old = Task { try await env.connect(.bluetooth) }
    var replacement: Task<ConnectionResult, Error>?
    do {
      try await waitUntil("the old capability reply must be held after the actual query") {
        await env.ble.heldReplyCount(for: .deviceQuery) == 1
      }
      let request = try #require(env.manager.desiredRequest)
      let resource = try #require(request.attempt?.resource)
      await env.ble.setResponsePackets(for: .deviceQuery, packets: [capabilities(model: "Heltec V3")])
      replacement = Task { try await env.connect(.bluetooth) }
      try await waitUntil("the same-radio successor must revoke the old attempt") {
        env.manager.connectionRequestID != request.id
      }
      #expect(!resource.binding.isActive)
      #expect(env.manager.currentConnection == nil)
      #expect(env.manager.detectedPlatform == .unknown)
      #expect(await env.ble.connectCount == 1)
      await env.ble.releaseReplies(for: .deviceQuery)
      _ = await old.result
      let result = try await #require(replacement).value
      #expect(env.manager.isCurrent(result))
      let current = try #require(env.manager.currentConnection)
      #expect(current.device.id == env.deviceID)
      #expect(current.device.radioID == saved.radioID)
      #expect(current.device.manufacturerName == "Heltec V3")
      #expect(env.manager.detectedPlatform == .esp32)
      #expect(await env.stateMachine.writePacingDelay == DevicePlatform.esp32.recommendedWritePacing)
      #expect(await env.ble.connectCount == 2)
      #expect(await resource.session.subscriberCountForTest == 0)
      #expect(try await current.services.session.getTime().timeIntervalSince1970 > 0)
    } catch {
      old.cancel()
      replacement?.cancel()
      await env.ble.releaseAllGates()
      _ = await old.result
      _ = await replacement?.result
      await env.close()
      throw error
    }
    await env.close()
  }

  @Test(.timeLimit(.minutes(1)), arguments: LaunchOutcome.allCases, LaunchChoice.allCases)
  func `held launch activation result cannot dispatch after a newer explicit choice`(
    outcome: LaunchOutcome, choice: LaunchChoice
  ) async throws {
    let suite = "test.launch.preflight.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(true, forKey: PersistenceStore.radioIDMigrationKey)
    let pairing = Pairing(outcome: outcome)
    let ble = ConnectionTestRadioTransport()
    let stateMachine = MockBLEStateMachine()
    let manager = try ConnectionManager(
      modelContainer: PersistenceStore.createContainer(inMemory: true), defaults: defaults,
      stateMachine: stateMachine, transport: ble, pairing: pairing
    )
    let saved = DeviceDTO.testDevice().copy {
      $0.connectionMethods = [.bluetooth(peripheralUUID: $0.id, displayName: nil)]
    }
    try await manager.persistenceStore.saveDevice(saved)
    manager.testLastConnectedDeviceID = saved.id
    manager.setTestState(connectionIntent: .wantsConnection())
    let activation = Task { await manager.activate() }
    do {
      try await waitUntil("launch must suspend in its actual pairing activation preflight") { pairing.isWaiting }
      let current: ConnectionSnapshot?
      switch choice {
      case .sameRadio, .differentRadio:
        let target = choice == .sameRadio ? saved.id : UUID()
        if choice == .differentRadio { await ble.setPublicKey(Data(repeating: 2, count: 32), for: target) }
        let result = try await manager.connect(to: target, forceFullSync: true, forceReconnect: true)
        #expect(manager.isCurrent(result))
        current = try #require(manager.currentConnection)
        #expect((current?.device.radioID == saved.radioID) == (choice == .sameRadio))
      case .disconnect:
        _ = await manager.disconnect(reason: .userInitiated)
        current = nil
      }
      let expectedRequest = manager.connectionRequestID
      let expectedState = manager.connectionState
      let expectedIntent = manager.connectionIntent
      let connects = await ble.connectCount
      let closes = await ble.disconnectCount
      if outcome == .cancellation { activation.cancel() }
      pairing.release()
      await activation.value
      #expect(manager.connectionRequestID == expectedRequest)
      #expect(manager.connectionState == expectedState)
      #expect(manager.connectionIntent == expectedIntent)
      #expect(await ble.connectCount == connects)
      #expect(await ble.disconnectCount == closes)
      #expect(!manager.isReconnectionWatchdogRunning)
      if let current {
        #expect(manager.isCurrent(current))
        #expect(try await current.services.session.getTime().timeIntervalSince1970 > 0)
      } else {
        #expect(manager.currentConnection == nil)
        #expect(manager.connectionIntent.isUserDisconnected)
        #expect(await ble.sentData.isEmpty)
      }
    } catch {
      pairing.release()
      activation.cancel()
      await activation.value
      await ble.releaseAllGates()
      _ = await manager.disconnect(reason: .userInitiated)
      await manager.retirementTask?.value
      await manager.metadataCommitTask?.value
      UserDefaults().removePersistentDomain(forName: suite)
      throw error
    }
    _ = await manager.disconnect(reason: .userInitiated)
    await manager.retirementTask?.value
    await manager.metadataCommitTask?.value
    UserDefaults().removePersistentDomain(forName: suite)
  }

  @Test(.timeLimit(.minutes(1)))
  func `unpublished candidate cannot advance persisted sends when its successor becomes ready`() async throws {
    let env = try ConnectionManagerRadioTestHarness(sameRadio: false)
    let selection = MainActorTestGate()
    let radioID = UUID()
    let device = DeviceDTO.testDevice(id: env.deviceID, radioID: radioID, publicKey: env.ble.publicKey)
    try await env.manager.persistenceStore.saveDevice(device)
    let contact = ContactDTO.testContact(radioID: radioID)
    try await env.manager.persistenceStore.saveContact(contact)
    let message = MessageDTO(from: Message(
      radioID: radioID, contactID: contact.id, text: "pending before replacement", timestamp: 1_700_000_000
    ))
    try await env.manager.persistenceStore.saveMessage(message)
    try await env.manager.persistenceStore.upsertPendingSend(PendingSendDTO(
      envelope: DirectMessageEnvelope(messageID: message.id, contactID: contact.id), radioID: radioID
    ))
    let original = try #require(try await env.manager.persistenceStore.fetchPendingSendsForMessage(messageID: message.id).first)
    var firstSelection = true
    env.manager.testConnectionSelectionHandler = { _ in
      if firstSelection {
        firstSelection = false
        await selection.wait()
      }
    }
    let first = Task { try await env.connect(.bluetooth) }
    var replacement: Task<ConnectionResult, Error>?
    do {
      try await waitUntil("old preparation must reach metadata selection before publication") { selection.isWaiting }
      let request = try #require(env.manager.desiredRequest)
      let attempt = try #require(request.attempt)
      let prepared = try #require(attempt.preparedServices)
      #expect(env.manager.currentConnection == nil)
      replacement = Task { try await env.connect(.wifi) }
      try await waitUntil("replacement must synchronously revoke its predecessor") {
        env.manager.connectionRequestID != request.id
      }
      #expect(!attempt.binding.isActive)
      #expect(await env.wifi.connectCount == 0)
      let held = try #require(try await env.manager.persistenceStore.fetchPendingSendsForMessage(messageID: message.id).first)
      #expect(held.attemptCount == original.attemptCount)
      selection.open()
      _ = await first.result
      let result = try await #require(replacement).value
      #expect(env.manager.isCurrent(result))
      let current = try #require(env.manager.currentConnection)
      #expect(env.manager.connectionState == .ready)
      #expect(current.device.radioID != radioID)
      #expect(!prepared.isAcceptingRuntimeWork)
      #expect(prepared.chatSendQueueService.isRetiredForTesting)
      let after = try #require(try await env.manager.persistenceStore.fetchPendingSendsForMessage(messageID: message.id).first)
      #expect(after.attemptCount == original.attemptCount)
      #expect(await env.ble.sentData.allSatisfy { $0.first != CommandCode.sendMessage.rawValue })
      #expect(try await current.services.session.getTime().timeIntervalSince1970 > 0)
      #expect(await prepared.session.subscriberCountForTest == 0)
    } catch {
      selection.open()
      first.cancel()
      replacement?.cancel()
      env.manager.testConnectionSelectionHandler = nil
      await env.ble.releaseAllGates()
      await env.wifi.releaseAllGates()
      _ = await first.result
      _ = await replacement?.result
      await env.close()
      throw error
    }
    env.manager.testConnectionSelectionHandler = nil
    await env.close()
  }

  @Test(arguments: [false, true], [false, true])
  func `actual completed adoption reconciles after its origin read resumes`(newerCycleWhileHeld: Bool, restoring: Bool) async throws {
    let harness = try await BLEAdoptionTestHarness.make()
    let manager = harness.manager
    let deviceID = harness.ble.peripheral.identifier
    var connection: Task<ConnectionResult, Error>?
    do {
      if restoring {
        await harness.ble.machine.handleRestoredPeripheral(harness.ble.peripheral)
        try await harness.awaitCondition {
          harness.handledEvents.contains { if case .autoReconnecting = $0 { return true }; return false }
        }
      }
      let connecting = Task { try await manager.connect(to: deviceID, forceFullSync: true, forceReconnect: false) }
      connection = connecting
      try await harness.awaitCondition { await harness.transport.originReadIsHeld }
      #expect(await harness.ble.machine.currentPhase.name == "autoReconnecting")
      #expect(manager.desiredRequest?.physicalOrigin == nil)
      let originalOrigin = try #require(await harness.transport.capturedOrigin)
      await harness.completeAdoptionDiscovery()
      try await harness.awaitCondition {
        harness.handledEvents.contains { event in
          if case .reconnected = event { return event.origin.generation == originalOrigin.generation }
          return false
        }
      }
      #expect(await harness.ble.machine.isConnected)
      #expect(manager.session == nil)
      #expect(await harness.firmware.sentData.isEmpty)

      if newerCycleWhileHeld {
        harness.ble.native.peripheralState = .disconnected
        await harness.ble.machine.handleDidDisconnect(
          harness.ble.peripheral, timestamp: CFAbsoluteTimeGetCurrent(), isReconnecting: true, error: nil
        )
        try await harness.awaitCondition {
          manager.desiredRequest?.physicalOrigin?.generation == originalOrigin.generation + 1
        }
        let newerCycle = manager.reconnectionCoordinator.currentCycle
        await harness.transport.releaseOrigin()
        _ = try await connecting.value
        let acceptedGeneration = manager.desiredRequest?.physicalOrigin?.generation
        let expectedGeneration = originalOrigin.generation + 1
        #expect(acceptedGeneration == expectedGeneration,
                "An older adoption origin read cannot replace the accepted newer generation")
        #expect(manager.reconnectionCoordinator.currentCycle == newerCycle)
        await manager.handleBLELifecycleEvent(.reconnected(originalOrigin))
        #expect(manager.session == nil)
        harness.ble.native.peripheralState = .connected
        await harness.ble.machine.handleDidConnect(harness.ble.peripheral)
        await harness.completeAdoptionDiscovery()
      } else {
        await harness.transport.releaseOrigin()
      }
      let outcome = try await connecting.value
      #expect(manager.isCurrent(outcome))
      let automaticallyReady = await harness.observedBeforeDeadline { manager.connectionState == .ready && manager.session != nil }
      #expect(automaticallyReady, "The current source cycle must automatically rebuild a session after origin capture")
      guard automaticallyReady else { throw BLESetupRetirementHarness.WaitError.expired }
      let session = try #require(manager.session)
      _ = try await session.getTime()
      #expect(await harness.firmware.timeReads > 0)
      #expect(harness.ble.native.connectCount == 0)
      #expect(manager.connectedDevice?.id == deviceID)
    } catch {
      await harness.transport.releaseOrigin()
      _ = await connection?.result
      await harness.close()
      throw error
    }
    await harness.close()
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func `TCP successor waits for native candidate retirement and survives late BLE loss`(sameRadio: Bool) async throws {
    let run = try await NativeConnectionPortHarness()
    let peer = try await ConnectionLoopbackRadioPeer.make(publicKey: Data(repeating: sameRadio ? 1 : 2, count: 32))
    let gate = MainActorTestGate()
    var firstSelection = true
    run.manager.testConnectionSelectionHandler = { _ in
      guard firstSelection else { return }
      firstSelection = false
      await gate.wait()
    }
    let first = Task { try await run.manager.connectViaBluetooth(peripheralID: run.native.deviceID) }
    var replacement: Task<ConnectionResult, Error>?
    do {
      try await waitUntil("native candidate must reach metadata selection before publication") { gate.arrived }
      let oldRequest = try #require(run.manager.desiredRequest)
      let attempt = try #require(oldRequest.attempt)
      let resource = try #require(attempt.resource)
      let prepared = try #require(attempt.preparedServices)
      let capturedOrigin = try #require(oldRequest.physicalOrigin)
      let port = try #require(await peer.port)
      #expect(run.manager.installedLink == nil)
      replacement = Task { try await run.manager.connectViaWiFi(host: "127.0.0.1", port: port) }
      try await waitUntil("TCP admission must revoke the old candidate immediately") {
        run.manager.connectionRequestID != oldRequest.id
      }
      #expect(!attempt.binding.isActive)
      #expect(run.manager.installedLink == nil)
      #expect(await peer.acceptedCount == 0)
      gate.open()
      let oldResult = try await first.value
      #expect(!run.manager.isCurrent(oldResult))
      let result = try await #require(replacement).value
      #expect(run.manager.isCurrent(result))
      let current = try #require(run.manager.installedLink)
      run.remember(current)
      #expect(run.manager.connectionState == .ready)
      #expect(current.target.transportType == .wifi)
      #expect(current.resource !== resource)
      #expect(current.resource.binding.isActive)
      #expect(current.services !== prepared)
      #expect(current.device.publicKey == Data(repeating: sameRadio ? 1 : 2, count: 32))
      #expect((current.device.id == run.native.deviceID) == sameRadio)
      #expect((current.device.radioID == prepared.chatSendQueueService.radioID) == sameRadio)
      #expect(current.device.radioID == current.services.chatSendQueueService.radioID)
      #expect(!prepared.isAcceptingRuntimeWork)
      #expect(await resource.session.subscriberCountForTest == 0)
      #expect(await run.machine.currentAppSessionLiveDeviceID == nil)
      #expect(await peer.acceptedCount == 1)
      let closes = run.native.cancellationCount
      #expect(closes == 1)
      let requestID = run.manager.connectionRequestID
      await run.manager.handleBLELifecycleEvent(.disconnected(capturedOrigin, error: .authenticationFailed))
      #expect(run.manager.connectionRequestID == requestID)
      #expect(run.manager.installedLink === current)
      #expect(current.resource.binding.isActive)
      #expect(run.native.cancellationCount == closes)
      #expect(try await current.resource.session.getBattery().level == 3700)
      #expect(try await current.resource.session.getTime().timeIntervalSince1970 > 0)
      #expect(await peer.acceptedCount == 1)
    } catch {
      gate.open()
      first.cancel()
      replacement?.cancel()
      _ = await first.result
      _ = await replacement?.result
      await run.close()
      await peer.close()
      throw error
    }
    run.manager.testConnectionSelectionHandler = nil
    await run.close()
    await peer.close()
    #expect(await peer.stopped)
  }

  private func capabilities(model: String) -> Data {
    let modelOffset = 20
    var packet = Data(repeating: 0, count: 80)
    packet[0] = ResponseCode.deviceInfo.rawValue
    packet[1] = 14
    packet[2] = 1
    packet[3] = 1
    let bytes = Data(model.utf8.prefix(40))
    packet.replaceSubrange(modelOffset..<(modelOffset + bytes.count), with: bytes)
    return packet
  }

  @MainActor
  private final class Pairing: DevicePairingService {
    enum Failure: Error { case unavailable }
    weak var delegate: (any DevicePairingDelegate)?
    let isSessionActive = false
    let registeredDeviceCount = 0
    let hasSystemPairingRegistry = false
    let supportsSystemRename = false
    private let outcome: LaunchOutcome
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    var isWaiting: Bool {
      continuation != nil
    }

    init(outcome: LaunchOutcome) {
      self.outcome = outcome
    }

    func activate() async throws {
      if !isOpen { await withCheckedContinuation { continuation = $0 } }
      switch outcome {
      case .success: return
      case .failure: throw Failure.unavailable
      case .cancellation: throw CancellationError()
      }
    }

    func release() {
      isOpen = true
      continuation?.resume()
      continuation = nil
    }

    func discoverDevice() async throws -> UUID {
      throw CancellationError()
    }

    func isDeviceConnectable(_ id: UUID) -> Bool {
      true
    }

    func registeredDeviceInfos() -> [(id: UUID, name: String)] {
      []
    }

    func removeDevice(_ id: UUID) async throws {}
    func renameDevice(_ id: UUID) async throws {}
    func clearStaleRegistrations() async {}
  }
}
