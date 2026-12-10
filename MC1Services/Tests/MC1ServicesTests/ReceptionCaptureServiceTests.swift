import Foundation
@testable import MC1Services
import MeshCore
import Testing

/// Synthetic frames only: every 0x88 frame is `[0x88, snr*4, rssi] + rawPacket`, driven through a real `MeshCoreSession` over `MockTransport`.
@Suite("ReceptionCaptureService", .timeLimit(.minutes(1)))
struct ReceptionCaptureServiceTests {
  /// Flood text-message packet the RF parser understands: header, path length 0, payload.
  static func parsedPacket(_ tail: UInt8 = 0x01) -> Data {
    Data([0x09, 0x00, 0xAA, 0xBB, tail])
  }

  /// Reserved path-length mode (0xC0): the RF parser rejects it, so the event is `.logData`.
  static func unparsedPacket(_ tail: UInt8 = 0x01) -> Data {
    Data([0x09, 0xC0, 0x11, tail])
  }

  static func frame(snr: Int8 = 40, rssi: Int8 = -90, packet: Data) -> Data {
    Data([ResponseCode.logData.rawValue, UInt8(bitPattern: snr), UInt8(bitPattern: rssi)]) + packet
  }

  struct Rig {
    let transport: MockTransport
    let session: MeshCoreSession
    let sink: InMemoryReceptionSink
    let service: ReceptionCaptureService
  }

  private func makeRig(capacity: Int = 1000, batchSize: Int = 100, clock: @escaping @Sendable () -> Int64 = { 1_700_000_000_000 }) async throws -> Rig {
    let transport = MockTransport()
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: 10, clientIdentifier: "Capture-Tests")
    )
    let startTask = Task { try await session.start() }
    try await waitUntil("appStart should be sent") { await transport.sentData.count >= 1 }
    await transport.simulateReceive(Self.selfInfoPacket())
    try await startTask.value
    await transport.clearSentData()
    let sink = InMemoryReceptionSink()
    let service = ReceptionCaptureService(
      session: session, sink: sink, capacity: capacity, batchSize: batchSize, flushInterval: .seconds(3600), now: clock
    )
    return Rig(transport: transport, session: session, sink: sink, service: service)
  }

  static func selfInfoPacket() -> Data {
    var payload = Data([ResponseCode.selfInfo.rawValue])
    payload.append(0x01)
    payload.append(UInt8(bitPattern: Int8(20)))
    payload.append(UInt8(bitPattern: Int8(22)))
    payload.append(Data(repeating: 0xAA, count: 32))
    payload.append(contentsOf: withUnsafeBytes(of: Int32(0).littleEndian) { Data($0) })
    payload.append(contentsOf: withUnsafeBytes(of: Int32(0).littleEndian) { Data($0) })
    payload.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
    payload.append(contentsOf: withUnsafeBytes(of: UInt32(910_525).littleEndian) { Data($0) })
    payload.append(contentsOf: withUnsafeBytes(of: UInt32(62500).littleEndian) { Data($0) })
    payload.append(0x07)
    payload.append(0x05)
    payload.append(Data("TestNode".utf8))
    return payload
  }

  @Test
  func `parsed and unparsed frames are both captured with raw bytes unchanged`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()

    let parsed = Self.parsedPacket(0x07)
    let unparsed = Self.unparsedPacket(0x08)
    await rig.transport.simulateReceive(Self.frame(snr: 22, rssi: -101, packet: parsed))
    await rig.transport.simulateReceive(Self.frame(snr: -8, rssi: -60, packet: unparsed))
    try await waitUntil("both frames captured") { await rig.service.currentStatus().capturedCount == 2 }
    await rig.service.flush()

    let got = await rig.sink.received
    #expect(got.count == 2)
    #expect(got[0].rawBytes == parsed)
    #expect(got[0].parsed)
    #expect(got[0].payloadType == 2)
    #expect(got[0].routeType == 1)
    #expect(got[0].snrDb == 5.5)
    #expect(got[0].rssiDbm == -101)
    #expect(got[1].rawBytes == unparsed)
    #expect(!got[1].parsed)
    #expect(got[1].payloadType == nil)
    #expect(got[1].routeType == nil)
    #expect(got[1].snrDb == -2.0)
    #expect(got[1].rssiDbm == -60)
    #expect(got.allSatisfy { $0.receivedAtMs == 1_700_000_000_000 })
    #expect(got.allSatisfy { $0.deviceKeyHex == String(repeating: "aa", count: 32) && !$0.deviceKeyAuthenticated })
    let status = await rig.service.currentStatus()
    #expect(status.deliveredCount == 2)
    #expect(status.lastReceivedAtMs == 1_700_000_000_000)
    #expect(status.deviceKeyHex == String(repeating: "aa", count: 32))
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `ids are unique and sequence rises, restarting with a new epoch`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    for index in 0..<5 {
      await rig.transport.simulateReceive(Self.frame(packet: Self.parsedPacket(UInt8(index))))
    }
    try await waitUntil("five captured") { await rig.service.currentStatus().capturedCount == 5 }
    await rig.service.flush()
    let first = await rig.sink.received
    #expect(Set(first.map(\.id)).count == 5)
    #expect(first.map(\.sequence) == [1, 2, 3, 4, 5])
    #expect(Set(first.map(\.sessionEpoch)).count == 1)

    await rig.service.setEnabled(false)
    await rig.service.setEnabled(true)
    await rig.transport.simulateReceive(Self.frame(packet: Self.parsedPacket(9)))
    try await waitUntil("sixth captured") { await rig.service.currentStatus().capturedCount == 6 }
    await rig.service.flush()
    let all = await rig.sink.received
    #expect(all.count == 6)
    #expect(all[5].sequence == 1)
    #expect(all[5].sessionEpoch != all[0].sessionEpoch)
    #expect(Set(all.map(\.id)).count == 6)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `overflow drops the oldest and counts it`() async throws {
    let rig = try await makeRig(capacity: 3)
    await rig.service.setEnabled(true)
    await rig.service.start()
    for index in 0..<5 {
      await rig.transport.simulateReceive(Self.frame(packet: Self.parsedPacket(UInt8(index))))
    }
    try await waitUntil("five captured") { await rig.service.currentStatus().capturedCount == 5 }
    let before = await rig.service.currentStatus()
    #expect(before.droppedCount == 2)
    await rig.service.flush()
    let got = await rig.sink.received
    #expect(got.map(\.sequence) == [3, 4, 5])
    #expect(await rig.service.currentStatus().deliveredCount == 3)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `delivery is batched and a failing sink is counted and retried`() async throws {
    let rig = try await makeRig(batchSize: 2)
    await rig.service.setEnabled(true)
    await rig.service.start()
    for index in 0..<5 {
      await rig.transport.simulateReceive(Self.frame(packet: Self.parsedPacket(UInt8(index))))
    }
    try await waitUntil("five captured") { await rig.service.currentStatus().capturedCount == 5 }

    await rig.sink.failNext(1)
    await rig.service.flush()
    #expect(await rig.service.currentStatus().sinkFailureCount == 1)
    #expect(await rig.service.currentStatus().deliveredCount == 0)

    await rig.service.flush()
    #expect(await rig.sink.batchSizes == [2, 2, 1])
    #expect(await rig.sink.received.map(\.sequence) == [1, 2, 3, 4, 5])
    #expect(await rig.service.currentStatus().deliveredCount == 5)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `disabled capture records nothing`() async throws {
    let rig = try await makeRig()
    await rig.service.start()
    #expect(await rig.service.currentStatus().enabled == false)
    await rig.transport.simulateReceive(Self.frame(packet: Self.parsedPacket()))
    await rig.transport.simulateReceive(Self.frame(packet: Self.unparsedPacket()))
    // A later frame the session fully processes proves the earlier ones were dispatched.
    await rig.session.startAutoMessageFetching()
    await rig.transport.simulateReceive(Data([ResponseCode.messagesWaiting.rawValue]))
    try await waitUntil("poll sent") { await rig.transport.sentData.count == 1 }
    await rig.service.flush()
    let status = await rig.service.currentStatus()
    #expect(status.capturedCount == 0)
    #expect(await rig.sink.received.isEmpty)

    await rig.service.setEnabled(true)
    await rig.service.setEnabled(false)
    await rig.transport.simulateReceive(Self.frame(packet: Self.parsedPacket()))
    await rig.transport.simulateReceive(Data([ResponseCode.noMoreMessages.rawValue]))
    try await Task.sleep(for: .milliseconds(100))
    #expect(await rig.service.currentStatus().capturedCount == 0)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `capture does not consume the chat path`() async throws {
    for captureOn in [false, true] {
      let rig = try await makeRig()
      if captureOn {
        await rig.service.setEnabled(true)
        await rig.service.start()
      }
      await rig.session.startAutoMessageFetching()
      // More rxLogData than a subscriber buffer holds, then the chat notification.
      for index in 0..<150 {
        await rig.transport.simulateReceive(Self.frame(packet: Self.parsedPacket(UInt8(truncatingIfNeeded: index))))
      }
      await rig.transport.simulateReceive(Data([ResponseCode.messagesWaiting.rawValue]))
      try await waitUntil("auto-fetch poll with capture \(captureOn)") { await rig.transport.sentData.count == 1 }
      let poll = await rig.transport.sentData[0]

      await rig.transport.simulateReceive(Data([ResponseCode.noMoreMessages.rawValue]))
      try await Task.sleep(for: .milliseconds(100))
      #expect(await rig.transport.sentData.count == 1, "capture \(captureOn): exactly one poll, same as without capture")
      #expect(poll == Data([0x0A]), "capture \(captureOn): the poll is the plain get-message command")
      if captureOn {
        try await waitUntil("some frames captured") { await rig.service.currentStatus().capturedCount > 0 }
      }
      await rig.service.stop()
      await rig.session.stop()
    }
  }

  @Test
  func `RxLogService still receives every parsed event while capture runs`() async throws {
    let rig = try await makeRig()
    let store = try PersistenceStore(modelContainer: PersistenceStore.createContainer(inMemory: true))
    let rxLog = RxLogService(session: rig.session, dataStore: store, heardRepeatsService: nil)
    await rxLog.startEventMonitoring(radioID: UUID())
    let collector = RawCollector()
    let stream = rxLog.entryStream()
    let consumer = Task { for await entry in stream {
      await collector.add(entry.rawPayload)
    } }

    await rig.service.setEnabled(true)
    await rig.service.start()

    // RxLogService subscribes after an async database load; probe until it is live.
    let probe = Self.parsedPacket(0xEE)
    try await waitUntil("rx log subscribed") {
      await rig.transport.simulateReceive(Self.frame(packet: probe))
      return await collector.count > 0
    }
    await collector.reset()

    let packets = (0..<5).map { Self.parsedPacket(UInt8($0)) }
    for packet in packets {
      await rig.transport.simulateReceive(Self.frame(packet: packet))
    }
    try await waitUntil("rx log saw all five") { await collector.contains(packets) }
    #expect(await collector.all.filter { packets.contains($0) }.count == 5)

    consumer.cancel()
    await rxLog.stopEventMonitoring()
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `status codes round trip as JSON with snake_case keys and no decrypted content`() throws {
    let record = CapturedReception(
      sequence: 1, sessionEpoch: UUID(), deviceKeyHex: "ab", receivedAtMs: 5, rawBytes: Data([1, 2]),
      snrDb: 1.5, rssiDbm: -80, parsed: true, payloadType: 2, routeType: 1
    )
    let data = try JSONEncoder().encode(record)
    let decoded = try JSONDecoder().decode(CapturedReception.self, from: data)
    #expect(decoded == record)
    let keys = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any]).keys.sorted()
    #expect(keys == [
      "device_key", "device_key_authenticated", "device_key_hex", "id", "parsed", "payload_type", "raw_bytes",
      "received_at_ms", "route_type", "rssi_dbm", "sequence", "session_epoch", "snr_db", "source"
    ])
    #expect(decoded.source == .rxLog)
    #expect(decoded.deviceKey == .claimed)
  }
}

private actor RawCollector {
  private(set) var all: [Data] = []
  var count: Int {
    all.count
  }

  func add(_ data: Data) {
    all.append(data)
  }

  func reset() {
    all = []
  }

  func contains(_ packets: [Data]) -> Bool {
    packets.allSatisfy { all.contains($0) }
  }
}

private func waitUntil(
  timeout: Duration = .seconds(10),
  _ message: String,
  condition: @escaping @Sendable () async -> Bool
) async throws {
  let deadline = ContinuousClock.now + timeout
  while ContinuousClock.now < deadline {
    if await condition() { return }
    try await Task.sleep(for: .milliseconds(10))
  }
  if await condition() { return }
  throw WaitTimeout(message: message)
}

private struct WaitTimeout: Error, CustomStringConvertible {
  let message: String
  var description: String {
    message
  }
}
