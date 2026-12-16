import Foundation
@testable import MC1Services
import MeshCore
import Testing

@Suite("Identity recovery")
@MainActor
struct IdentityRecoveryTests {
  @Test
  func `repeated uncertainty and rejected retry preserve the earlier receipt until a deliberate success`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let original = try await IdentityRecoveryFixture.interrupt(harness)
      await harness.bluetooth.holdReplies(for: .importPrivateKey)
      let retrying = harness.track(Task {
        try await harness.manager.retryIdentityImport(confirmation: original, privateKey: CanonicalIdentityFixture.privateKey)
      })
      try await waitUntil("deliberate retry should write exactly one private key") {
        await IdentityRecoveryFixture.keyWriteCount(harness) == 2
      }
      await harness.bluetooth.setSendError(MeshTransportError.notConnected)
      await harness.bluetooth.releaseReplies(for: .importPrivateKey)
      _ = await retrying.result
      await harness.bluetooth.setSendError(nil)
      let repeated = try #require(harness.manager.prepareIdentityImportRecovery(receiptID: original.receiptID))
      #expect(repeated.originalRadioID == original.originalRadioID)
      #expect(repeated.capturedConnectionMethod == original.capturedConnectionMethod)
      await harness.bluetooth.rejectNext(.importPrivateKey)
      await #expect(throws: (any Error).self) {
        _ = try await harness.manager.retryIdentityImport(confirmation: repeated, privateKey: CanonicalIdentityFixture.privateKey)
      }
      let rejected = try #require(harness.manager.prepareIdentityImportRecovery(receiptID: original.receiptID))
      #expect(rejected.receiptID == original.receiptID)
      #expect(try await harness.manager.persistenceStore.fetchDevice(id: harness.deviceA.id)?.radioID == harness.deviceA.radioID)
      _ = try await harness.manager.retryIdentityImport(confirmation: rejected, privateKey: CanonicalIdentityFixture.privateKey)
      #expect(harness.manager.connectedDevice?.radioID == harness.deviceB.radioID)
      #expect(harness.manager.identityImportRecoveries.isEmpty)
      let writes = await IdentityRecoveryFixture.keyWriteCount(harness)
      #expect(writes == 4)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test
  func `unchanged original source consumes uncertainty without resending identity`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      _ = try await IdentityRecoveryFixture.interrupt(harness)
      await harness.bluetooth.setPublicKey(harness.deviceA.publicKey, for: harness.deviceA.id)
      _ = try await harness.manager.connect(to: harness.deviceA.id, forceReconnect: true)
      #expect(harness.manager.connectedDevice?.radioID == harness.deviceA.radioID)
      #expect(harness.manager.connectedDevice?.publicKey == harness.deviceA.publicKey)
      #expect(harness.manager.identityImportRecoveries.isEmpty)
      let writes = await IdentityRecoveryFixture.keyWriteCount(harness)
      #expect(writes == 1)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test
  func `a stale confirmation and invalid input cannot submit or replace an unresolved receipt`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      let original = try await IdentityRecoveryFixture.interrupt(harness)
      await #expect(throws: CancellationError.self) {
        _ = try await harness.manager.retryIdentityImport(confirmation: original, privateKey: Data())
      }
      await harness.wifi.setDeviceID(harness.deviceB.id)
      await harness.wifi.setPublicKey(harness.deviceB.publicKey, for: harness.deviceB.id)
      _ = try await harness.manager.connectViaWiFi(host: "other.local", port: 4242)
      let successorID = harness.manager.connectionRequestID
      let before = await harness.bluetooth.connectCount
      await #expect(throws: CancellationError.self) {
        _ = try await harness.manager.retryIdentityImport(confirmation: original, privateKey: CanonicalIdentityFixture.privateKey)
      }
      #expect(harness.manager.connectionRequestID == successorID)
      #expect(harness.manager.connectedDevice?.radioID == harness.deviceB.radioID)
      let after = await harness.bluetooth.connectCount
      let writes = await IdentityRecoveryFixture.keyWriteCount(harness)
      #expect(after == before)
      #expect(writes == 1)
      #expect(harness.manager.prepareIdentityImportRecovery(receiptID: original.receiptID) != nil)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test
  func `source uncertainty terminates a launch request before its otherwise usable fallback`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      _ = try await IdentityRecoveryFixture.interrupt(harness)
      let before = await harness.wifi.connectCount
      await #expect(throws: ConnectionRequestFailure.self) {
        _ = try await harness.manager.requestConnection(
          targets: [.bluetooth(harness.deviceA.id), .wifi(host: "fallback.local", port: 4242)],
          origin: .launch, forceFullSync: false, forceReconnect: true
        )
      }
      let after = await harness.wifi.connectCount
      #expect(after == before)
      #expect(harness.manager.desiredRequest?.target == .disconnected)
      #expect(!harness.manager.connectionIntent.wantsConnection)
      await harness.manager.checkBLEConnectionHealth()
      await harness.manager.checkWiFiConnectionHealth()
      #expect(await harness.wifi.connectCount == after)
      let recovery = try #require(harness.manager.identityImportRecoveries.first)
      _ = try await harness.manager.retryIdentityImport(confirmation: recovery, privateKey: CanonicalIdentityFixture.privateKey)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test(arguments: [false, true])
  func `confirmed removal revokes retry and follows any accepted canonical result`(holdAfterCommit: Bool) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let source = try #require(harness.manager.services)
      _ = try await source.settingsService.runCliCommand("set wifi.enabled 0")
      let recovery = try await IdentityRecoveryFixture.interrupt(harness)
      let gate = MainActorTestGate()
      if holdAfterCommit {
        harness.manager.testIdentityAfterCommit = { await gate.wait() }
      } else {
        harness.manager.testIdentityBeforeCommit = { await gate.wait() }
      }
      let retrying = harness.track(Task {
        try await harness.manager.retryIdentityImport(confirmation: recovery, privateKey: CanonicalIdentityFixture.privateKey)
      })
      var removing: Task<ConnectionRemovalResult, Error>?
      do {
        try await waitUntil("retry should reach the removal boundary") { gate.arrived }
        let context = try await harness.manager.captureRemoval(id: harness.deviceA.id)
        let requestID = harness.manager.connectionRequestID
        removing = harness.track(Task {
          try await harness.manager.removeDevice(
            context, policy: .wholeDevice(deleteData: false), reason: .forgetDevice, systemPolicy: .bestEffort
          )
        })
        try await waitUntil("confirmed removal should revoke the captured request") {
          harness.manager.connectionRequestID != requestID
        }
        gate.open()
        _ = await retrying.result
        _ = try await removing?.value
        harness.manager.testIdentityBeforeCommit = nil
        harness.manager.testIdentityAfterCommit = nil
        let oldHandleIsAbsent = try await harness.manager.persistenceStore.fetchDevice(id: harness.deviceA.id) == nil
        #expect(oldHandleIsAbsent)
        let expectedRadioID = holdAfterCommit ? harness.deviceB.radioID : harness.deviceA.radioID
        let stored = try #require(try await harness.manager.persistenceStore.fetchDevice(radioID: expectedRadioID))
        #expect(stored.id != harness.deviceA.id)
        #expect(stored.publicKey == (holdAfterCommit ? CanonicalIdentityFixture.publicKey : harness.deviceA.publicKey))
        #expect(stored.connectionMethods.isEmpty)
        #expect(stored.radioID == expectedRadioID)
        #expect(harness.manager.radioWiFiState(for: harness.deviceB.radioID).rebootPending == holdAfterCommit)
        let wasNotPublished = harness.manager.connectedDevice == nil && harness.manager.services == nil
        #expect(wasNotPublished)
        #expect(harness.manager.pendingIdentityReconciliations[harness.deviceA.id] == nil)
        await harness.wifi.setDeviceID(harness.deviceB.id)
        await harness.wifi.setPublicKey(harness.deviceB.publicKey, for: harness.deviceB.id)
        _ = try await harness.manager.connectViaWiFi(host: "unrelated-after-removal.local", port: 4242)
        #expect(try await harness.manager.services?.settingsService.getTime() != nil)
      } catch {
        gate.open()
        _ = await retrying.result
        _ = await removing?.result
        harness.manager.testIdentityBeforeCommit = nil
        harness.manager.testIdentityAfterCommit = nil
        throw error
      }
    }
  }

  @Test(arguments: [false, true], [false, true])
  func `retry cancellation and supersession respect the actual durable admission boundary`(
    holdAfterCommit: Bool, cancelWaiter: Bool
  ) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let source = try #require(harness.manager.services)
      _ = try await source.settingsService.runCliCommand("set wifi.enabled 0")
      let original = try await IdentityRecoveryFixture.interrupt(harness)
      let gate = MainActorTestGate()
      if holdAfterCommit {
        harness.manager.testIdentityAfterCommit = { await gate.wait() }
      } else {
        harness.manager.testIdentityBeforeCommit = { await gate.wait() }
      }
      let retrying = harness.track(Task {
        try await harness.manager.retryIdentityImport(confirmation: original, privateKey: CanonicalIdentityFixture.privateKey)
      })
      var successor: Task<ConnectionResult, Error>?
      do {
        try await waitUntil("retry should reach its actual durable boundary") { gate.arrived }
        if cancelWaiter {
          retrying.cancel()
          try await waitUntil("cancellation should revoke the retry worker before the gate opens") {
            harness.manager.desiredRequest?.worker?.isCancelled == true
          }
        } else {
          await harness.wifi.setDeviceID(harness.deviceB.id)
          await harness.wifi.setPublicKey(harness.deviceB.publicKey, for: harness.deviceB.id)
          let oldRequest = harness.manager.connectionRequestID
          successor = harness.track(Task { try await harness.manager.connectViaWiFi(host: "successor.local", port: 4242) })
          try await waitUntil("new choice should supersede the captured retry") {
            harness.manager.connectionRequestID != oldRequest
          }
        }
        gate.open()
        _ = await retrying.result
        _ = try await successor?.value
        harness.manager.testIdentityBeforeCommit = nil
        harness.manager.testIdentityAfterCommit = nil
        let stored = try #require(try await harness.manager.persistenceStore.fetchDevice(id: harness.deviceA.id))
        #expect(stored.radioID == (holdAfterCommit ? harness.deviceB.radioID : harness.deviceA.radioID))
        #expect(harness.manager.radioWiFiState(for: harness.deviceB.radioID).rebootPending == holdAfterCommit)
        if holdAfterCommit {
          #expect(harness.manager.pendingIdentityReconciliations[harness.deviceA.id] == nil)
        } else {
          #expect(harness.manager.pendingIdentityReconciliations[harness.deviceA.id]?.publicKey == CanonicalIdentityFixture.publicKey)
        }
        if !cancelWaiter {
          #expect(harness.manager.connectedDevice?.publicKey == harness.deviceB.publicKey)
          #expect(harness.manager.services?.settingsService.radioWiFiState.rebootPending == false)
          #expect(try await harness.manager.services?.settingsService.getTime() != nil)
        }
        let writesBeforeKnownRetry = await IdentityRecoveryFixture.keyWriteCount(harness)
        _ = try await harness.manager.connect(to: harness.deviceA.id, forceReconnect: true)
        let writesAfterKnownRetry = await IdentityRecoveryFixture.keyWriteCount(harness)
        #expect(writesAfterKnownRetry == writesBeforeKnownRetry)
        #expect(harness.manager.connectedDevice?.radioID == harness.deviceB.radioID)
        #expect(try await harness.manager.services?.settingsService.getTime() != nil)
      } catch {
        gate.open()
        _ = await retrying.result
        _ = await successor?.result
        harness.manager.testIdentityBeforeCommit = nil
        harness.manager.testIdentityAfterCommit = nil
        throw error
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func `cancelled identity recovery settles while its link is still retiring`() async throws {
    try await ConnectionRadioHandoffHarness.withHarness(wifiIsSameRadio: false) { harness in
      try await harness.connectBluetooth()
      let original = try await IdentityRecoveryFixture.interrupt(harness)
      await harness.wifi.setDeviceID(harness.deviceB.id)
      _ = try await harness.manager.connectViaWiFi(host: "other.local", port: 4242)
      let recovery = try #require(harness.manager.prepareIdentityImportRecovery(receiptID: original.receiptID))
      let previousRequest = harness.manager.connectionRequestID
      let gate = MainActorTestGate()
      harness.manager.testConnectionTeardownHandler = { await gate.wait() }
      let retry = harness.track(Task {
        try await harness.manager.retryIdentityImport(
          confirmation: recovery, privateKey: CanonicalIdentityFixture.privateKey
        )
      })
      do {
        try await waitUntil("recovery must be admitted and waiting for the unrelated link to retire") {
          gate.arrived && harness.manager.connectionRequestID != previousRequest
        }
        #expect(harness.manager.connectionState == .connecting)
        let connectCount = await IdentityRecoveryFixture.connectCount(harness)
        let keyWrites = await IdentityRecoveryFixture.keyWriteCount(harness)
        retry.cancel()
        try await waitUntil("UI cancellation must reach the admitted recovery worker") {
          harness.manager.desiredRequest?.worker?.isCancelled == true
        }
        gate.open()
        harness.manager.testConnectionTeardownHandler = nil
        let result = try await retry.value
        if case .cancelled = result {} else { Issue.record("Expected cancelled recovery result") }
        await harness.manager.retirementTask?.value
        #expect(harness.manager.currentConnection == nil)
        #expect(harness.manager.desiredRequest?.attempt == nil)
        #expect(harness.manager.connectionTeardownCount == 0)
        #expect(await IdentityRecoveryFixture.connectCount(harness) == connectCount)
        #expect(await IdentityRecoveryFixture.keyWriteCount(harness) == keyWrites)
        #expect(harness.manager.prepareIdentityImportRecovery(receiptID: original.receiptID) != nil)
        #expect(harness.manager.desiredRequest?.target.deviceID == harness.deviceA.id)
        #expect(harness.manager.connectionIntent == .wantsConnection(forceFullSync: false))
        #expect(harness.manager.connectionState == .disconnected)
        await harness.bluetooth.releaseAllGates()
        await harness.wifi.releaseAllGates()
        await harness.manager.checkBLEConnectionHealth()
        await harness.manager.checkWiFiConnectionHealth()
        #expect(harness.manager.connectionState != .connecting)
        if harness.manager.connectionState == .ready {
          #expect(try await harness.manager.services?.settingsService.getTime() != nil)
        }
      } catch {
        gate.open()
        harness.manager.testConnectionTeardownHandler = nil
        throw error
      }
    }
  }

  @Test(arguments: [false, true])
  func `a replaced source is refused before either transport dials`(viaWiFi: Bool) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      if viaWiFi {
        await harness.wifi.setDeviceID(harness.deviceA.id)
        _ = try await harness.manager.connectViaWiFi(host: "replaced-source.local", port: 4242)
      } else {
        try await harness.connectBluetooth()
      }
      let source = try #require(harness.manager.services)
      _ = try await source.settingsService.runCliCommand("set wifi.enabled 0")
      let confirmation = try await IdentityRecoveryFixture.interrupt(harness)
      let replacementRadioID = UUID()
      let replacementKey = Data(repeating: 0xE7, count: ProtocolLimits.publicKeySize)
      try await harness.manager.persistenceStore.saveDevice(harness.deviceA.copy {
        $0.radioID = replacementRadioID
        $0.publicKey = replacementKey
      })
      let requestID = harness.manager.connectionRequestID
      let connectsBefore = await IdentityRecoveryFixture.connectCount(harness)
      var validations = 0
      harness.manager.testIdentityBeforeSourceValidation = { validations += 1 }
      await #expect(throws: (any Error).self) {
        _ = try await harness.manager.retryIdentityImport(
          confirmation: confirmation, privateKey: CanonicalIdentityFixture.privateKey
        )
      }
      harness.manager.testIdentityBeforeSourceValidation = nil
      #expect(validations == 1)
      let connectsAfter = await IdentityRecoveryFixture.connectCount(harness)
      let keyWrites = await IdentityRecoveryFixture.keyWriteCount(harness)
      #expect(connectsAfter == connectsBefore)
      #expect(keyWrites == 1)
      #expect(harness.manager.connectionRequestID == requestID)
      #expect(harness.manager.prepareIdentityImportRecovery(receiptID: confirmation.receiptID) == nil)
      let replacement = try #require(try await harness.manager.persistenceStore.fetchDevice(id: harness.deviceA.id))
      #expect(replacement.radioID == replacementRadioID)
      #expect(replacement.publicKey == replacementKey)
      #expect(source.settingsService.radioWiFiState.rebootPending)
      #expect(!harness.manager.radioWiFiState(for: replacementRadioID).rebootPending)
      let sourceWasNotPublished = harness.manager.connectedDevice == nil && harness.manager.services == nil
      #expect(sourceWasNotPublished)
      await harness.wifi.setDeviceID(harness.deviceB.id)
      await harness.wifi.setPublicKey(harness.deviceB.publicKey, for: harness.deviceB.id)
      _ = try await harness.manager.connectViaWiFi(host: "unrelated-after-replacement.local", port: 4242)
      #expect(try await harness.manager.services?.settingsService.getTime() != nil)
    }
  }

  @Test(arguments: [false, true])
  func `cancelled or superseded preflight cannot consume its stale receipt or dial`(superseded: Bool) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await harness.connectBluetooth()
      let confirmation = try await IdentityRecoveryFixture.interrupt(harness)
      try await harness.manager.persistenceStore.deleteDevice(id: harness.deviceA.id)
      let gate = MainActorTestGate()
      harness.manager.testIdentityBeforeSourceValidation = { await gate.wait() }
      let initialRequestID = harness.manager.connectionRequestID
      let connectsBefore = await IdentityRecoveryFixture.connectCount(harness)
      let retrying = harness.track(Task {
        try await harness.manager.retryIdentityImport(
          confirmation: confirmation, privateKey: CanonicalIdentityFixture.privateKey
        )
      })
      var successor: Task<ConnectionResult, Error>?
      do {
        try await waitUntil("retry should hold its ordered source preflight before a physical dial") { gate.arrived }
        #expect(harness.manager.connectionRequestID == initialRequestID)
        if superseded {
          await harness.wifi.setDeviceID(harness.deviceB.id)
          await harness.wifi.setPublicKey(harness.deviceB.publicKey, for: harness.deviceB.id)
          successor = harness.track(Task {
            try await harness.manager.connectViaWiFi(host: "successor-during-preflight.local", port: 4242)
          })
          try await waitUntil("a fresh choice should invalidate the held confirmation") {
            harness.manager.connectionRequestID != initialRequestID
          }
        } else {
          retrying.cancel()
        }
        let connectsWhileHeld = await IdentityRecoveryFixture.connectCount(harness)
        #expect(connectsWhileHeld == connectsBefore)
        gate.open()
        _ = await retrying.result
        _ = try await successor?.value
        harness.manager.testIdentityBeforeSourceValidation = nil
        #expect(harness.manager.prepareIdentityImportRecovery(receiptID: confirmation.receiptID) != nil)
        let keyWritesAfterCancelledChoice = await IdentityRecoveryFixture.keyWriteCount(harness)
        #expect(keyWritesAfterCancelledChoice == 1)
        if !superseded {
          #expect(harness.manager.connectionRequestID == initialRequestID)
          await harness.wifi.setDeviceID(harness.deviceB.id)
          await harness.wifi.setPublicKey(harness.deviceB.publicKey, for: harness.deviceB.id)
          _ = try await harness.manager.connectViaWiFi(host: "successor-after-cancelled-preflight.local", port: 4242)
        }
        let currentConfirmation = try #require(harness.manager.prepareIdentityImportRecovery(receiptID: confirmation.receiptID))
        let successorRequestID = harness.manager.connectionRequestID
        let successorGeneration = harness.manager.currentConnection?.generation
        let connectsBeforeFreshConfirmation = await IdentityRecoveryFixture.connectCount(harness)
        await #expect(throws: (any Error).self) {
          _ = try await harness.manager.retryIdentityImport(
            confirmation: currentConfirmation, privateKey: CanonicalIdentityFixture.privateKey
          )
        }
        let connectsAfterFreshConfirmation = await IdentityRecoveryFixture.connectCount(harness)
        #expect(connectsAfterFreshConfirmation == connectsBeforeFreshConfirmation)
        #expect(harness.manager.prepareIdentityImportRecovery(receiptID: confirmation.receiptID) == nil)
        #expect(harness.manager.connectionRequestID == successorRequestID)
        #expect(harness.manager.currentConnection?.generation == successorGeneration)
        #expect(harness.manager.connectedDevice?.radioID == harness.deviceB.radioID)
        #expect(try await harness.manager.services?.settingsService.getTime() != nil)
      } catch {
        gate.open()
        _ = await retrying.result
        _ = await successor?.result
        harness.manager.testIdentityBeforeSourceValidation = nil
        throw error
      }
    }
  }

  @Test(arguments: SourceChange.allCases, [false, true])
  func `fresh source validation refuses a deleted demoted or replaced original`(
    change: SourceChange, afterConfirmedImport: Bool
  ) async throws {
    try await ConnectionRadioHandoffHarness.withHarness { harness in
      try await CanonicalIdentityFixture.prepareGhost(in: harness)
      try await harness.connectBluetooth()
      let source = try #require(harness.manager.services)
      _ = try await source.settingsService.runCliCommand("set wifi.enabled 0")
      let recovery = try await IdentityRecoveryFixture.interrupt(harness)
      let gate = MainActorTestGate()
      if afterConfirmedImport {
        harness.manager.testIdentityBeforeCommit = { await gate.wait() }
      } else {
        await harness.bluetooth.setPublicKey(harness.deviceA.publicKey, for: harness.deviceA.id)
        harness.manager.testIdentityBeforeSourceValidation = { await gate.wait() }
      }
      let operation = harness.track(Task {
        if afterConfirmedImport {
          return try await harness.manager.retryIdentityImport(confirmation: recovery, privateKey: CanonicalIdentityFixture.privateKey)
        }
        return try await harness.manager.connect(to: harness.deviceA.id, forceReconnect: true)
      })
      do {
        try await waitUntil("source validation should hold before its actor operation") { gate.arrived }
        try await change.apply(to: harness)
        gate.open()
        _ = await operation.result
        harness.manager.testIdentityBeforeSourceValidation = nil
        harness.manager.testIdentityBeforeCommit = nil
        let wasNotPublished = harness.manager.connectedDevice == nil && harness.manager.services == nil
        #expect(wasNotPublished)
        #expect(harness.manager.identityImportRecoveries.isEmpty)
        #expect(!harness.manager.radioWiFiState(for: harness.deviceB.radioID).rebootPending)
        let stored = try await harness.manager.persistenceStore.fetchDevice(id: harness.deviceA.id)
        switch change {
        case .deleted: #expect(stored == nil)
        case .demoted:
          #expect(stored == nil)
          let ghost = try #require(try await harness.manager.persistenceStore.fetchDevice(radioID: harness.deviceA.radioID))
          #expect(ghost.id != harness.deviceA.id)
          #expect(ghost.publicKey == harness.deviceA.publicKey)
          #expect(ghost.connectionMethods.isEmpty)
        case .replaced:
          #expect(stored?.publicKey == Self.replacementKey)
          #expect(stored?.radioID == Self.replacementRadioID)
        }
        let writes = await IdentityRecoveryFixture.keyWriteCount(harness)
        #expect(writes == (afterConfirmedImport ? 2 : 1))
        await harness.wifi.setDeviceID(harness.deviceB.id)
        await harness.wifi.setPublicKey(harness.deviceB.publicKey, for: harness.deviceB.id)
        _ = try await harness.manager.connectViaWiFi(host: "fresh-choice.local", port: 4242)
        #expect(try await harness.manager.services?.settingsService.getTime() != nil)
      } catch {
        gate.open()
        _ = await operation.result
        harness.manager.testIdentityBeforeSourceValidation = nil
        harness.manager.testIdentityBeforeCommit = nil
        throw error
      }
    }
  }

  private static let replacementKey = Data(repeating: 0xE2, count: ProtocolLimits.publicKeySize)
  private static let replacementRadioID = UUID()

  enum SourceChange: CaseIterable, Sendable {
    case deleted, demoted, replaced

    @MainActor
    func apply(to harness: ConnectionRadioHandoffHarness) async throws {
      let store = harness.manager.persistenceStore
      switch self {
      case .deleted: try await store.deleteDevice(id: harness.deviceA.id)
      case .demoted: try await store.demoteDeviceToGhost(id: harness.deviceA.id)
      case .replaced:
        try await store.saveDevice(harness.deviceA.copy {
          $0.publicKey = IdentityRecoveryTests.replacementKey
          $0.radioID = IdentityRecoveryTests.replacementRadioID
        })
      }
    }
  }
}
