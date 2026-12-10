import Foundation
@testable import MC1Services
import MeshCore
import Testing

/// The reception-capture setting, from `ConnectionManager` through `ServiceContainer` to the on-device store.
/// Synthetic frames only, built by `ReceptionCaptureServiceTests`.
@Suite("Reception capture setting", .timeLimit(.minutes(1)))
@MainActor
struct ReceptionCaptureSettingTests {
  @MainActor
  struct Rig {
    let transport: MockTransport
    let session: MeshCoreSession
    let services: ServiceContainer
    let store: FileReceptionStore
    let directory: FileReceptionStoreTests.TempDirectory

    func close() async {
      await services.stopEventMonitoring()
      await services.tearDown()
      await session.stop()
    }
  }

  private func makeRig(captureSetting: Bool) async throws -> Rig {
    let directory = FileReceptionStoreTests.TempDirectory()
    let store = FileReceptionStore(directory: directory.url)
    let transport = MockTransport()
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: 10, clientIdentifier: "Capture-Setting-Tests")
    )
    let starting = Task { try await session.start() }
    try await waitUntil("appStart should be sent") { await transport.sentData.count >= 1 }
    await transport.simulateReceive(ReceptionCaptureServiceTests.selfInfoPacket())
    try await starting.value
    let radioID = UUID()
    let dataStore = try PersistenceStore(modelContainer: PersistenceStore.createContainer(inMemory: true))
    let services = ServiceContainer(
      session: session, dataStore: dataStore, radioID: radioID,
      receptionSink: store, receptionCaptureEnabled: { captureSetting }
    )
    services.notificationService.isSuppressingNotifications = true
    await services.startEventMonitoring(radioID: radioID, enableAutoFetch: false, enableAdvertisementMonitoring: false)
    if captureSetting {
      // Capture asks the device once for the MECON observations stream; answer as a stock Companion does.
      try await waitUntil("observations probe sent") { await transport.sentData.contains { $0.first == 0x7F } }
      await transport.simulateReceive(Data([ResponseCode.error.rawValue, 0x01]))
    }
    return Rig(transport: transport, session: session, services: services, store: store, directory: directory)
  }

  private static func defaults() throws -> (UserDefaults, String) {
    let suite = "test.reception-capture.\(UUID().uuidString)"
    return try (#require(UserDefaults(suiteName: suite)), suite)
  }

  @Test
  func `the setting read at monitoring start turns capture on, and frames reach the file store`() async throws {
    let rig = try await makeRig(captureSetting: true)
    #expect(await rig.services.receptionCaptureService.currentStatus().enabled)
    let packets = (0..<3).map { ReceptionCaptureServiceTests.parsedPacket(UInt8($0)) }
    for packet in packets {
      await rig.transport.simulateReceive(ReceptionCaptureServiceTests.frame(packet: packet))
    }
    try await waitUntil("three captured") { await rig.services.receptionCaptureService.currentStatus().capturedCount == 3 }
    await rig.services.receptionCaptureService.flush()
    #expect(try await rig.store.records().map(\.rawBytes) == packets)
    await rig.close()
  }

  @Test
  func `capture stays off when the setting is off`() async throws {
    let rig = try await makeRig(captureSetting: false)
    #expect(await rig.services.receptionCaptureService.currentStatus().enabled == false)
    await rig.transport.simulateReceive(ReceptionCaptureServiceTests.frame(packet: ReceptionCaptureServiceTests.parsedPacket()))
    try await Task.sleep(for: .milliseconds(100))
    await rig.services.receptionCaptureService.flush()
    #expect(await rig.services.receptionCaptureService.currentStatus().capturedCount == 0)
    #expect(try await rig.store.status().storedCount == 0)
    await rig.close()
  }

  @Test
  func `turning capture off stops it and keeps what is stored`() async throws {
    let rig = try await makeRig(captureSetting: true)
    await rig.transport.simulateReceive(ReceptionCaptureServiceTests.frame(packet: ReceptionCaptureServiceTests.parsedPacket(1)))
    try await waitUntil("one captured") { await rig.services.receptionCaptureService.currentStatus().capturedCount == 1 }
    await rig.services.receptionCaptureService.flush()

    await rig.services.receptionCaptureService.setEnabled(false)
    await rig.transport.simulateReceive(ReceptionCaptureServiceTests.frame(packet: ReceptionCaptureServiceTests.parsedPacket(2)))
    try await Task.sleep(for: .milliseconds(100))
    await rig.services.receptionCaptureService.flush()
    #expect(await rig.services.receptionCaptureService.currentStatus().capturedCount == 1)
    #expect(try await rig.store.records().map(\.rawBytes) == [ReceptionCaptureServiceTests.parsedPacket(1)])
    await rig.close()
  }

  @Test
  func `the message poll is the same with the setting on and off, and the RX log still sees every frame`() async throws {
    var polls: [Bool: [Data]] = [:]
    for captureOn in [false, true] {
      let rig = try await makeRig(captureSetting: captureOn)
      let collector = FrameCollector()
      let stream = rig.services.rxLogService.entryStream()
      let consumer = Task { for await entry in stream {
        await collector.add(entry.rawPayload)
      } }
      // RxLogService subscribes after an async database load; probe until it is live.
      try await waitUntil("rx log subscribed") {
        await rig.transport.simulateReceive(ReceptionCaptureServiceTests.frame(packet: ReceptionCaptureServiceTests.parsedPacket(0xEE)))
        return await collector.count > 0
      }
      await rig.transport.clearSentData()
      await rig.session.startAutoMessageFetching()

      let packets = (0..<5).map { ReceptionCaptureServiceTests.parsedPacket(UInt8($0)) }
      for packet in packets {
        await rig.transport.simulateReceive(ReceptionCaptureServiceTests.frame(packet: packet))
      }
      await rig.transport.simulateReceive(Data([ResponseCode.messagesWaiting.rawValue]))
      try await waitUntil("auto-fetch poll with capture \(captureOn)") { await rig.transport.sentData.count >= 1 }
      await rig.transport.simulateReceive(Data([ResponseCode.noMoreMessages.rawValue]))
      try await waitUntil("rx log saw all five with capture \(captureOn)") { await collector.contains(packets) }
      try await Task.sleep(for: .milliseconds(100))
      polls[captureOn] = await rig.transport.sentData
      #expect(polls[captureOn]?.first == Data([CommandCode.getMessage.rawValue]))
      if captureOn {
        try await waitUntil("frames captured") { await rig.services.receptionCaptureService.currentStatus().capturedCount >= 5 }
      }
      consumer.cancel()
      await rig.close()
    }
    #expect(polls[true] == polls[false])
  }

  private static func pairing() -> AccessorySetupPairingService {
    let kit = MockAccessorySetupKitService()
    kit.isSessionActive = false
    return AccessorySetupPairingService(accessorySetupKit: kit)
  }

  @Test
  func `the setting is off by default and persists across managers`() async throws {
    let (defaults, suite) = try Self.defaults()
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let directory = FileReceptionStoreTests.TempDirectory()
    let model = try PersistenceStore.createContainer(inMemory: true)
    let first = ConnectionManager(
      modelContainer: model, defaults: defaults, stateMachine: MockBLEStateMachine(),
      transport: MockMeshTransport(), pairing: Self.pairing(), receptionStore: FileReceptionStore(directory: directory.url)
    )
    #expect(first.isReceptionCaptureEnabled == false)
    #expect(await first.receptionCaptureSummary() == ReceptionCaptureSummary(enabled: false, capturedCount: 0, droppedCount: 0, storedCount: 0))

    await first.setReceptionCaptureEnabled(true)
    #expect(first.isReceptionCaptureEnabled)
    let second = ConnectionManager(
      modelContainer: model, defaults: defaults, stateMachine: MockBLEStateMachine(),
      transport: MockMeshTransport(), pairing: Self.pairing(), receptionStore: FileReceptionStore(directory: directory.url)
    )
    #expect(second.isReceptionCaptureEnabled)

    await second.setReceptionCaptureEnabled(false)
    let third = ConnectionManager(
      modelContainer: model, defaults: defaults, stateMachine: MockBLEStateMachine(),
      transport: MockMeshTransport(), pairing: Self.pairing(), receptionStore: FileReceptionStore(directory: directory.url)
    )
    #expect(third.isReceptionCaptureEnabled == false)
  }

  @Test
  func `the summary counts the store, and clearing empties it without changing the setting`() async throws {
    let (defaults, suite) = try Self.defaults()
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let directory = FileReceptionStoreTests.TempDirectory()
    let store = FileReceptionStore(directory: directory.url, maxRecords: 3, compactionFraction: 1)
    try await store.deliver(FileReceptionStoreTests.records(10...14))
    let manager = try ConnectionManager(
      modelContainer: PersistenceStore.createContainer(inMemory: true), defaults: defaults,
      stateMachine: MockBLEStateMachine(), transport: MockMeshTransport(), pairing: Self.pairing(), receptionStore: store
    )
    await manager.setReceptionCaptureEnabled(true)
    #expect(await manager.receptionCaptureSummary() == ReceptionCaptureSummary(enabled: true, capturedCount: 0, droppedCount: 2, storedCount: 3))

    try await manager.clearCapturedReceptions()
    #expect(await manager.receptionCaptureSummary() == ReceptionCaptureSummary(enabled: true, capturedCount: 0, droppedCount: 0, storedCount: 0))
    #expect(manager.isReceptionCaptureEnabled)
  }

  @Test
  func `a connection made with the setting on captures, and turning it off reaches the live connection`() async throws {
    let directory = FileReceptionStoreTests.TempDirectory()
    let env = try ConnectionManagerRadioTestHarness(receptionStore: FileReceptionStore(directory: directory.url))
    do {
      await env.manager.setReceptionCaptureEnabled(true)
      _ = try await env.connect(.bluetooth)
      let services = try #require(env.manager.currentConnection?.services)
      try await waitUntil("capture enabled on the new connection") {
        await services.receptionCaptureService.currentStatus().enabled
      }
      await env.manager.setReceptionCaptureEnabled(false)
      #expect(await services.receptionCaptureService.currentStatus().enabled == false)
      #expect(await env.manager.receptionCaptureSummary().enabled == false)
    } catch {
      await env.close()
      throw error
    }
    await env.close()
  }
}

private actor FrameCollector {
  private var all: [Data] = []
  var count: Int {
    all.count
  }

  func add(_ data: Data) {
    all.append(data)
  }

  func contains(_ packets: [Data]) -> Bool {
    packets.allSatisfy { all.contains($0) }
  }
}
