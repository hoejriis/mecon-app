@preconcurrency import CoreBluetooth
import Foundation
@testable import MC1Services
@testable import MeshCore
import os
import Testing

@Suite("Retirement contract BLE admission")
@MainActor
struct BLERetirementTests {
  @Test
  func `partially submitted pipeline drains its accepted reply after revoking the next unsent frame`() async throws {
    let harness = await BLESetupRetirementHarness.make()
    let binding = SessionTransportBinding()
    let view = try await harness.connect(binding: binding)
    let session = MeshCoreSession(
      transport: view,
      configuration: SessionConfiguration(channelPipelineIdleTimeout: 10, channelPipelineHardTimeout: 10)
    )
    let resource = ConnectionResource(binding: binding, transport: harness.adapter, session: session, wifi: nil, ble: harness.adapter)
    var pipeline: Task<(received: [ChannelInfo], missing: [UInt8]), Error>?
    var retirement: Task<Void, Never>?
    do {
      try await harness.start(session)
      let peripheral = harness.peripheral
      harness.native.setWriteHandler { data in
        if data.first == CommandCode.getChannel.rawValue {
          harness.native.isReadyToWrite = false
        }
      }
      pipeline = Task { try await session.getChannels(indices: [0, 1]) }
      try await harness.awaitCondition { await harness.machine.isAwaitingWriteWithoutResponseReady }
      #expect(harness.native.writePayloads.filter { $0.first == CommandCode.getChannel.rawValue }.count == 1)
      pipeline?.cancel()
      let retired = OSAllocatedUnfairLock(initialState: false)
      retirement = Task {
        await resource.retire(closePhysical: false)
        retired.withLock { $0 = true }
      }
      let unsentReleased = await harness.observedBeforeDeadline {
        await !harness.machine.isAwaitingWriteWithoutResponseReady
      }
      #expect(unsentReleased)
      guard unsentReleased else { throw BLESetupRetirementHarness.WaitError.expired }
      #expect(!retired.withLock { $0 }, "A submitted frame retains the exchange until its reply or original timeout")
      #expect(harness.native.cancellationCount == 0)
      var reply = Data([ResponseCode.channelInfo.rawValue, 0])
      reply.append(Data(repeating: 0, count: 32 + 16))
      await harness.inject(reply)
      try await harness.awaitCondition { retired.withLock { $0 } }
      await retirement?.value
      _ = await pipeline?.result
      #expect(harness.native.writePayloads.filter { $0.first == CommandCode.getChannel.rawValue }.count == 1)
      #expect(await session.subscriberCountForTest == 0)
      harness.native.setWriteHandler(nil)
      harness.native.isReadyToWrite = true
      let nextBinding = SessionTransportBinding()
      let nextView = await harness.adapter.makeSessionTransport(deviceID: peripheral.identifier, binding: nextBinding)
      await harness.adapter.refreshDataStream(sessionBinding: nextBinding)
      let next = MeshCoreSession(transport: nextView)
      try await harness.start(next)
      let probe = Task { try await next.factoryReset() }
      do {
        try await harness.awaitCondition { await harness.machine.setupWriteIsPending }
        await harness.completeWrite()
        await harness.inject(Data([ResponseCode.ok.rawValue]))
        try await probe.value
      } catch {
        await harness.machine.shutdown()
        _ = await probe.result
        await next.stop(disconnectTransport: false)
        throw error
      }
      nextBinding.revoke()
      await next.stop(disconnectTransport: false, drainExchanges: true)
      await next.waitForQuiescence()
      await harness.adapter.disconnect(sessionBinding: nextBinding)
    } catch {
      harness.native.setWriteHandler(nil)
      await harness.machine.shutdown()
      _ = await pipeline?.result
      await retirement?.value
      await session.stop(disconnectTransport: false)
      await session.waitForQuiescence()
      throw error
    }
    await harness.machine.shutdown()
  }

  @Test(arguments: [false, true])
  func `retirement releases the first unsent pipeline write without a readiness callback`(closePhysical: Bool) async throws {
    let harness = await BLESetupRetirementHarness.make()
    let binding = SessionTransportBinding()
    let view = try await harness.connect(binding: binding)
    let session = MeshCoreSession(transport: view, configuration: SessionConfiguration(defaultTimeout: 10))
    let resource = ConnectionResource(binding: binding, transport: harness.adapter, session: session, wifi: nil, ble: harness.adapter)
    var pipeline: Task<(received: [ChannelInfo], missing: [UInt8]), Error>?
    var retirement: Task<Void, Never>?
    var successor: MeshCoreSession?
    do {
      try await harness.start(session)
      let writesBeforePipeline = harness.native.writePayloads
      harness.native.isReadyToWrite = false
      pipeline = Task { try await session.getChannels(indices: [0, 1]) }
      try await harness.awaitCondition { await harness.machine.isAwaitingWriteWithoutResponseReady }
      #expect(harness.native.writePayloads == writesBeforePipeline)

      let retired = OSAllocatedUnfairLock(initialState: false)
      retirement = Task {
        await resource.retire(closePhysical: closePhysical)
        retired.withLock { $0 = true }
      }
      let completed = await harness.observedBeforeDeadline { retired.withLock { $0 } }
      #expect(completed, "Revocation must release a frame that has never reached the peripheral")
      guard completed else { throw BLESetupRetirementHarness.WaitError.expired }
      await retirement?.value
      _ = await pipeline?.result
      #expect(harness.native.writePayloads == writesBeforePipeline)
      #expect(await !harness.machine.isAwaitingWriteWithoutResponseReady)
      #expect(await session.subscriberCountForTest == 0)
      #expect(harness.native.cancellationCount == (closePhysical ? 1 : 0))

      harness.native.isReadyToWrite = true
      let nextBinding = SessionTransportBinding()
      let nextView: SessionBoundTransport
      if closePhysical {
        nextView = try await harness.connect(binding: nextBinding)
      } else {
        nextView = await harness.adapter.makeSessionTransport(deviceID: harness.peripheral.identifier, binding: nextBinding)
        await harness.adapter.refreshDataStream(sessionBinding: nextBinding)
      }
      let nextSession = MeshCoreSession(transport: nextView, configuration: SessionConfiguration(defaultTimeout: 2))
      successor = nextSession
      try await harness.start(nextSession)
      let probe = Task { try await nextSession.factoryReset() }
      do {
        try await harness.awaitCondition { await harness.machine.setupWriteIsPending }
        await harness.completeWrite()
        await harness.inject(Data([ResponseCode.ok.rawValue]))
        try await probe.value
      } catch {
        await harness.machine.shutdown()
        _ = await probe.result
        throw error
      }
      #expect(nextBinding.isActive)
      #expect(await nextSession.subscriberCountForTest == 0)
      nextBinding.revoke()
      await nextSession.stop(disconnectTransport: false, drainExchanges: true)
      await nextSession.waitForQuiescence()
      await harness.adapter.disconnect(sessionBinding: nextBinding)
    } catch {
      await harness.machine.shutdown()
      _ = await pipeline?.result
      await retirement?.value
      await session.stop(disconnectTransport: false)
      await successor?.stop(disconnectTransport: false)
      await session.waitForQuiescence()
      await successor?.waitForQuiescence()
      throw error
    }
    await harness.machine.shutdown()
  }

  enum ReadinessCallback: CaseIterable, Sendable {
    case stalePeripheral
    case stillBackpressuredCurrentPeripheral
    case stalePeripheralWhileCurrentReady
  }

  @Test(arguments: ReadinessCallback.allCases)
  func `only current ready callback can release bs pipeline`(_ callback: ReadinessCallback) async throws {
    let harness = await BLESetupRetirementHarness.make()
    let peripheral = harness.peripheral
    let binding = SessionTransportBinding()
    let view = try await harness.connect(binding: binding)
    let session = MeshCoreSession(transport: view)
    let seen = OSAllocatedUnfairLock(initialState: Set<UUID>())
    let stale = BLETransportHarness()
    stale.peripheralState = .disconnected
    stale.isReadyToWrite = true
    let oldPeripheral = stale.peripheral
    let callbackPeripheral = callback == .stillBackpressuredCurrentPeripheral ? peripheral : oldPeripheral
    let callbackDeviceID = callbackPeripheral.identifier
    await harness.machine.observeReadinessCallbacksForContract { id in
      seen.withLock { _ = $0.insert(id) }
    }
    let delegate = await harness.machine.delegateHandler
    delegate.stateMachine = harness.machine
    var pipeline: Task<(received: [ChannelInfo], missing: [UInt8]), Error>?
    do {
      try await harness.start(session)
      let before = harness.native.writePayloads
      harness.native.isReadyToWrite = false
      pipeline = Task { try await session.getChannels(indices: [0]) }
      try await harness.awaitCondition { await harness.machine.isAwaitingWriteWithoutResponseReady }
      if callback == .stalePeripheralWhileCurrentReady {
        harness.native.isReadyToWrite = true
      }
      delegate.peripheralIsReady(toSendWriteWithoutResponse: callbackPeripheral)
      try await harness.awaitCondition { seen.withLock { $0.contains(callbackDeviceID) } }
      #expect(await harness.machine.isAwaitingWriteWithoutResponseReady)
      #expect(harness.native.writePayloads == before)
      #expect(binding.isActive)

      harness.native.isReadyToWrite = true
      delegate.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
      try await harness.awaitCondition {
        harness.native.writePayloads.count == before.count + 1
      }
      var reply = Data([ResponseCode.channelInfo.rawValue, 0])
      reply.append(Data(repeating: 0, count: 32 + 16))
      await harness.inject(reply)
      let result = try await #require(pipeline).value
      #expect(result.received.map(\.index) == [0])
      let probe = Task { try await session.factoryReset() }
      do {
        try await harness.awaitCondition { await harness.machine.setupWriteIsPending }
        await harness.completeWrite()
        await harness.inject(Data([ResponseCode.ok.rawValue]))
        try await probe.value
      } catch {
        await harness.machine.shutdown()
        _ = await probe.result
        throw error
      }
    } catch {
      await harness.machine.shutdown()
      _ = await pipeline?.result
      await session.stop(disconnectTransport: false)
      await session.waitForQuiescence()
      throw error
    }
    binding.revoke()
    await session.stop(disconnectTransport: false, drainExchanges: true)
    await session.waitForQuiescence()
    await harness.adapter.disconnect(sessionBinding: binding)
    await harness.machine.shutdown()
    #expect(await session.subscriberCountForTest == 0)
  }

  @Test
  func `a retired resource cannot release bs readiness waiter`() async throws {
    let harness = await BLESetupRetirementHarness.make()
    let peripheral = harness.peripheral
    let oldBinding = SessionTransportBinding()
    let oldView = try await harness.connect(binding: oldBinding)
    let oldSession = MeshCoreSession(transport: oldView)
    let oldResource = ConnectionResource(
      binding: oldBinding, transport: harness.adapter, session: oldSession,
      wifi: nil, ble: harness.adapter
    )
    var current: MeshCoreSession?
    var pipeline: Task<(received: [ChannelInfo], missing: [UInt8]), Error>?
    do {
      try await harness.start(oldSession)
      await oldResource.retire(closePhysical: false)
      let currentBinding = SessionTransportBinding()
      let currentView = await harness.adapter.makeSessionTransport(
        deviceID: peripheral.identifier, binding: currentBinding
      )
      await harness.adapter.refreshDataStream(sessionBinding: currentBinding)
      let session = MeshCoreSession(transport: currentView)
      current = session
      try await harness.start(session)
      let before = harness.native.writePayloads
      harness.native.isReadyToWrite = false
      pipeline = Task { try await session.getChannels(indices: [0]) }
      try await harness.awaitCondition { await harness.machine.isAwaitingWriteWithoutResponseReady }
      await oldResource.retire(closePhysical: true)
      #expect(await harness.machine.isAwaitingWriteWithoutResponseReady)
      #expect(harness.native.writePayloads == before)
      #expect(currentBinding.isActive)
      #expect(harness.native.cancellationCount == 0)

      harness.native.isReadyToWrite = true
      let delegate = await harness.machine.delegateHandler
      delegate.stateMachine = harness.machine
      delegate.peripheralIsReady(toSendWriteWithoutResponse: peripheral)
      try await harness.awaitCondition { harness.native.writePayloads.count == before.count + 1 }
      var reply = Data([ResponseCode.channelInfo.rawValue, 0])
      reply.append(Data(repeating: 0, count: 32 + 16))
      await harness.inject(reply)
      #expect(try await #require(pipeline).value.received.map(\.index) == [0])
      let probe = Task { try await session.factoryReset() }
      do {
        try await harness.awaitCondition { await harness.machine.setupWriteIsPending }
        await harness.completeWrite()
        await harness.inject(Data([ResponseCode.ok.rawValue]))
        try await probe.value
      } catch {
        await harness.machine.shutdown()
        _ = await probe.result
        throw error
      }
      currentBinding.revoke()
      await session.stop(disconnectTransport: false, drainExchanges: true)
      await session.waitForQuiescence()
      await harness.adapter.disconnect(sessionBinding: currentBinding)
    } catch {
      await harness.machine.shutdown()
      _ = await pipeline?.result
      await oldSession.stop(disconnectTransport: false)
      await current?.stop(disconnectTransport: false)
      await oldSession.waitForQuiescence()
      await current?.waitForQuiescence()
      throw error
    }
    await harness.machine.shutdown()
  }

  @Test(arguments: [false, true])
  func `owned close cancels cached dial and discovery before joining setup`(discoveryStarted: Bool) async throws {
    let harness = await BLESetupRetirementHarness.make()
    let binding = SessionTransportBinding()
    let view = await harness.adapter.makeSessionTransport(deviceID: harness.peripheral.identifier, binding: binding)
    let session = MeshCoreSession(transport: view)
    let resource = ConnectionResource(binding: binding, transport: harness.adapter, session: session, wifi: nil, ble: harness.adapter)
    let connectExited = OSAllocatedUnfairLock(initialState: false)
    let connecting = Task {
      defer { connectExited.withLock { $0 = true } }
      do { try await view.connect(); return false } catch { return true }
    }
    var retirement: Task<Void, Never>?
    do {
      try await harness.awaitCondition { await harness.machine.currentPhase.name == "connecting" }
      #expect(harness.native.connectCount == 1)
      if discoveryStarted {
        await harness.beginDiscovery()
        #expect(await harness.machine.currentPhase.name == "discoveringServices")
      }
      let retired = OSAllocatedUnfairLock(initialState: false)
      retirement = Task {
        await resource.retire(closePhysical: true)
        retired.withLock { $0 = true }
      }
      try await harness.awaitCondition { !binding.isActive }
      let closedPromptly = await harness.observedBeforeDeadline {
        retired.withLock { $0 } && connectExited.withLock { $0 }
      }
      #expect(closedPromptly, "Owned retirement must cancel setup without a callback or setup watchdog")
      if !closedPromptly { throw BLESetupRetirementHarness.WaitError.expired }
      #expect(await connecting.value)
      await retirement?.value
      #expect(harness.native.cancellationCount == 1)
      #expect(await harness.machine.currentDiscoveryTimeoutExtensions == 0)
      #expect(await harness.machine.currentPhase.name == "idle")

      let replacementBinding = SessionTransportBinding()
      let replacement = await harness.adapter.makeSessionTransport(deviceID: harness.peripheral.identifier, binding: replacementBinding)
      let replacementConnect = Task { try await replacement.connect() }
      do {
        try await harness.awaitCondition { await harness.machine.currentPhase.name == "connecting" }
        await harness.finishDiscovery()
        try await replacementConnect.value
        try await replacement.sendWithoutResponse(Data([0xA2]))
        #expect(harness.native.connectCount == 2)
        #expect(harness.native.writePayloads == [Data([0xA2])])
        await resource.retire(closePhysical: true)
        #expect(await harness.machine.isConnected)
        #expect(replacementBinding.isActive)
        replacementBinding.revoke()
        await harness.adapter.disconnect(sessionBinding: replacementBinding)
      } catch {
        await harness.machine.shutdown()
        _ = await replacementConnect.result
        throw error
      }
    } catch {
      await harness.machine.shutdown()
      _ = await connecting.value
      await retirement?.value
      await session.stop(disconnectTransport: false)
      await session.waitForQuiescence()
      throw error
    }
    await harness.machine.shutdown()
    #expect(await session.subscriberCountForTest == 0)
  }

  @Test(arguments: [false, true])
  func `established retirement drains actual hardware completion and command reply`(replyBeforeCompletion: Bool) async throws {
    let harness = await BLESetupRetirementHarness.make()
    let binding = SessionTransportBinding()
    let view = try await harness.connect(binding: binding)
    let session = MeshCoreSession(transport: view, configuration: SessionConfiguration(defaultTimeout: 2))
    let resource = ConnectionResource(binding: binding, transport: harness.adapter, session: session, wifi: nil, ble: harness.adapter)
    var caller: Task<Void, Error>?
    var retirement: Task<Void, Never>?
    do {
      try await harness.start(session)
      let request = Task { try await session.factoryReset() }
      caller = request
      try await harness.awaitCondition { await harness.machine.setupWriteIsPending }
      request.cancel()
      await #expect(throws: CancellationError.self) { try await request.value }
      let retired = OSAllocatedUnfairLock(initialState: false)
      retirement = Task {
        await resource.retire(closePhysical: true)
        retired.withLock { $0 = true }
      }
      try await harness.awaitCondition { await !session.sessionIsRunning }
      #expect(!retired.withLock { $0 })
      #expect(harness.native.cancellationCount == 0)
      if replyBeforeCompletion { await harness.inject(Data([ResponseCode.ok.rawValue])) }
      await harness.completeWrite()
      await binding.waitForQuiescence()
      if !replyBeforeCompletion {
        #expect(!retired.withLock { $0 })
        #expect(harness.native.cancellationCount == 0)
        await harness.inject(Data([ResponseCode.ok.rawValue]))
      }
      try await harness.awaitCondition { retired.withLock { $0 } }
      await retirement?.value
      #expect(harness.native.cancellationCount == 1)
      #expect(await session.subscriberCountForTest == 0)
    } catch {
      await harness.completeWrite()
      await harness.inject(Data([ResponseCode.ok.rawValue]))
      await harness.machine.shutdown()
      _ = await caller?.result
      await retirement?.value
      await session.stop(disconnectTransport: false)
      await session.waitForQuiescence()
      throw error
    }
    await harness.machine.shutdown()
  }

  @Test
  func `stale adapter and actor cancellation cannot sever a successor dial`() async throws {
    let harness = await BLESetupRetirementHarness.make()
    let old = SessionTransportBinding()
    _ = await harness.adapter.makeSessionTransport(deviceID: harness.peripheral.identifier, binding: old)
    let current = SessionTransportBinding()
    let view = await harness.adapter.makeSessionTransport(deviceID: harness.peripheral.identifier, binding: current)
    let connecting = Task { try await view.connect() }
    do {
      try await harness.awaitCondition { await harness.machine.currentPhase.name == "connecting" }
      #expect(!old.isActive)
      let generation = await harness.machine.currentConnectionGeneration
      await harness.adapter.cancelPendingEstablishment(sessionBinding: old)
      await harness.machine.cancelPendingEstablishment(sessionBinding: old)
      await harness.machine.disconnect(sessionBinding: old)
      #expect(await harness.machine.currentPhase.name == "connecting")
      #expect(await harness.machine.currentConnectionGeneration == generation)
      #expect(harness.native.cancellationCount == 0)
      await harness.finishDiscovery()
      try await connecting.value
      try await view.sendWithoutResponse(Data([0xA2]))
      #expect(harness.native.writePayloads == [Data([0xA2])])
      current.revoke()
      await harness.adapter.disconnect(sessionBinding: current)
    } catch {
      await harness.machine.shutdown()
      _ = await connecting.result
      throw error
    }
    await harness.machine.shutdown()
  }

  @Test
  func `preserved established lease renews its stream and rejects a stale resource close`() async throws {
    let harness = await BLESetupRetirementHarness.make()
    let binding = SessionTransportBinding()
    let view = try await harness.connect(binding: binding)
    let session = MeshCoreSession(transport: view, configuration: SessionConfiguration(defaultTimeout: 2))
    let resource = ConnectionResource(binding: binding, transport: harness.adapter, session: session, wifi: nil, ble: harness.adapter)
    var successor: MeshCoreSession?
    do {
      try await harness.start(session)
      await resource.retire(closePhysical: false)
      #expect(harness.native.cancellationCount == 0)
      #expect(await harness.machine.isConnected)
      let replacementBinding = SessionTransportBinding()
      let replacementView = await harness.adapter.makeSessionTransport(deviceID: harness.peripheral.identifier, binding: replacementBinding)
      await harness.adapter.refreshDataStream(sessionBinding: replacementBinding)
      let replacementSession = MeshCoreSession(transport: replacementView, configuration: SessionConfiguration(defaultTimeout: 2))
      successor = replacementSession
      try await harness.start(replacementSession)
      await resource.retire(closePhysical: true)
      #expect(harness.native.cancellationCount == 0)
      #expect(await harness.machine.isConnected)
      let probe = Task { try await replacementSession.factoryReset() }
      do {
        try await harness.awaitCondition { await harness.machine.setupWriteIsPending }
        await harness.completeWrite()
        await harness.inject(Data([ResponseCode.ok.rawValue]))
        try await probe.value
      } catch {
        await harness.machine.shutdown()
        _ = await probe.result
        throw error
      }
      #expect(harness.native.connectCount == 1)
      replacementBinding.revoke()
      await replacementSession.stop(disconnectTransport: false, drainExchanges: true)
      await replacementSession.waitForQuiescence()
      await harness.adapter.disconnect(sessionBinding: replacementBinding)
    } catch {
      await harness.machine.shutdown()
      await session.stop(disconnectTransport: false)
      await successor?.stop(disconnectTransport: false)
      await session.waitForQuiescence()
      await successor?.waitForQuiescence()
      throw error
    }
    await harness.machine.shutdown()
  }
}

private extension BLEStateMachine {
  func observeReadinessCallbacksForContract(_ observer: @escaping @Sendable (UUID) -> Void) {
    testWriteReadinessHandled = observer
  }
}
