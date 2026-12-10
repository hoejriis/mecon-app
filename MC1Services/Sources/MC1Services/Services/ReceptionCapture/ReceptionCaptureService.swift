import Foundation
import MeshCore
import OSLog

private let logger = PersistentLogger(subsystem: "com.mc1", category: "ReceptionCapture")

/// Records every packet the connected Companion reports hearing, into a bounded local buffer drained to a sink in batches.
///
/// Off by default. It owns its own event subscription, so it never consumes events another
/// service or the chat queue relies on, and it sends nothing to the radio. Frames the parser
/// understood (`.rxLogData`) and frames it did not (`.logData`) are both captured.
public actor ReceptionCaptureService {
  private let session: MeshCoreSession
  private let sink: any ReceptionSink
  private let capacity: Int
  private let batchSize: Int
  private let flushInterval: Duration
  private let now: @Sendable () -> Int64

  private var enabled = false
  private var started = false
  private var buffer: [CapturedReception] = []
  private var epoch = UUID()
  private var nextSequence: UInt64 = 1
  private var status = ReceptionCaptureStatus()

  private var subscriptionID: UUID?
  private var monitorTask: Task<Void, Never>?
  private var flushTask: Task<Void, Never>?
  private var isFlushing = false

  /// - Parameters:
  ///   - capacity: Maximum records held awaiting delivery; the oldest is dropped (and counted) beyond it.
  ///   - batchSize: Maximum records per sink call.
  ///   - flushInterval: Delay between background delivery passes.
  ///   - now: Clock returning milliseconds since the Unix epoch (UTC).
  public init(
    session: MeshCoreSession,
    sink: any ReceptionSink,
    capacity: Int = 1000,
    batchSize: Int = 100,
    flushInterval: Duration = .seconds(2),
    now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
  ) {
    self.session = session
    self.sink = sink
    self.capacity = max(1, capacity)
    self.batchSize = max(1, batchSize)
    self.flushInterval = flushInterval
    self.now = now
  }

  deinit {
    monitorTask?.cancel()
    flushTask?.cancel()
  }

  // MARK: - Public API

  public func currentStatus() -> ReceptionCaptureStatus {
    status
  }

  /// Turns capture on or off. Enabling begins a new session epoch with sequence numbers restarting at 1.
  public func setEnabled(_ newValue: Bool) async {
    guard newValue != enabled else { return }
    enabled = newValue
    status.enabled = newValue
    if newValue {
      epoch = UUID()
      nextSequence = 1
      await beginMonitoringIfPossible()
    } else {
      await endMonitoring()
    }
  }

  /// Allows capture to run while the connection's services run. Does nothing while disabled.
  public func start() async {
    started = true
    await beginMonitoringIfPossible()
  }

  /// Stops capture and attempts one last delivery of what is buffered.
  public func stop() async {
    started = false
    await endMonitoring()
    await flush()
  }

  /// Delivers everything buffered to the sink now, in batches. Safe to call at any time.
  public func flush() async {
    guard !isFlushing else { return }
    isFlushing = true
    defer { isFlushing = false }
    while !buffer.isEmpty {
      let batch = Array(buffer.prefix(batchSize))
      buffer.removeFirst(batch.count)
      do {
        try await sink.deliver(batch)
        status.deliveredCount += batch.count
      } catch {
        status.sinkFailureCount += 1
        logger.warning("Reception sink failed; \(batch.count) records returned to the buffer")
        requeueAtFront(batch)
        return
      }
    }
  }

  /// Discards records not yet delivered, without counting them as dropped. Used when the user clears captured data.
  public func discardBuffered() {
    buffer.removeAll()
  }

  // MARK: - Monitoring

  private func beginMonitoringIfPossible() async {
    guard enabled, started, monitorTask == nil else { return }
    let tracked = await session.eventsTracked()
    guard enabled, started, monitorTask == nil else {
      await session.finishEvents(id: tracked.id)
      return
    }
    subscriptionID = tracked.id
    let stream = tracked.stream
    monitorTask = Task(priority: .utility) { [weak self] in
      for await event in stream {
        guard !Task.isCancelled, let self else { break }
        await handle(event)
      }
    }
    flushTask = Task(priority: .utility) { [weak self, flushInterval] in
      while !Task.isCancelled {
        try? await Task.sleep(for: flushInterval)
        guard !Task.isCancelled, let self else { break }
        await flush()
      }
    }
  }

  private func endMonitoring() async {
    monitorTask?.cancel()
    flushTask?.cancel()
    monitorTask = nil
    flushTask = nil
    if let id = subscriptionID {
      subscriptionID = nil
      await session.finishEvents(id: id)
    }
  }

  // MARK: - Recording

  private func handle(_ event: MeshEvent) async {
    guard enabled else { return }
    switch event {
    case let .rxLogData(parsed):
      await record(
        raw: parsed.rawPayload, snr: parsed.snr, rssi: parsed.rssi,
        parsed: true, payloadType: parsed.payloadTypeBits, routeType: parsed.routeType.rawValue
      )
    case let .logData(info):
      await record(raw: info.payload, snr: info.snr, rssi: info.rssi, parsed: false, payloadType: nil, routeType: nil)
    default:
      break
    }
  }

  private func record(raw: Data, snr: Double?, rssi: Int?, parsed: Bool, payloadType: UInt8?, routeType: UInt8?) async {
    let keyHex = await session.currentSelfInfo?.publicKey.map { String(format: "%02x", $0) }.joined()
    let receivedAt = now()
    let record = CapturedReception(
      sequence: nextSequence,
      sessionEpoch: epoch,
      deviceKeyHex: keyHex,
      receivedAtMs: receivedAt,
      rawBytes: raw,
      snrDb: snr,
      rssiDbm: rssi,
      parsed: parsed,
      payloadType: payloadType,
      routeType: routeType
    )
    nextSequence += 1
    status.capturedCount += 1
    status.lastReceivedAtMs = receivedAt
    status.deviceKeyHex = keyHex
    buffer.append(record)
    trimToCapacity()
  }

  private func requeueAtFront(_ batch: [CapturedReception]) {
    buffer.insert(contentsOf: batch, at: 0)
    trimToCapacity()
  }

  private func trimToCapacity() {
    let overflow = buffer.count - capacity
    guard overflow > 0 else { return }
    buffer.removeFirst(overflow)
    status.droppedCount += overflow
  }
}
