import Foundation
@testable import MC1Services
import MeshCore
import Testing

/// The MECON `observations` stream as a second capture source, driven through a real `MeshCoreSession` over
/// `MockTransport`. The device side is a synthetic double that answers interface requests with `0x7F` frames.
@Suite("ReceptionObservationsSource", .timeLimit(.minutes(1)))
struct ReceptionObservationsSourceTests {
  typealias Base = ReceptionCaptureServiceTests

  struct Rig {
    let transport: MockTransport
    let session: MeshCoreSession
    let sink: InMemoryReceptionSink
    let service: ReceptionCaptureService
  }

  static let fastConfiguration = ObservationsSourceConfiguration(
    requestTimeout: 2, lifetimeSeconds: 300, renewInterval: .seconds(3600), maxHelloPages: 4, incompleteRetries: 2
  )

  private func makeRig(observations: ObservationsSourceConfiguration? = fastConfiguration) async throws -> Rig {
    let transport = MockTransport()
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: 10, clientIdentifier: "Observation-Tests")
    )
    let startTask = Task { try await session.start() }
    try await waitUntil("appStart should be sent") { await transport.sentData.count >= 1 }
    await transport.simulateReceive(Base.selfInfoPacket())
    try await startTask.value
    await transport.clearSentData()
    let sink = InMemoryReceptionSink()
    let service = ReceptionCaptureService(
      session: session, sink: sink, flushInterval: .seconds(3600), now: { 1_700_000_000_000 }, observations: observations
    )
    return Rig(transport: transport, session: session, sink: sink, service: service)
  }

  // MARK: - Device double

  /// The interface requests the app has written so far, decoded.
  static func interfaceRequests(_ transport: MockTransport) async -> [[String: Any]] {
    await transport.sentData.compactMap { frame -> [String: Any]? in
      guard frame.first == 0x7F, frame.count > 4 else { return nil }
      #expect(frame[2] == 0 && frame[3] == 1, "a request is one frame")
      return try? JSONSerialization.jsonObject(with: frame.dropFirst(4)) as? [String: Any]
    }
  }

  /// Waits for the `n`th interface request (1-based) and returns it.
  static func request(_ number: Int, from transport: MockTransport) async throws -> [String: Any] {
    try await waitUntil("interface request \(number)") { await interfaceRequests(transport).count >= number }
    return await interfaceRequests(transport)[number - 1]
  }

  static func send(_ envelope: [String: Any], xid: UInt8, to transport: MockTransport) async throws {
    let message = try JSONSerialization.data(withJSONObject: envelope)
    let frames = try #require(MECONInterfaceFrames.frames(for: message, xid: xid))
    for frame in frames {
      await transport.simulateReceive(frame)
    }
  }

  static func answer(
    _ request: [String: Any], status: String = "ok", result: [String: Any] = [:], error: String? = nil,
    xid: UInt8, to transport: MockTransport
  ) async throws {
    var envelope: [String: Any] = ["v": 1, "id": request["id"] as? String ?? "", "status": status, "result": result]
    if let error { envelope["error"] = error }
    try await send(envelope, xid: xid, to: transport)
  }

  static var helloWithObservations: [String: Any] {
    [
      "interface": "1.0", "device_id": String(repeating: "0", count: 32), "node_key": String(repeating: "a", count: 64),
      "role": "companion", "hardware": "Test Board", "firmware": "v0.0.0", "upstream": "1.18", "epoch": 4,
      "capabilities": ["hello", "status.get", "sub.start", "sub.stop", "stream.health", "stream.observations"]
    ]
  }

  static var helloWithoutObservations: [String: Any] {
    [
      "interface": "1.0", "device_id": String(repeating: "0", count: 32), "node_key": String(repeating: "a", count: 64),
      "role": "companion", "hardware": "Test Board", "firmware": "v0.0.0", "upstream": "1.18", "epoch": 4,
      "capabilities": ["hello", "status.get", "sub.start", "sub.stop", "stream.health"]
    ]
  }

  /// A long raw packet so the event takes several frames.
  static func rawPacket(_ tail: UInt8) -> Data {
    Data([0x09, 0x00]) + Data(repeating: 0xC3, count: 180) + Data([tail])
  }

  static func observationEvent(seq: Int, epoch: Int = 4, raw: Data, dropped: Int = 0) -> [String: Any] {
    [
      "v": 1, "ev": "observations", "seq": seq, "epoch": epoch, "ts": 1_800_000_000,
      "data": [
        "raw": raw.map { String(format: "%02x", $0) }.joined(), "len": raw.count, "type": 2, "route": "flood",
        "path_len": 0, "fp": "0011223344556677", "freq_mhz": 869.5, "bw_khz": 62.5, "sf": 8, "cr": 8,
        "outcome": "filtered", "rssi_dbm": -97, "snr_db": 6.25, "dropped": dropped
      ] as [String: Any]
    ]
  }

  /// Runs hello and sub.start to an active subscription.
  private func subscribe(_ rig: Rig) async throws {
    let hello = try await Self.request(1, from: rig.transport)
    #expect(hello["op"] as? String == "hello")
    try await Self.answer(hello, result: Self.helloWithObservations, xid: 1, to: rig.transport)
    let subscribe = try await Self.request(2, from: rig.transport)
    try await Self.answer(subscribe, result: ["stream": "observations", "period_s": NSNull(), "lifetime_s": 300], xid: 2, to: rig.transport)
    try await waitUntil("subscription active") { await rig.service.currentStatus().observationsActive }
  }

  // MARK: - Capability absent

  @Test
  func `without the configuration nothing is written to the device`() async throws {
    let rig = try await makeRig(observations: nil)
    await rig.service.setEnabled(true)
    await rig.service.start()
    await rig.transport.simulateReceive(Base.frame(packet: Base.parsedPacket()))
    try await waitUntil("raw-log frame captured") { await rig.service.currentStatus().capturedCount == 1 }
    try await Self.send(Self.observationEvent(seq: 1, raw: Self.rawPacket(1)), xid: 7, to: rig.transport)
    try await Task.sleep(for: .milliseconds(200))
    #expect(await rig.transport.sentData.isEmpty)
    #expect(await rig.service.currentStatus().capturedCount == 1)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `a stock Companion's error reply ends the probe and capture stays raw-log only`() async throws {
    var configuration = Self.fastConfiguration
    configuration.requestTimeout = 8
    let rig = try await makeRig(observations: configuration)
    await rig.service.setEnabled(true)
    await rig.service.start()
    let hello = try await Self.request(1, from: rig.transport)
    #expect(hello["op"] as? String == "hello")
    #expect(hello["v"] as? Int == 1)
    // ERR_CODE_UNSUPPORTED_CMD, as stock firmware answers an unknown command.
    await rig.transport.simulateReceive(Data([ResponseCode.error.rawValue, 0x01]))
    // The error is the probe's answer: the next native command goes out at once, not after the probe's timeout.
    await rig.session.startAutoMessageFetching()
    await rig.transport.simulateReceive(Data([ResponseCode.messagesWaiting.rawValue]))
    try await waitUntil(timeout: .seconds(3), "poll sent after the probe") { await rig.transport.sentData.count == 2 }
    #expect(await rig.transport.sentData[1] == Data([0x0A]))
    await rig.transport.simulateReceive(Data([ResponseCode.noMoreMessages.rawValue]))

    // Events that arrive anyway are not captured; raw-log frames are, as before.
    try await Self.send(Self.observationEvent(seq: 1, raw: Self.rawPacket(1)), xid: 7, to: rig.transport)
    await rig.transport.simulateReceive(Base.frame(packet: Base.parsedPacket(0x05)))
    try await waitUntil("raw-log frame captured") { await rig.service.currentStatus().capturedCount == 1 }
    await rig.service.flush()
    let records = await rig.sink.received
    #expect(records.count == 1)
    #expect(records.allSatisfy { $0.source == .rxLog && $0.fingerprintHex == nil })
    #expect(await Self.interfaceRequests(rig.transport).count == 1, "only the hello")
    let status = await rig.service.currentStatus()
    #expect(!status.observationsActive)
    #expect(status.deviceDroppedCount == 0)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `a native OK in answer to the interface frame also ends the probe`() async throws {
    var configuration = Self.fastConfiguration
    configuration.requestTimeout = 8
    let rig = try await makeRig(observations: configuration)
    await rig.service.setEnabled(true)
    await rig.service.start()
    _ = try await Self.request(1, from: rig.transport)
    await rig.transport.simulateOK()
    await rig.session.startAutoMessageFetching()
    await rig.transport.simulateReceive(Data([ResponseCode.messagesWaiting.rawValue]))
    try await waitUntil(timeout: .seconds(3), "poll sent after the probe") { await rig.transport.sentData.count == 2 }
    await rig.transport.simulateReceive(Data([ResponseCode.noMoreMessages.rawValue]))
    #expect(await Self.interfaceRequests(rig.transport).count == 1)
    #expect(await !rig.service.currentStatus().observationsActive)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `a hello that does not list the stream sends no subscription`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    let hello = try await Self.request(1, from: rig.transport)
    try await Self.answer(hello, result: Self.helloWithoutObservations, xid: 1, to: rig.transport)
    try await Task.sleep(for: .milliseconds(300))
    try await Self.send(Self.observationEvent(seq: 1, raw: Self.rawPacket(1)), xid: 2, to: rig.transport)
    try await Task.sleep(for: .milliseconds(200))
    #expect(await Self.interfaceRequests(rig.transport).count == 1)
    #expect(await rig.service.currentStatus().capturedCount == 0)
    #expect(await !rig.service.currentStatus().observationsActive)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `a refused hello sends no subscription`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    let hello = try await Self.request(1, from: rig.transport)
    // Whatever a refusal carries, it is not a capability list.
    try await Self.answer(
      hello, status: "refused", result: Self.helloWithObservations, error: "untrusted-transport", xid: 1, to: rig.transport
    )
    try await Task.sleep(for: .milliseconds(300))
    #expect(await Self.interfaceRequests(rig.transport).count == 1)
    #expect(await !rig.service.currentStatus().observationsActive)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `disabled capture sends nothing`() async throws {
    let rig = try await makeRig()
    await rig.service.start()
    try await Task.sleep(for: .milliseconds(200))
    #expect(await rig.transport.sentData.isEmpty)
    await rig.service.stop()
    await rig.session.stop()
  }

  // MARK: - Capability present

  @Test
  func `the capability on a later hello page is found through the cursor`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    let first = try await Self.request(1, from: rig.transport)
    let firstArgs = try #require(first["args"] as? [String: Any])
    #expect(Set(firstArgs.keys) == ["nonce"], "the first page carries only the proof's nonce")
    var page1 = Self.helloWithoutObservations
    page1["next"] = 2
    try await Self.answer(first, result: page1, xid: 1, to: rig.transport)
    let second = try await Self.request(2, from: rig.transport)
    #expect(second["op"] as? String == "hello")
    #expect((second["args"] as? [String: Any])?["cursor"] as? Int == 2)
    #expect((second["args"] as? [String: Any])?["nonce"] == nil, "only the first page carries a nonce")
    try await Self.answer(second, result: ["capabilities": ["stream.observations"]], xid: 2, to: rig.transport)
    let subscribe = try await Self.request(3, from: rig.transport)
    #expect(subscribe["op"] as? String == "sub.start")
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `observations arrive as records marked with their source`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    let hello = try await Self.request(1, from: rig.transport)
    try await Self.answer(hello, result: Self.helloWithObservations, xid: 1, to: rig.transport)
    let subscribe = try await Self.request(2, from: rig.transport)
    #expect(subscribe["op"] as? String == "sub.start")
    let args = try #require(subscribe["args"] as? [String: Any])
    #expect(args["stream"] as? String == "observations")
    #expect(args["lifetime_s"] as? Int == 300)
    #expect(args["period_s"] == nil, "an event stream takes no period")
    #expect(subscribe["id"] as? String != hello["id"] as? String)
    try await Self.answer(subscribe, result: ["stream": "observations", "period_s": NSNull(), "lifetime_s": 300], xid: 2, to: rig.transport)
    try await waitUntil("subscription active") { await rig.service.currentStatus().observationsActive }

    let raw = Self.rawPacket(0x42)
    try await Self.send(Self.observationEvent(seq: 10, raw: raw), xid: 3, to: rig.transport)
    await rig.transport.simulateReceive(Base.frame(snr: 25, rssi: -97, packet: raw))
    try await waitUntil("both sources captured") { await rig.service.currentStatus().capturedCount == 2 }
    await rig.service.flush()

    let records = await rig.sink.received
    let observation = try #require(records.first { $0.source == .observations })
    let rxLog = try #require(records.first { $0.source == .rxLog })
    #expect(observation.rawBytes == raw)
    #expect(observation.fingerprintHex == "0011223344556677")
    #expect(observation.frequencyMHz == 869.5)
    #expect(observation.bandwidthKHz == 62.5)
    #expect(observation.spreadingFactor == 8)
    #expect(observation.codingRate == 8)
    #expect(observation.outcome == "filtered")
    #expect(observation.pathLength == 0)
    #expect(observation.payloadType == 2)
    #expect(observation.routeType == 1)
    #expect(observation.rssiDbm == -97)
    #expect(observation.snrDb == 6.25)
    #expect(observation.parsed)
    #expect(observation.deviceEpoch == 4)
    #expect(observation.deviceSequence == 10)
    #expect(observation.deviceTimestamp == 1_800_000_000)
    #expect(observation.deviceDropped == 0)
    #expect(observation.deviceKeyHex == String(repeating: "aa", count: 32))
    #expect(!observation.deviceKeyAuthenticated)
    #expect(observation.deviceKey == .claimed, "a hello with no signature proves nothing")
    #expect(rxLog.rawBytes == raw)
    #expect(rxLog.fingerprintHex == nil)
    #expect(Set(records.map(\.sequence)) == [1, 2])
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `the device's drop counts and sequence gaps are counted apart from the app's`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    try await subscribe(rig)

    try await Self.send(Self.observationEvent(seq: 1, raw: Self.rawPacket(1)), xid: 3, to: rig.transport)
    try await Self.send(Self.observationEvent(seq: 2, raw: Self.rawPacket(2), dropped: 3), xid: 4, to: rig.transport)
    // Two events lost on the link: seq 3 and 4.
    try await Self.send(Self.observationEvent(seq: 5, raw: Self.rawPacket(5), dropped: 1), xid: 5, to: rig.transport)
    // A reboot restarts the sequence: not a gap.
    try await Self.send(Self.observationEvent(seq: 1, epoch: 5, raw: Self.rawPacket(6)), xid: 6, to: rig.transport)
    try await waitUntil("four observations") { await rig.service.currentStatus().capturedCount == 4 }

    let status = await rig.service.currentStatus()
    #expect(status.deviceDroppedCount == 4)
    #expect(status.deviceSequenceGapCount == 2)
    #expect(status.droppedCount == 0, "the app's own buffer dropped nothing")
    await rig.service.flush()
    #expect(await rig.sink.received.map(\.deviceDropped) == [0, 3, 1, 0])
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `a refused subscription leaves capture raw-log only`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    let hello = try await Self.request(1, from: rig.transport)
    try await Self.answer(hello, result: Self.helloWithObservations, xid: 1, to: rig.transport)
    let subscribe = try await Self.request(2, from: rig.transport)
    try await Self.answer(subscribe, status: "refused", error: "not-permitted", xid: 2, to: rig.transport)
    try await Task.sleep(for: .milliseconds(300))
    try await Self.send(Self.observationEvent(seq: 1, raw: Self.rawPacket(1)), xid: 3, to: rig.transport)
    try await Task.sleep(for: .milliseconds(200))
    #expect(await rig.service.currentStatus().capturedCount == 0)
    #expect(await !rig.service.currentStatus().observationsActive)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `an incomplete answer is resent after a pause`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    let first = try await Self.request(1, from: rig.transport)
    try await Self.send(["v": 1, "id": "", "status": "invalid", "error": "incomplete"], xid: 1, to: rig.transport)
    let second = try await Self.request(2, from: rig.transport)
    #expect(second["op"] as? String == "hello")
    #expect(second["id"] as? String != first["id"] as? String)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `the subscription is renewed before its lifetime ends`() async throws {
    var configuration = Self.fastConfiguration
    configuration.renewInterval = .milliseconds(200)
    let rig = try await makeRig(observations: configuration)
    await rig.service.setEnabled(true)
    await rig.service.start()
    try await subscribe(rig)
    let renewal = try await Self.request(3, from: rig.transport)
    #expect(renewal["op"] as? String == "sub.start")
    #expect((renewal["args"] as? [String: Any])?["stream"] as? String == "observations")
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `turning capture off stops the subscription and its events`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    try await subscribe(rig)
    await rig.service.setEnabled(false)
    let stop = try await Self.request(3, from: rig.transport)
    #expect(stop["op"] as? String == "sub.stop")
    #expect((stop["args"] as? [String: Any])?["stream"] as? String == "observations")
    try await Self.send(Self.observationEvent(seq: 1, raw: Self.rawPacket(1)), xid: 3, to: rig.transport)
    try await Task.sleep(for: .milliseconds(200))
    #expect(await rig.service.currentStatus().capturedCount == 0)
    #expect(await !rig.service.currentStatus().observationsActive)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `after capture is turned off and on, events wait for a new subscription`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    try await subscribe(rig)
    await rig.service.setEnabled(false)
    _ = try await Self.request(3, from: rig.transport)
    await rig.service.setEnabled(true)
    let hello = try await Self.request(4, from: rig.transport)
    #expect(hello["op"] as? String == "hello")
    try await Self.answer(hello, result: Self.helloWithoutObservations, xid: 3, to: rig.transport)
    try await Task.sleep(for: .milliseconds(200))
    try await Self.send(Self.observationEvent(seq: 1, raw: Self.rawPacket(1)), xid: 4, to: rig.transport)
    try await Task.sleep(for: .milliseconds(200))
    #expect(await rig.service.currentStatus().capturedCount == 0)
    #expect(await !rig.service.currentStatus().observationsActive)
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `the message poll is unchanged while observations run`() async throws {
    let rig = try await makeRig()
    await rig.service.setEnabled(true)
    await rig.service.start()
    try await subscribe(rig)
    await rig.transport.clearSentData()

    await rig.session.startAutoMessageFetching()
    for seq in 1...20 {
      try await Self.send(Self.observationEvent(seq: seq, raw: Self.rawPacket(UInt8(seq))), xid: UInt8(2 + seq), to: rig.transport)
    }
    await rig.transport.simulateReceive(Data([ResponseCode.messagesWaiting.rawValue]))
    try await waitUntil("auto-fetch poll") { await rig.transport.sentData.count == 1 }
    let poll = await rig.transport.sentData[0]
    await rig.transport.simulateReceive(Data([ResponseCode.noMoreMessages.rawValue]))
    try await Task.sleep(for: .milliseconds(100))
    #expect(await rig.transport.sentData.count == 1, "exactly one poll, same as without observations")
    #expect(poll == Data([0x0A]), "the poll is the plain get-message command")
    try await waitUntil("observations captured") { await rig.service.currentStatus().capturedCount == 20 }
    await rig.service.stop()
    await rig.session.stop()
  }

  // MARK: - Stored format

  /// A line exactly as the store wrote it before the observations source existed.
  static let slice2Line = #"{"device_key_authenticated":false,"device_key_hex":"abab","id":"6F1D0C52-6A28-4C38-9D0B-0D5E6B0B7A11","#
    + #""parsed":true,"payload_type":2,"raw_bytes":"CQAK","received_at_ms":1700000000010,"route_type":1,"rssi_dbm":-90,"#
    + #""sequence":10,"session_epoch":"0B6E3F2A-2C4D-4E5F-8A9B-1C2D3E4F5A6B","snr_db":5.5}"#

  @Test
  func `a record stored before the observations source decodes as raw-log`() throws {
    let record = try JSONDecoder().decode(CapturedReception.self, from: Data(Self.slice2Line.utf8))
    #expect(record.source == .rxLog)
    #expect(record.sequence == 10)
    #expect(record.rawBytes == Data([0x09, 0x00, 0x0A]))
    #expect(record.snrDb == 5.5)
    #expect(record.rssiDbm == -90)
    #expect(record.payloadType == 2)
    #expect(record.routeType == 1)
    #expect(record.fingerprintHex == nil)
    #expect(record.frequencyMHz == nil)
    #expect(record.deviceSequence == nil)
    #expect(record.deviceDropped == nil)
  }

  @Test
  func `a store file written before the observations source still loads`() async throws {
    let dir = FileManager.default.temporaryDirectory
      .appending(path: "ReceptionObservationsSourceTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = FileReceptionStore(directory: dir)
    try Data((Self.slice2Line + "\n").utf8).write(to: store.recordsURL)

    let records = try await store.records()
    #expect(records.count == 1)
    #expect(records.first?.source == .rxLog)
    #expect(try await store.status().discardedCorruptCount == 0)

    let observation = CapturedReception(
      sequence: 11, sessionEpoch: UUID(), deviceKeyHex: nil, receivedAtMs: 1, rawBytes: Data([0x09]), snrDb: 1, rssiDbm: -80,
      parsed: true, payloadType: 2, routeType: 1, source: .observations,
      observation: ObservationFields(fingerprintHex: "0011223344556677", frequencyMHz: 869.5, deviceEpoch: 4, deviceSequence: 7)
    )
    try await store.deliver([observation])
    let reopened = try await FileReceptionStore(directory: dir).records()
    #expect(reopened.map(\.source) == [.rxLog, .observations])
    #expect(reopened.last == observation)
  }

  @Test
  func `an observation record round trips with its fields under their own keys`() throws {
    let record = CapturedReception(
      sequence: 1, sessionEpoch: UUID(), deviceKeyHex: "ab", receivedAtMs: 5, rawBytes: Data([1, 2]),
      snrDb: 1.5, rssiDbm: -80, parsed: true, payloadType: 2, routeType: 1, source: .observations,
      observation: ObservationFields(
        fingerprintHex: "0011223344556677", frequencyMHz: 869.5, bandwidthKHz: 62.5, spreadingFactor: 8, codingRate: 8,
        outcome: "duplicate", pathLength: 1, deviceEpoch: 4, deviceSequence: 9, deviceTimestamp: 1_800_000_000, deviceDropped: 2
      )
    )
    let data = try JSONEncoder().encode(record)
    #expect(try JSONDecoder().decode(CapturedReception.self, from: data) == record)
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["source"] as? String == "observations")
    #expect(object["fp"] as? String == "0011223344556677")
    #expect(object["device_seq"] as? Int == 9)
    #expect(object["device_dropped"] as? Int == 2)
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
  throw ObservationWaitTimeout(message: message)
}

private struct ObservationWaitTimeout: Error, CustomStringConvertible {
  let message: String
  var description: String {
    message
  }
}
