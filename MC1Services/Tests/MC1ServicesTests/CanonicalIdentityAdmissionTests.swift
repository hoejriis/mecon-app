import Foundation
@testable import MC1Services
import MeshCore
import Testing

@Suite("Canonical identity admission")
@MainActor
struct CanonicalIdentityAdmissionTests {
  @Test
  func `old queue admission closes before the private key reaches firmware`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let services = try #require(harness.manager.services)
      let oldQueue = services.chatSendQueueService
      let pending = try await services.messageService.createPendingChannelMessage(
        text: "Old partition draft", channelIndex: 0, radioID: harness.deviceA.radioID
      )
      await harness.bluetooth.setPublicKey(CanonicalIdentityFixture.publicKey, for: harness.deviceA.id)
      await harness.bluetooth.holdReplies(for: .importPrivateKey)
      let importing = harness.track(Task {
        try await services.nodeConfigService.importConfig(
          MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
          sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
        )
      })
      try await waitUntil("private key should reach firmware while its acknowledgement is held") {
        await harness.bluetooth.sentData.contains { $0.first == CommandCode.importPrivateKey.rawValue }
      }
      var acceptedOldEnqueue = false
      do {
        try await oldQueue.enqueueChannel(ChannelMessageEnvelope(
          messageID: pending.id, channelIndex: 0, isResend: false,
          messageText: pending.text, messageTimestamp: pending.timestamp, localNodeName: "Old radio"
        ))
        acceptedOldEnqueue = true
      } catch is CancellationError {}
      #expect(!acceptedOldEnqueue)
      #expect(try await harness.manager.persistenceStore.fetchPendingSends(radioID: harness.deviceA.radioID)
        .contains { $0.messageID == pending.id } == false)
      await harness.bluetooth.releaseReplies(for: .importPrivateKey)
      try await importing.value
      let sent = await harness.bluetooth.sentData
      let importIndex = try #require(sent.firstIndex { $0.first == CommandCode.importPrivateKey.rawValue })
      #expect(!sent.dropFirst(importIndex + 1).contains { $0.first == CommandCode.sendChannelMessage.rawValue })
      #expect(harness.manager.connectedDevice?.radioID == harness.deviceB.radioID)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test
  func `cancelled import waiter cannot abandon accepted canonical evidence transfer`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let services = try #require(harness.manager.services)
      _ = try await services.settingsService.runCliCommand("set wifi.enabled 0")
      let canonical = harness.manager.radioWiFiState(for: harness.deviceB.radioID)
      await harness.bluetooth.setPublicKey(CanonicalIdentityFixture.publicKey, for: harness.deviceA.id)
      let gate = IdentityRecoveryFixture.Gate()
      harness.manager.testIdentityAfterCommit = { await gate.wait() }
      let importing = harness.track(Task {
        try await services.nodeConfigService.importConfig(
          MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
          sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
        )
      })
      do {
        try await waitUntil("accepted canonical store result should hold before evidence transfer") { gate.arrived }
        #expect(!canonical.rebootPending)
        importing.cancel()
        gate.open()
        _ = await importing.result
      } catch {
        gate.open()
        _ = await importing.result
        harness.manager.testIdentityAfterCommit = nil
        throw error
      }
      harness.manager.testIdentityAfterCommit = nil
      await harness.manager.metadataCommitTask?.value
      let fresh = try await harness.manager.persistenceStore.fetchDevice(id: harness.deviceA.id)
      #expect(fresh?.radioID == harness.deviceB.radioID)
      #expect(canonical.rebootPending)
      #expect(canonical.stableRevision() == nil)
      let cancelledOwnerWasNotPublished = harness.manager.connectedDevice == nil && harness.manager.services == nil
      #expect(cancelledOwnerWasNotPublished)
      _ = try await harness.manager.connect(to: harness.deviceA.id, forceReconnect: true)
      #expect(harness.manager.connectedDevice?.radioID == harness.deviceB.radioID)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test(arguments: [false, true], [false, true])
  func `config import adopts canonical WiFi ownership before later mutation and reconnect`(
    sourceWasPending: Bool, canonicalWasPending: Bool
  ) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let services = try #require(harness.manager.services)
      let settings = services.settingsService
      let oldContext = settings.radioWiFiContextID
      let stateA = settings.radioWiFiState
      let stateB = harness.manager.radioWiFiState(for: harness.deviceB.radioID)
      if canonicalWasPending {
        let mutation = try #require(stateB.beginMutation(expectedRevision: nil))
        stateB.settle(mutation, outcome: .accepted)
      }
      if sourceWasPending { _ = try await settings.runCliCommand("set wifi.enabled 0") }
      let observedAt = ContinuousClock.now
      let before = RadioWiFiResetObservation(uptimeSeconds: 1000, startedAt: observedAt, completedAt: observedAt)
      let sourceCandidate = stateA.prepareExpectedReboot(contextID: oldContext, observation: before)
      let canonicalContext = UUID()
      let canonicalCandidate = stateB.prepareExpectedReboot(contextID: canonicalContext, observation: before)
      if let sourceCandidate {
        stateA.completeRebootSubmission(id: sourceCandidate, succeeded: true)
        stateA.noteLinkEnded(contextID: oldContext)
      }
      if let canonicalCandidate {
        stateB.completeRebootSubmission(id: canonicalCandidate, succeeded: true)
        stateB.noteLinkEnded(contextID: canonicalContext)
      }
      let revisionB = stateB.revision
      await harness.bluetooth.setPublicKey(CanonicalIdentityFixture.publicKey, for: harness.deviceA.id)
      let config = MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex)
      try await services.nodeConfigService.importConfig(
        config, sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
      )

      #expect(harness.manager.connectedDevice?.radioID == harness.deviceB.radioID)
      let canonicalSettings = try #require(harness.manager.services?.settingsService)
      #expect(canonicalSettings !== settings)
      #expect(canonicalSettings.radioWiFiState === stateB)
      #expect(canonicalSettings.radioWiFiContextID != oldContext)
      #expect(settings.radioWiFiContextID == oldContext)
      #expect(settings.radioWiFiState === stateA)
      #expect(stateB.revision > revisionB)
      #expect(stateB.rebootPending == (sourceWasPending || canonicalWasPending))
      #expect(stateA.expectedRebootID == nil)
      #expect(stateB.expectedRebootID == nil)
      let after = RadioWiFiResetObservation(uptimeSeconds: 1, startedAt: .now, completedAt: .now)
      if let sourceCandidate {
        #expect(!stateA.clearExpectedReboot(id: sourceCandidate, contextID: UUID(), readRevision: stateA.revision, observation: after))
      }
      if let canonicalCandidate {
        #expect(!stateB.clearExpectedReboot(id: canonicalCandidate, contextID: canonicalSettings.radioWiFiContextID, readRevision: stateB.revision, observation: after))
      }
      #expect(stateB.stableRevision() != nil)
      let framesBeforeOldCommand = await harness.bluetooth.sentData.count
      await #expect {
        try await settings.runCliCommand("set wifi.enabled 1")
      } throws: { $0 is CancellationError }
      #expect(await harness.bluetooth.sentData.count == framesBeforeOldCommand)
      _ = try await canonicalSettings.runCliCommand("set wifi.enabled 1")
      #expect(stateB.rebootPending)
      let afterWrite = stateB.revision
      _ = try await harness.manager.connect(to: harness.deviceA.id, forceReconnect: true)
      #expect(harness.manager.services?.settingsService.radioWiFiState === stateB)
      #expect(stateB.rebootPending)
      #expect(stateB.revision == afterWrite)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test
  func `config import continuation and a new queued send use canonical partition`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let services = try #require(harness.manager.services)
      await harness.bluetooth.setPublicKey(CanonicalIdentityFixture.publicKey, for: harness.deviceA.id)
      let contactKey = Data(repeating: 0xC1, count: ProtocolLimits.publicKeySize)
      let config = MeshCoreNodeConfig(
        privateKey: CanonicalIdentityFixture.privateKeyHex,
        channels: [.init(name: "Canonical", secret: String(repeating: "CD", count: 16))],
        contacts: [.init(
          type: 1, name: "Canonical contact", publicKey: contactKey.hexString,
          flags: 0, latitude: "0", longitude: "0", lastAdvert: 0, lastModified: 0
        )]
      )
      try await services.nodeConfigService.importConfig(
        config, sections: ConfigSections(nodeIdentity: true, channels: true, contacts: true),
        radioID: harness.deviceA.radioID
      )
      #expect(try await harness.manager.persistenceStore.fetchContacts(radioID: harness.deviceB.radioID)
        .contains { $0.publicKey == contactKey })
      #expect(try await harness.manager.persistenceStore.fetchChannels(radioID: harness.deviceB.radioID)
        .contains { $0.name == "Canonical" })
      let live = try #require(harness.manager.services)
      let pending = try await live.messageService.createPendingChannelMessage(
        text: "Canonical queue", channelIndex: 0, radioID: harness.deviceB.radioID
      )
      await harness.bluetooth.holdNextSubmission()
      try await live.chatSendQueueService.enqueueChannel(ChannelMessageEnvelope(
        messageID: pending.id, channelIndex: 0, isResend: false,
        messageText: pending.text, messageTimestamp: pending.timestamp, localNodeName: "Canonical radio"
      ))
      try await waitUntil("new canonical send should reach its physical gate") {
        await harness.bluetooth.submissionIsHeld
      }
      let rowsB = try await harness.manager.persistenceStore.fetchPendingSends(radioID: harness.deviceB.radioID)
      let rowsA = try await harness.manager.persistenceStore.fetchPendingSends(radioID: harness.deviceA.radioID)
      #expect(rowsB.contains { $0.messageID == pending.id })
      #expect(!rowsA.contains { $0.messageID == pending.id })
      await harness.bluetooth.releaseSubmission()
    }
  }

  @Test
  func `accepted key without SelfInfo cannot merge a later foreign identity`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let old = try #require(harness.manager.services)
      let stateA = old.settingsService.radioWiFiState
      _ = try await old.settingsService.runCliCommand("set wifi.enabled 0")
      await harness.bluetooth.setPublicKey(CanonicalIdentityFixture.publicKey, for: harness.deviceA.id)
      await harness.bluetooth.holdReplies(for: .importPrivateKey)
      let importing = harness.track(Task {
        try await old.nodeConfigService.importConfig(
          MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
          sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
        )
      })
      try await waitUntil("private key should reach its held acknowledgement") {
        await harness.bluetooth.sentData.contains { $0.first == CommandCode.importPrivateKey.rawValue }
      }
      await harness.bluetooth.setSendError(MeshTransportError.notConnected)
      await harness.bluetooth.releaseReplies(for: .importPrivateKey)
      await #expect(throws: (any Error).self) { try await importing.value }
      let unresolved = try #require(harness.manager.pendingIdentityReconciliations[harness.deviceA.id])
      #expect(unresolved.publicKey == nil)
      #expect(stateA.rebootPending)
      #expect(stateA.stableRevision() == nil)

      let foreignKey = Data(repeating: 0xC3, count: ProtocolLimits.publicKeySize)
      await harness.bluetooth.setSendError(nil)
      await harness.bluetooth.setPublicKey(foreignKey, for: harness.deviceA.id)
      await #expect(throws: ConnectionRequestFailure.self) {
        _ = try await harness.manager.connect(to: harness.deviceA.id, forceReconnect: true)
      }
      #expect(harness.manager.services == nil)
      #expect(harness.manager.connectedDevice == nil)
      let unchangedA = try #require(try await harness.manager.persistenceStore.fetchDevice(id: harness.deviceA.id))
      #expect(unchangedA.publicKey == harness.deviceA.publicKey)
      #expect(unchangedA.radioID == harness.deviceA.radioID)
      #expect(try await harness.manager.persistenceStore.fetchDevice(radioID: harness.deviceB.radioID)?.radioID == harness.deviceB.radioID)

      await harness.wifi.setDeviceID(harness.deviceB.id)
      await harness.wifi.setPublicKey(foreignKey, for: harness.deviceB.id)
      _ = try await harness.manager.connectViaWiFi(host: "radio.local", port: 4242)
      let foreign = try #require(harness.manager.connectedDevice)
      #expect(foreign.publicKey == foreignKey)
      #expect(foreign.radioID != harness.deviceA.radioID)
      #expect(foreign.radioID != harness.deviceB.radioID)
      #expect(harness.manager.services?.settingsService.radioWiFiState.rebootPending == false)
      #expect(stateA.rebootPending)
      #expect(harness.manager.pendingIdentityReconciliations[harness.deviceA.id]?.publicKey == nil)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test
  func `explicit rejected key does not create a pending identity merge`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      let old = try #require(harness.manager.services)
      await harness.bluetooth.rejectNext(.importPrivateKey)
      await #expect(throws: (any Error).self) {
        try await old.nodeConfigService.importConfig(
          MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
          sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
        )
      }
      #expect(harness.manager.pendingIdentityReconciliations[harness.deviceA.id] == nil)
      _ = try await harness.manager.connect(to: harness.deviceA.id, forceReconnect: true)
      #expect(harness.manager.connectedDevice?.publicKey == harness.deviceA.publicKey)
      #expect(harness.manager.connectedDevice?.radioID == harness.deviceA.radioID)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test
  func `old public config reads and writes close before the private key acknowledgement`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let source = try #require(harness.manager.installedLink)
      let old = source.services.nodeConfigService
      await harness.bluetooth.setPublicKey(CanonicalIdentityFixture.publicKey, for: harness.deviceA.id)
      await harness.bluetooth.holdReplies(for: .importPrivateKey)
      let importing = harness.track(Task {
        try await old.importConfig(
          MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
          sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
        )
      })
      try await waitUntil("private key should reach its held acknowledgement") {
        await harness.bluetooth.sentData.contains { $0.first == CommandCode.importPrivateKey.rawValue }
      }
      let before = await harness.bluetooth.sentData.count
      let config = MeshCoreNodeConfig(channels: [.init(name: "Stale", secret: String(repeating: "AB", count: 16))])
      await #expect(throws: CancellationError.self) { _ = try await old.exportConfig(sections: ConfigSections(channels: true)) }
      await #expect(throws: CancellationError.self) { _ = try await old.previewImport(config, sections: ConfigSections(channels: true)) }
      await #expect(throws: CancellationError.self) {
        try await old.importConfig(config, sections: ConfigSections(channels: true), radioID: harness.deviceA.radioID)
      }
      await #expect(throws: CancellationError.self) { try await source.resource.session.reboot() }
      #expect(await harness.bluetooth.sentData.count == before)
      await harness.bluetooth.releaseReplies(for: .importPrivateKey)
      try await importing.value
      let fresh = try #require(harness.manager.services?.nodeConfigService)
      await #expect(throws: CancellationError.self) { _ = try await old.exportConfig(sections: ConfigSections(channels: true)) }
      try await fresh.importConfig(config, sections: ConfigSections(channels: true), radioID: harness.deviceB.radioID)
      #expect(try await harness.manager.persistenceStore.fetchChannels(radioID: harness.deviceB.radioID).contains { $0.name == "Stale" })
      #expect(try await harness.manager.persistenceStore.fetchChannels(radioID: harness.deviceA.radioID).contains { $0.name == "Stale" } == false)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test
  func `a public export already reading the old session cannot issue its next command after handoff`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let source = try #require(harness.manager.installedLink)
      var capabilities = Data([ResponseCode.deviceInfo.rawValue, 14, 1, 2])
      capabilities.append(Data(repeating: 0, count: 76))
      await harness.bluetooth.setResponsePackets(for: .deviceQuery, packets: [capabilities])
      await harness.bluetooth.holdReplies(for: .getChannel)
      let readsBefore = await harness.bluetooth.sentData.filter { $0.first == CommandCode.getChannel.rawValue }.count
      let exporting = harness.track(Task {
        try await source.services.nodeConfigService.exportConfig(sections: ConfigSections(channels: true))
      })
      try await waitUntil("the old export should hold its first real channel reply") {
        await harness.bluetooth.sentData.filter { $0.first == CommandCode.getChannel.rawValue }.count > readsBefore
      }
      await harness.bluetooth.setPublicKey(CanonicalIdentityFixture.publicKey, for: harness.deviceA.id)
      let importing = harness.track(Task {
        try await harness.manager.importIdentity(
          CanonicalIdentityFixture.privateKey,
          expectedServices: source.services, deviceID: harness.deviceA.id
        )
      })
      try await waitUntil("handoff should close old service admission before the held read settles") {
        await source.services.settingsService.radioWiFiOperationsRetired
      }
      await harness.bluetooth.releaseReplies(for: .getChannel)
      await #expect(throws: CancellationError.self) { _ = try await exporting.value }
      _ = try await importing.value
      let frames = await harness.bluetooth.sentData
      let keyIndex = try #require(frames.firstIndex { $0.first == CommandCode.importPrivateKey.rawValue })
      #expect(frames[..<keyIndex].filter { $0.first == CommandCode.getChannel.rawValue }.count == readsBefore + 1)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test
  func `equal revision counters cannot preserve old probe or credential authority`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let services = try #require(harness.manager.services)
      let settings = services.settingsService
      await harness.bluetooth.setCLIResponse("get wifi.ssid", response: "> synthetic-network")
      await harness.bluetooth.setCLIResponse("get wifi.pwd", response: "> synthetic-password")
      _ = try await settings.runCliCommand("set wifi.enabled 0")
      let stateB = harness.manager.radioWiFiState(for: harness.deviceB.radioID)
      let rejected = try #require(stateB.beginMutation(expectedRevision: nil))
      stateB.settle(rejected, outcome: .rejected)
      #expect(stateB.revision == settings.radioWiFiState.revision)
      guard case let .supported(probe) = try await settings.probeRadioWiFiSettings() else {
        Issue.record("Expected supported WiFi fixture")
        return
      }
      let editorID = UUID()
      let baseline = try #require(try await settings.readRadioWiFiCredentials(editorID: editorID))
      await harness.bluetooth.setPublicKey(CanonicalIdentityFixture.publicKey, for: harness.deviceA.id)
      try await services.nodeConfigService.importConfig(
        MeshCoreNodeConfig(privateKey: CanonicalIdentityFixture.privateKeyHex),
        sections: ConfigSections(nodeIdentity: true), radioID: harness.deviceA.radioID
      )
      let canonicalSettings = try #require(harness.manager.services?.settingsService)
      #expect(canonicalSettings !== settings)
      #expect(await settings.readRadioWiFiObservation(probe: probe) == nil)
      #expect(await canonicalSettings.readRadioWiFiObservation(probe: probe) == nil)
      let commandsBefore = await harness.bluetooth.cliCommands.count
      for target in [settings, canonicalSettings] {
        var rejectedOldCertificate = false
        do {
          _ = try await target.saveRadioWiFiCredentials(
            ssid: "fresh-network", password: "fresh-password", baseline: baseline,
            editorID: editorID, ownerIsCurrent: { harness.manager.services?.settingsService === target }
          )
        } catch is CancellationError {
          rejectedOldCertificate = true
        }
        #expect(rejectedOldCertificate)
      }
      #expect(await harness.bluetooth.cliCommands.count == commandsBefore)
      let freshEditor = UUID()
      let fresh = try #require(try await canonicalSettings.readRadioWiFiCredentials(editorID: freshEditor))
      #expect(fresh.radioID == harness.deviceB.radioID)
      let receipt = try await canonicalSettings.saveRadioWiFiCredentials(
        ssid: "fresh-network", password: "fresh-password", baseline: fresh,
        editorID: freshEditor, ownerIsCurrent: { harness.manager.services?.settingsService === canonicalSettings }
      )
      #expect(receipt.ssidAccepted && receipt.passwordAccepted)
      #expect(!receipt.uncertain)
      #expect(stateB.rebootPending)
      #expect(try await canonicalSettings.getTime() > .distantPast)
    }
  }
}
