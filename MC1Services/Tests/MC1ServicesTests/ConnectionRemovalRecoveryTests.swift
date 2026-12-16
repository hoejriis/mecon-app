import Foundation
@testable import MC1Services
@testable import MeshCore
import MeshCoreTestSupport
import os
import Testing

@Suite("Removal authority and resource recovery", .serialized)
@MainActor
struct ConnectionRemovalRecoveryTests {
  @Test(arguments: [false, true], [false, true])
  func `failed unidentified handshake preserves removal`(
    internalDisconnect: Bool, unrelatedEndpoint: Bool
  ) async throws {
    let clock = TestClock()
    let env = try ConnectionManagerRadioTestHarness()
    env.manager.enqueueSessionClockForTesting(clock)
    let removedKey = unrelatedEndpoint ? Data(repeating: 0xA8, count: 32) : env.wifi.publicKey
    let saved = DeviceDTO.testDevice(publicKey: removedKey, isActive: false).copy {
      $0.connectionMethods = [.wifi(host: "radio.test", port: 5123, displayName: nil)]
    }
    var connecting: Task<ConnectionResult, Error>?
    do {
      try await env.manager.persistenceStore.saveDevice(saved)
      await env.wifi.holdReplies(for: .appStart)
      let handshakeFinished = OSAllocatedUnfairLock(initialState: false)
      let initial = Task { @MainActor in
        defer { handshakeFinished.withLock { $0 = true } }
        return try await env.connect(.wifi)
      }
      connecting = initial
      try await waitUntil {
        await env.wifi.sentData.contains { $0.first == CommandCode.appStart.rawValue }
      }
      #expect(env.manager.desiredRequest?.attempt?.identity.publicKey == nil)
      try await env.manager.deleteDevice(id: saved.id)
      let firstRequest = try #require(env.manager.desiredRequest)
      #expect(!firstRequest.removedIdentities.isEmpty)
      let deleted = try #require(await env.manager.persistenceStore.fetchDevice(publicKey: removedKey))
      #expect(deleted.connectionMethods.isEmpty)

      await env.wifi.simulateRemoteLoss()
      try await advanceParkedMatchedSessionClock(clock, observation: {
        await sessionClockObservation(radio: env.wifi, session: env.manager.session)
      }) {
        handshakeFinished.withLock { $0 }
      }
      let initialResult = await initial.result
      if case .success(.operational) = initialResult {
        Issue.record("The initial handshake must fail without acquiring identity")
      }
      await env.wifi.releaseAllGates()
      #expect(env.manager.currentConnection == nil)
      #expect(env.manager.connectionState == .disconnected)
      #expect(env.manager.connectionIntent.wantsConnection)
      #expect(env.manager.desiredRequest === firstRequest)
      if internalDisconnect {
        _ = await env.manager.disconnect(reason: .resyncFailed)
        #expect(env.manager.connectionIntent.wantsConnection)
      }

      await env.manager.checkWiFiConnectionHealth()
      await env.manager.retirementTask?.value
      await env.manager.metadataCommitTask?.value
      let remaining = try #require(await env.manager.persistenceStore.fetchDevice(publicKey: removedKey))
      #expect(remaining.radioID == saved.radioID)
      #expect(remaining.connectionMethods.isEmpty)
      #expect(!remaining.isActive)
      if unrelatedEndpoint {
        #expect(env.manager.connectionState == .ready)
        #expect(env.manager.connectedDevice?.publicKey == env.wifi.publicKey)
        #expect(env.manager.connectedDevice?.radioID != saved.radioID)
        #expect(env.manager.lastConnectedRadioID != saved.radioID)
      } else {
        #expect(env.manager.currentConnection == nil)
        #expect(!env.manager.connectionIntent.wantsConnection)
        #expect(env.manager.lastConnectedDeviceID == nil)
        #expect(env.manager.lastConnectedRadioID == nil)
        let explicit = try await env.connect(.wifi)
        #expect(env.manager.isCurrent(explicit))
        #expect(env.manager.connectedDevice?.radioID == saved.radioID)
      }
      let session = try #require(env.manager.session)
      let time = try await session.getTime()
      #expect(time.timeIntervalSince1970 > 0)
    } catch {
      await env.wifi.releaseAllGates()
      _ = await connecting?.result
      await env.close()
      throw error
    }
    await env.close()
  }

  @Test
  func `ACK buffered during app start resolves the restored owner before any retransmission`() async throws {
    let previousLogBuffer = DebugLogBuffer.shared
    defer { DebugLogBuffer.shared = previousLogBuffer }
    let env = try ConnectionManagerRadioTestHarness()
    env.manager.testNotificationSystemOperations = .init(
      setBadgeCount: { _ in }, deliveredRequests: { [] }, removeDeliveredNotifications: { _ in }
    )
    let radioID = UUID()
    try await env.manager.persistenceStore.saveDevice(.testDevice(
      id: env.deviceID, radioID: radioID, publicKey: env.ble.publicKey
    ))
    let contact = ContactDTO.testContact(radioID: radioID)
    try await env.manager.persistenceStore.saveContact(contact)
    await env.ble.setContact(contact.toContactFrame().toMeshContact())
    let message = MessageDTO.testDirectMessage(radioID: radioID, contactID: contact.id)
    try await env.manager.persistenceStore.saveMessage(message)
    let code = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let sentAt = Date().addingTimeInterval(-1)
    let row = PendingSendDTO(
      envelope: DirectMessageEnvelope(messageID: message.id, contactID: contact.id), radioID: radioID,
      ackCodes: [code], ackSentAt: sentAt, ackDeadline: sentAt.addingTimeInterval(60)
    )
    #expect(try await env.manager.persistenceStore.savePendingAcknowledgement(row, replacingPendingSendID: nil))
    var ack = Data([ResponseCode.ack.rawValue])
    ack.append(code)
    ack.append(contentsOf: [123, 0, 0, 0])
    await env.ble.setResponsePackets(for: .appStart, packets: [ack, selfInfoPacket(publicKey: env.ble.publicKey)])
    do {
      _ = try await env.connect(.bluetooth)
      let deadline = ContinuousClock.now.advanced(by: .seconds(5))
      while try await env.manager.persistenceStore.fetchMessage(id: message.id)?.status != .delivered {
        try #require(ContinuousClock.now < deadline, "The pre-start ACK must reach the restored owner")
        try await Task.sleep(for: .milliseconds(1))
      }
      #expect(try await env.manager.persistenceStore.fetchMessage(id: message.id)?.roundTripTime == 123)
      #expect(try await env.manager.persistenceStore.fetchPendingSends(radioID: radioID).isEmpty)
      #expect(await env.ble.sentData.allSatisfy { $0.first != CommandCode.sendMessage.rawValue })
    } catch {
      await env.close()
      throw error
    }
    await env.close()
  }

  @Test
  func `replacement radio waits for a submitted Tools write and retains only its source evidence`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness(wifiIsSameRadio: false) { harness in
      try await harness.connectBluetooth()
      let original = try #require(harness.manager.currentConnection)
      let stateA = original.services.settingsService.radioWiFiState
      let stateB = harness.manager.radioWiFiState(for: harness.deviceB.radioID)
      let stream = await original.services.settingsService.events()
      let consumer = harness.track(Task { for await _ in stream {} })
      await harness.bluetooth.holdNextSendCompletion()
      let write = harness.track(Task {
        try await original.services.settingsService.runCliCommand("set wifi.pwd synthetic-terminal")
      })
      try await waitUntil("Tools setter should reach actual physical completion gate") {
        await harness.bluetooth.sendCompletionIsHeld
      }
      #expect(await harness.bluetooth.cliCommands.contains("set wifi.pwd synthetic-terminal"))
      write.cancel()
      consumer.cancel()
      await consumer.value
      let replacement = harness.track(Task {
        try await harness.manager.connectViaWiFi(host: "radio.local", port: 4242)
      })
      try await waitUntil("replacement should retire the old publication") {
        harness.manager.currentConnection == nil && harness.manager.connectionTeardownCount > 0
      }
      #expect(await harness.wifi.connectCount == 0)
      #expect(!stateB.rebootPending)

      await harness.bluetooth.releaseSendCompletion()
      _ = await write.result
      _ = try await replacement.value

      #expect(harness.manager.connectedDevice?.radioID == harness.deviceB.radioID)
      #expect(harness.manager.connectionState == .ready)
      #expect(stateA.rebootPending)
      #expect(stateA.stableRevision() != nil)
      #expect(!stateB.rebootPending)
      #expect(harness.manager.services?.settingsService.radioWiFiState === stateB)
      try await harness.connectBluetooth()
      #expect(harness.manager.services?.settingsService.radioWiFiState === stateA)
      #expect(stateA.rebootPending)
    }
  }

  @Test
  func `retirement closes its captured socket before joining a blocked physical send`() async throws {
    let socket = DisconnectReleasedSocket()
    let binding = SessionTransportBinding()
    let session = MeshCoreSession(transport: SessionBoundTransport(transport: socket, binding: binding))
    let resource = ConnectionResource(binding: binding, transport: socket, session: session, wifi: socket, ble: nil)
    do {
      try await session.start(disconnectTransportOnFailure: false)
      await socket.holdNextSend()
      let waiter = Task { try await session.getTime() }
      try await waitUntil("physical send should remain active") { await socket.isSendHeld }
      waiter.cancel()
      await #expect(throws: CancellationError.self) { try await waiter.value }
      #expect(await socket.isSendHeld)
      #expect(await socket.disconnectCount == 0)

      let retirement = Task { await resource.retire(closePhysical: true) }
      try await waitUntil("captured socket close should release the actual send") {
        let closes = await socket.disconnectCount
        let held = await socket.isSendHeld
        return closes == 1 && !held
      }
      await retirement.value
      #expect(!binding.isActive)
      #expect(await session.subscriberCountForTest == 0)

      let successorBinding = SessionTransportBinding()
      let successor = MeshCoreSession(transport: SessionBoundTransport(transport: socket, binding: successorBinding))
      try await successor.start(disconnectTransportOnFailure: false)
      _ = try await successor.getTime()
      successorBinding.revoke()
      await successor.stop(disconnectTransport: false, drainExchanges: true)
      await socket.disconnect()
      await successorBinding.waitForQuiescence()
      await successor.waitForQuiescence()
    } catch {
      binding.revoke()
      await socket.disconnect()
      await session.stop(disconnectTransport: false)
      await binding.waitForQuiescence()
      await session.waitForQuiescence()
      throw error
    }
  }

  private func selfInfoPacket(publicKey: Data) -> Data {
    var reply = Data([ResponseCode.selfInfo.rawValue, 1, 22, 22])
    reply.append(publicKey)
    reply.append(Data(repeating: 0, count: 12))
    for value: UInt32 in [915_000, 125_000] {
      reply.append(withUnsafeBytes(of: value.littleEndian) { Data($0) })
    }
    reply.append(contentsOf: [7, 5])
    reply.append(contentsOf: "Test Radio".utf8)
    return reply
  }

  private actor DisconnectReleasedSocket: WiFiMeshTransport {
    private let radio = ConnectionTestRadioTransport()
    private var holdSend = false
    private var heldSend: CheckedContinuation<Void, Never>?
    private(set) var disconnectCount = 0
    var isSendHeld: Bool {
      heldSend != nil
    }

    var connectionInfo: (host: String, port: UInt16)? {
      ("radio.test", 5123)
    }

    var isConnected: Bool {
      get async { await radio.isConnected }
    }

    var receivedData: AsyncStream<Data> {
      get async { await radio.receivedData }
    }

    func setConnectionInfo(host: String, port: UInt16) {}
    func setDisconnectionHandler(_ handler: @escaping @Sendable (Error?, CFAbsoluteTime) -> Void) {}
    func connect() async throws {
      try await radio.connect()
    }

    func holdNextSend() {
      holdSend = true
    }

    func send(_ data: Data) async throws {
      try await radio.send(data)
      if holdSend {
        holdSend = false
        await withCheckedContinuation { heldSend = $0 }
      }
    }

    func disconnect() async {
      disconnectCount += 1
      let held = heldSend
      heldSend = nil
      held?.resume()
      await radio.disconnect()
    }
  }
}
