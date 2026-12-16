import Foundation
@testable import MC1Services
import MeshCore
import MeshCoreTestSupport
import Testing

@Suite("Identity import runtime ownership")
@MainActor
struct IdentityImportRuntimeTests {
  @Test(arguments: [false, true])
  func `actual WiFi receive loss revokes a private candidate before publication`(atSelection: Bool) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      _ = try await harness.manager.connectViaWiFi(host: "radio.local", port: 4242)
      let sourceServices = harness.manager.services
      let source = try #require(sourceServices)
      await harness.wifi.setIdentityImportPublicKey(CanonicalIdentityFixture.publicKey)
      let selection = MainActorTestGate()
      defer {
        selection.open()
        harness.manager.testConnectionSelectionHandler = nil
      }
      if atSelection {
        harness.manager.testConnectionSelectionHandler = { _ in await selection.wait() }
      } else {
        await harness.wifi.holdSubmissions(for: .setChannel)
      }
      let canonicalRadioID = harness.deviceB.radioID
      var publishedCanonical = false
      harness.manager.onConnectionReady = { snapshot in
        if snapshot.device.radioID == canonicalRadioID { publishedCanonical = true }
      }
      let importing = harness.track(Task {
        try await source.nodeConfigService.importConfig(
          MeshCoreNodeConfig(
            privateKey: CanonicalIdentityFixture.privateKeyHex,
            channels: [.init(name: "Selected tail", secret: String(repeating: "CD", count: 16))]
          ), sections: ConfigSections(nodeIdentity: true, channels: true), radioID: harness.deviceA.radioID
        )
      })
      try await waitUntil("canonical WiFi preparation should reach its private boundary") {
        if atSelection { return selection.arrived }
        return await harness.wifi.submissionIsHeld(for: .setChannel)
      }
      let candidateAttempt = harness.manager.desiredRequest?.attempt
      let candidate = try #require(candidateAttempt)
      let unpublishedBeforeLoss = harness.manager.currentConnection == nil
      let activeBeforeLoss = candidate.binding.isActive
      #expect(unpublishedBeforeLoss)
      #expect(harness.manager.identityRebuildUnpublished)
      #expect(activeBeforeLoss)

      await harness.wifi.simulateSocketReceiveLoss()

      let revokedByCallback = !candidate.binding.isActive
      let unpublishedAfterLoss = harness.manager.currentConnection == nil
      #expect(revokedByCallback)
      #expect(unpublishedAfterLoss)
      selection.open()
      await harness.wifi.releaseSubmissions(for: .setChannel)
      let result = await importing.result
      let failed = if case .failure = result { true } else { false }
      let stillUnpublished = harness.manager.currentConnection == nil
      let disconnected = await !harness.wifi.isConnected
      let candidateRetired = candidate.preparedServices?.isAcceptingRuntimeWork == false
      let frames = await harness.wifi.sentData
      let keyIndex = frames.firstIndex { $0.first == CommandCode.importPrivateKey.rawValue }
      let index = try #require(keyIndex)
      let ordinaryWorkSuppressed = !frames.suffix(from: index).contains {
        $0.first == CommandCode.getChannel.rawValue || $0.first == CommandCode.getMessage.rawValue ||
          $0.first == CommandCode.sendChannelMessage.rawValue
      }
      let actualTailApplied = await harness.wifi.channelWriteIndices == (atSelection ? [0] : [])
      #expect(failed)
      #expect(stillUnpublished)
      #expect(!harness.manager.identityRebuildUnpublished)
      #expect(disconnected)
      #expect(candidateRetired)
      #expect(!publishedCanonical)
      #expect(ordinaryWorkSuppressed)
      #expect(actualTailApplied)

      harness.manager.testConnectionSelectionHandler = nil
      _ = try await harness.manager.connectViaWiFi(host: "radio.local", port: 4242)
      let replacementReady = harness.manager.connectionState == .ready
      let laterIOWorks = try await harness.manager.services?.settingsService.getTime() != nil
      #expect(replacementReady)
      #expect(laterIOWorks)
    }
  }

  @Test(arguments: [false, true])
  func `late imported setup completion cannot disconnect the next BLE attempt in the same request`(
    explicitRecovery: Bool
  ) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      await harness.manager.wireTransportHandlers()
      let sourceServices = harness.manager.services
      let source = try #require(sourceServices)
      let recovery: IdentityImportRecovery? = if explicitRecovery { try await IdentityRecoveryFixture.interrupt(harness) } else { nil }
      await harness.bluetooth.setIdentityImportPublicKey(CanonicalIdentityFixture.publicKey)
      let setup = MainActorTestGate()
      var completionHeld = false
      var lossHandled = false
      defer {
        setup.open()
        harness.manager.testBLELifecycleEventHandled = nil
        harness.manager.testPostSetupResultHandler = nil
      }
      harness.manager.testPostSetupResultHandler = { _ in
        guard !completionHeld else { return }
        completionHeld = true
        await setup.wait()
      }
      harness.manager.testBLELifecycleEventHandled = { event in
        if case .autoReconnecting = event { lossHandled = true }
      }
      let importing = harness.track(Task {
        if let recovery {
          _ = try await harness.manager.retryIdentityImport(confirmation: recovery, privateKey: CanonicalIdentityFixture.privateKey)
        } else {
          try await source.nodeConfigService.importConfig(
            MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
            sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
          )
        }
      })
      try await waitUntil("the imported Link should finish setup before its caller continuation") { setup.arrived }
      let requestID = harness.manager.connectionRequestID
      let importedGeneration = harness.manager.currentConnection?.generation
      let oldAttempt = harness.manager.desiredRequest?.attempt
      let old = try #require(oldAttempt)
      await harness.bluetooth.simulateAutoReconnecting(deviceID: harness.deviceA.id)
      try await waitUntil("native BLE loss should finish captured retirement") { lossHandled }
      await harness.bluetooth.simulateReconnected()
      try await waitUntil("same-request BLE recovery should install a new ready attempt") {
        harness.manager.currentConnection?.generation != importedGeneration && harness.manager.connectionState == .ready
      }
      let successorSnapshot = harness.manager.currentConnection
      let successor = try #require(successorSnapshot)
      let nextAttempt = harness.manager.desiredRequest?.attempt
      let next = try #require(nextAttempt)
      let sameRequest = harness.manager.connectionRequestID == requestID
      let distinctAttempt = next !== old
      #expect(sameRequest)
      #expect(distinctAttempt)
      setup.open()
      let result = await importing.result
      let oldImportFailed = if case .failure = result { true } else { false }
      let successorStillCurrent = harness.manager.isCurrent(successor)
      let successorActive = next.binding.isActive
      let requestStillCurrent = harness.manager.connectionRequestID == requestID
      let laterIOWorks = try await harness.manager.services?.settingsService.getTime() != nil
      #expect(oldImportFailed)
      #expect(successorStillCurrent)
      #expect(successorActive)
      #expect(requestStillCurrent)
      #expect(laterIOWorks)
    }
  }

  @Test(arguments: [false, true])
  func `ordinary and standalone setup hydrate before wiring even when initial contacts fail`(standalone: Bool) async throws {
    let clock = TestClock()
    try await ConnectionRadioHandoffHarness.withHarness(reconnectionClock: clock) { harness in
      if standalone { try await harness.connectBluetooth() }
      let sourceServices = harness.manager.services
      let store = harness.manager.persistenceStore
      let secret = Data(repeating: 0xCD, count: 16)
      await harness.bluetooth.setChannel(index: 0, name: "Hydrated", secret: secret)
      try await store.saveChannel(ChannelDTO.testChannel(radioID: harness.deviceA.radioID, name: "Hydrated", secret: secret))
      let message = MessageDTO.testChannelMessage(
        radioID: harness.deviceA.radioID, text: "Retained before initial sync", status: .pending
      )
      try await store.saveMessage(message)
      let envelope = ChannelMessageEnvelope(
        messageID: message.id, channelIndex: 0, isResend: false, messageText: message.text,
        messageTimestamp: message.timestamp, localNodeName: "Hydration control"
      )
      _ = try await store.insertPendingSendAssigningSequence(PendingSendDTO(envelope: envelope, radioID: harness.deviceA.radioID))
      await harness.bluetooth.rejectNext(.getContacts)
      var hydratedBeforeWiring = false
      harness.manager.onConnectionReady = { _ in
        do {
          try await waitUntil("hydrated work should enter its real send before initial sync") {
            await (try? store.fetchMessage(id: message.id))?.status == .sent
          }
          hydratedBeforeWiring = true
        } catch {}
      }
      if standalone {
        let source = try #require(sourceServices)
        await harness.bluetooth.setIdentityImportPublicKey(CanonicalIdentityFixture.publicKey)
        _ = try await harness.manager.importIdentity(
          CanonicalIdentityFixture.privateKey, expectedServices: source, deviceID: harness.deviceA.id
        )
      } else {
        _ = try await harness.manager.connect(to: harness.deviceA.id, forceReconnect: true)
      }
      let retainedWhileSyncing = harness.manager.connectionState == .syncing
      let pendingSettled = try await store.fetchPendingSends(radioID: harness.deviceA.radioID).isEmpty
      #expect(hydratedBeforeWiring)
      #expect(retainedWhileSyncing)
      #expect(pendingSettled)
      try await waitUntilClockAdvances(clock, timeout: .seconds(12), "ordinary retry should retain and recover the runtime") {
        harness.manager.connectionState == .ready
      }
      let laterIOWorks = try await harness.manager.services?.settingsService.getTime() != nil
      #expect(laterIOWorks)
    }
  }

  @Test(arguments: [false, true], [false, true])
  func `foreground cannot restart the source during identity observation`(
    hasGhost: Bool, holdBeforeCommit: Bool
  ) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      harness.manager.testNotificationSystemOperations = .init(
        setBadgeCount: { _ in }, deliveredRequests: { [] }, removeDeliveredNotifications: { _ in }
      )
      if hasGhost { try await CanonicalIdentityFixture.prepareGhost(in: harness) }
      try await harness.connectBluetooth()
      await setPhysicallyConnected(harness)
      let source = try #require(harness.manager.currentConnection)
      let commitGate = MainActorTestGate()
      defer {
        commitGate.open()
        harness.manager.testIdentityBeforeCommit = nil
      }
      await harness.bluetooth.setIdentityImportPublicKey(CanonicalIdentityFixture.publicKey)
      if holdBeforeCommit {
        harness.manager.testIdentityBeforeCommit = { await commitGate.wait() }
      } else {
        await harness.bluetooth.holdReplies(for: .appStart)
      }
      let importing = harness.track(Task {
        try await source.services.nodeConfigService.importConfig(
          MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
          sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
        )
      })
      try await waitUntil("identity observation should reach the held production boundary") {
        if holdBeforeCommit { return commitGate.arrived }
        return await harness.bluetooth.heldReplyCount(for: .appStart) == 1
      }
      let physicalStateConnected = await harness.stateMachine.isConnected
      #expect(physicalStateConnected)
      let physicalDeviceMatches = await harness.stateMachine.connectedDeviceID == harness.deviceA.id
      #expect(physicalDeviceMatches)
      let notAutoReconnecting = await harness.stateMachine.isAutoReconnecting == false
      #expect(notAutoReconnecting)
      let physicalTransportConnected = await harness.bluetooth.isConnected
      #expect(physicalTransportConnected)
      let sourceStillPublished = harness.manager.currentConnection?.generation == source.generation
      #expect(sourceStillPublished)
      let monitoringStopped = !source.services.isEventMonitoringActive
      #expect(monitoringStopped)
      let autoFetchStopped = await source.services.messagePollingService.isAutoFetching == false
      #expect(autoFetchStopped)
      let connectionsBeforeForeground = await harness.bluetooth.connectCount
      let disconnectsBeforeForeground = await harness.bluetooth.disconnectCount

      await harness.manager.appDidEnterBackground()
      await harness.manager.appDidBecomeActive()

      let restarted = source.services.isEventMonitoringActive
      #expect(!restarted)
      let autoFetchStopped2 = await source.services.messagePollingService.isAutoFetching == false
      #expect(autoFetchStopped2)
      let noForegroundConnect = await harness.bluetooth.connectCount == connectionsBeforeForeground
      #expect(noForegroundConnect)
      let noForegroundDisconnect = await harness.bluetooth.disconnectCount == disconnectsBeforeForeground
      #expect(noForegroundDisconnect)
      let sourceStillPublished2 = harness.manager.currentConnection?.generation == source.generation
      #expect(sourceStillPublished2)
      let advertKey = Data(repeating: 0xD7, count: ProtocolLimits.publicKeySize)
      let events = await source.services.session.events()
      let observed = harness.track(Task {
        for await event in events {
          if case let .newContact(contact) = event, contact.publicKey == advertKey { return }
        }
      })
      await harness.bluetooth.inject(newAdvertisement(key: advertKey))
      await observed.value
      if restarted {
        try await waitUntil("a restarted source must demonstrate its actual obsolete-partition effect") {
          await (try? harness.manager.persistenceStore.fetchDiscoveredNodes(radioID: harness.deviceA.radioID)
            .contains { $0.publicKey == advertKey }) == true
        }
      }
      let sourceDiscovery = try await harness.manager.persistenceStore.fetchDiscoveredNodes(radioID: harness.deviceA.radioID)
        .contains { $0.publicKey == advertKey }
      #expect(!sourceDiscovery)

      commitGate.open()
      await harness.bluetooth.releaseReplies(for: .appStart)
      try await importing.value
      let canonicalRadioID = hasGhost ? harness.deviceB.radioID : harness.deviceA.radioID
      let canonicalPartitionPublished = harness.manager.connectedDevice?.radioID == canonicalRadioID
      #expect(canonicalPartitionPublished)
      let runtimeReady = harness.manager.connectionState == .ready
      #expect(runtimeReady)
      let laterAdvertKey = Data(repeating: 0xD8, count: ProtocolLimits.publicKeySize)
      await harness.bluetooth.inject(newAdvertisement(key: laterAdvertKey))
      try await waitUntil("the replacement runtime should process later discovery") {
        await (try? harness.manager.persistenceStore.fetchDiscoveredNodes(radioID: canonicalRadioID)
          .contains { $0.publicKey == laterAdvertKey }) == true
      }
      if hasGhost {
        let laterSourceDiscovery = try await harness.manager.persistenceStore.fetchDiscoveredNodes(radioID: harness.deviceA.radioID)
          .contains { $0.publicKey == laterAdvertKey }
        #expect(!laterSourceDiscovery)
      }
      let laterIOWorks = try await harness.manager.services?.settingsService.getTime() != nil
      #expect(laterIOWorks)
    }
  }

  @Test
  func `foreground still repairs an ordinary stopped runtime on its connected transport`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      await setPhysicallyConnected(harness)
      let source = try #require(harness.manager.currentConnection)
      await source.services.stopEventMonitoring()
      let monitoringStopped2 = !source.services.isEventMonitoringActive
      #expect(monitoringStopped2)
      let autoFetchStopped3 = await source.services.messagePollingService.isAutoFetching == false
      #expect(autoFetchStopped3)

      await harness.manager.appDidBecomeActive()

      let sourceStillPublished3 = harness.manager.currentConnection?.generation == source.generation
      #expect(sourceStillPublished3)
      let monitoringActive = source.services.isEventMonitoringActive
      #expect(monitoringActive)
      let autoFetchActive = await source.services.messagePollingService.isAutoFetching
      #expect(autoFetchActive)
      let repairedIOWorks = try await source.services.settingsService.getTime().timeIntervalSince1970 > 0
      #expect(repairedIOWorks)
    }
  }

  @Test
  func `identity waits for an already-entered listener repair before its key write`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      await setPhysicallyConnected(harness)
      let sourceSnapshot = harness.manager.currentConnection
      let source = try #require(sourceSnapshot)
      await source.services.stopEventMonitoring()
      let repairGate = MainActorTestGate()
      defer {
        repairGate.open()
        harness.manager.testMessageListenerRepairHandler = nil
      }
      harness.manager.testMessageListenerRepairHandler = { _ in await repairGate.wait() }
      let repairing = harness.track(Task { await harness.manager.appDidBecomeActive() })
      try await waitUntil("ordinary repair should reach its direct auto-fetch admission") { repairGate.arrived }
      await harness.bluetooth.setIdentityImportPublicKey(CanonicalIdentityFixture.publicKey)
      let importing = harness.track(Task {
        try await source.services.nodeConfigService.importConfig(
          MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
          sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
        )
      })
      try await waitUntil("identity preparation should close the source while repair remains entered") {
        !source.services.isAcceptingRuntimeWork
      }
      let beforeRelease = await harness.bluetooth.sentData
      let keyNotSubmitted = !beforeRelease.contains { $0.first == CommandCode.importPrivateKey.rawValue }
      #expect(keyNotSubmitted)
      repairGate.open()
      await repairing.value
      try await importing.value
      let sourceMonitoringStopped = !source.services.isEventMonitoringActive
      let sourceFetchingStopped = await !source.services.messagePollingService.isAutoFetching
      let laterIOWorks = try await harness.manager.services?.settingsService.getTime() != nil
      #expect(sourceMonitoringStopped)
      #expect(sourceFetchingStopped)
      #expect(laterIOWorks)
    }
  }

  @Test
  func `identity joins monitoring startup already entered by connected foreground repair`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      await setPhysicallyConnected(harness)
      let sourceSnapshot = harness.manager.currentConnection
      let source = try #require(sourceSnapshot)
      await source.services.stopEventMonitoring()
      let startup = MainActorTestGate()
      defer {
        startup.open()
        source.services.testEventMonitoringStartHandler = nil
      }
      source.services.testEventMonitoringStartHandler = { await startup.wait() }
      let repairing = harness.track(Task { await harness.manager.appDidBecomeActive() })
      try await waitUntil("foreground repair should enter monitoring startup") { startup.arrived }
      await harness.bluetooth.setIdentityImportPublicKey(CanonicalIdentityFixture.publicKey)
      let importing = harness.track(Task {
        try await source.services.nodeConfigService.importConfig(
          MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
          sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
        )
      })
      try await waitUntil("identity preparation should close the entered startup") {
        !source.services.isAcceptingRuntimeWork
      }
      let frames = await harness.bluetooth.sentData
      let keyNotSubmitted = !frames.contains { $0.first == CommandCode.importPrivateKey.rawValue }
      #expect(keyNotSubmitted)
      startup.open()
      await repairing.value
      try await importing.value
      await source.services.startEventMonitoring(radioID: harness.deviceA.radioID)
      let sourceMonitoringStopped = !source.services.isEventMonitoringActive
      let sourceFetchingStopped = await !source.services.messagePollingService.isAutoFetching
      let sourceAckWorkerStopped = await !source.services.messageService.isAckExpiryCheckingActive
      let ready = harness.manager.connectionState == .ready
      let laterIOWorks = try await harness.manager.services?.settingsService.getTime() != nil
      #expect(sourceMonitoringStopped)
      #expect(sourceFetchingStopped)
      #expect(sourceAckWorkerStopped)
      #expect(ready)
      #expect(laterIOWorks)
    }
  }

  @Test(arguments: [false, true])
  func `identity-only entry points still activate ordinary setup`(standalone: Bool) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      let sourceServices = harness.manager.services
      let source = try #require(sourceServices)
      await harness.bluetooth.setIdentityImportPublicKey(CanonicalIdentityFixture.publicKey)
      if standalone {
        _ = try await harness.manager.importIdentity(
          CanonicalIdentityFixture.privateKey, expectedServices: source, deviceID: harness.deviceA.id
        )
      } else {
        try await source.nodeConfigService.importConfig(
          MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
          sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
        )
      }
      let ready = harness.manager.connectionState == .ready
      let canonical = harness.manager.connectedDevice?.publicKey == CanonicalIdentityFixture.publicKey
      let frames = await harness.bluetooth.sentData
      let keyIndex = frames.firstIndex { $0.first == CommandCode.importPrivateKey.rawValue }
      let index = try #require(keyIndex)
      let synced = frames.suffix(from: index).contains { $0.first == CommandCode.getChannel.rawValue }
      let laterIOWorks = try await harness.manager.services?.settingsService.getTime() != nil
      #expect(ready)
      #expect(canonical)
      #expect(synced)
      #expect(laterIOWorks)
    }
  }

  @Test(arguments: [false, true], [false, true])
  func `a generic reply past its actual timeout cannot acknowledge or reject identity import`(
    oldReplyWasOK: Bool, cancelOrdinaryCaller: Bool
  ) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      let source = try #require(harness.manager.installedLink)
      let gate = MainActorTestGate()
      harness.manager.testIdentityBeforeAdmission = { await gate.wait() }
      var importFinished = false
      let importing = harness.track(Task {
        defer { importFinished = true }
        try await source.services.nodeConfigService.importConfig(
          MeshCoreNodeConfig(
            name: "Identity tail must not run", privateKey: CanonicalIdentityFixture.privateKeyHex,
            channels: [.init(name: "Unattributed tail", secret: String(repeating: "AB", count: 16))]
          ),
          sections: ConfigSections(nodeIdentity: true, channels: true), radioID: harness.deviceA.radioID
        )
      })
      do {
        try await waitUntil("config preflight should reach identity admission") { gate.arrived }
        await harness.bluetooth.setResponsePackets(
          for: .setName,
          packets: [oldReplyWasOK ? Data([ResponseCode.ok.rawValue]) : Data([ResponseCode.error.rawValue, 1])]
        )
        await harness.bluetooth.holdReplies(for: .setName)
        let ordinary = harness.track(Task {
          let _: Bool = try await source.resource.session.sendAndWait(
            PacketBuilder.setName("Earlier ordinary command"), matching: { event in
              switch event {
              case .ok, .error: true
              default: nil
              }
            }, timeout: 0.05
          )
        })
        try await waitUntil("ordinary exchange must be physically submitted after preflight") {
          await harness.bluetooth.sentData.contains { $0.first == CommandCode.setName.rawValue }
        }
        if cancelOrdinaryCaller { ordinary.cancel() }
        _ = await ordinary.result
        await source.resource.session.waitForQuiescence()
        if oldReplyWasOK { await harness.bluetooth.rejectNext(.importPrivateKey) }
        await harness.bluetooth.holdReplies(for: .importPrivateKey)
        gate.open()
        try await waitUntil("identity should either refuse uncertain history or submit its exchange") {
          if importFinished { return true }
          return await harness.bluetooth.sentData.contains { $0.first == CommandCode.importPrivateKey.rawValue }
        }
        await harness.bluetooth.releaseReplies(for: .setName)
        await harness.bluetooth.releaseReplies(for: .importPrivateKey)
        let result = await importing.result
        if case .success = result { Issue.record("Unattributed generic response completed the identity import") }
        let frames = await harness.bluetooth.sentData
        let importWasNotSubmitted = !frames.contains { $0.first == CommandCode.importPrivateKey.rawValue }
        let tailWasNotSubmitted = !frames.contains { $0.first == CommandCode.setChannel.rawValue }
        let nameWriteCount = frames.filter { $0.first == CommandCode.setName.rawValue }.count
        #expect(importWasNotSubmitted)
        #expect(tailWasNotSubmitted)
        #expect(nameWriteCount == 1)
        #expect(try await harness.manager.persistenceStore.fetchDevice(id: harness.deviceA.id)?.publicKey == harness.deviceA.publicKey)
      } catch {
        gate.open()
        await harness.bluetooth.releaseAllGates()
        _ = await importing.result
        harness.manager.testIdentityBeforeAdmission = nil
        throw error
      }
      harness.manager.testIdentityBeforeAdmission = nil
      _ = try await harness.manager.connect(to: harness.deviceA.id, forceReconnect: true)
      let fresh = try #require(harness.manager.services)
      await harness.bluetooth.rejectNext(.importPrivateKey, count: 0)
      await harness.bluetooth.setPublicKey(CanonicalIdentityFixture.publicKey, for: harness.deviceA.id)
      try await fresh.nodeConfigService.importConfig(
        MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
        sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
      )
      let keyWriteCount = await IdentityRecoveryFixture.keyWriteCount(harness)
      #expect(keyWriteCount == 1)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test
  func `an unpublished identity rebuild stays on the request through connecting`() throws {
    let defaults = try #require(UserDefaults(suiteName: "test.\(UUID().uuidString)"))
    let (manager, _) = try ConnectionManager.createForTesting(defaults: defaults)
    manager.setTestState(connectionIntent: .wantsConnection(), identityRebuildUnpublished: true)
    let request = ConnectionRequest(
      targets: [.bluetooth(UUID())], origin: .explicit, forceFullSync: false, forceReconnect: false,
      continuing: nil
    )
    manager.desiredRequest = request

    manager.detachPublication(phase: .connected)
    #expect(manager.identityRebuildUnpublished)

    manager.publishPending(request, phase: .connecting)
    #expect(manager.identityRebuildUnpublished)

    manager.detachPublication(phase: .disconnected)
    #expect(!manager.identityRebuildUnpublished)
  }

  private func setPhysicallyConnected(_ harness: ConnectionRadioHandoffHarness) async {
    await harness.stateMachine.setStubbedIsConnected(true)
    await harness.stateMachine.setStubbedConnectedDeviceID(harness.deviceA.id)
    await harness.stateMachine.setStubbedIsAutoReconnecting(false)
  }

  private func newAdvertisement(key: Data) -> Data {
    let name = Data("Runtime discovery".utf8)
    var packet = Data([ResponseCode.newAdvertisement.rawValue]) + key
    packet.append(contentsOf: [ContactType.chat.rawValue, 0, 0xFF])
    packet.append(Data(repeating: 0, count: 64))
    packet.append(name)
    packet.append(Data(repeating: 0, count: 32 - name.count))
    packet.append(Data(repeating: 0, count: 16))
    return packet
  }
}
