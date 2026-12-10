import Foundation
import MeshCore
import OSLog
import Synchronization

private let logger = PersistentLogger(subsystem: "com.mc1", category: "ReceptionCapture")

/// Records every packet the connected Companion reports hearing, into a bounded local buffer drained to a sink in batches.
///
/// Off by default. It owns its own event subscription, so it never consumes events another
/// service or the chat queue relies on, and it sends nothing to the radio. Frames the parser
/// understood (`.rxLogData`) and frames it did not (`.logData`) are both captured.
///
/// With an observations configuration, it also asks the device for the MECON interface's `observations`
/// stream, but only when the device's `hello` lists `stream.observations`. Each observation is recorded
/// beside the raw-log records, marked with its source. A device that does not list it (a stock Companion,
/// which answers the interface code with an error, or a link the device does not allow) gets nothing more
/// than that one `hello`, and capture runs exactly as it does without the configuration.
public actor ReceptionCaptureService {
  private let session: MeshCoreSession
  private let sink: any ReceptionSink
  private let capacity: Int
  private let batchSize: Int
  private let flushInterval: Duration
  private let now: @Sendable () -> Int64
  private let observations: ObservationsSourceConfiguration?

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

  /// The observations source's probe-and-renew loop, while it runs.
  private var observationsTask: Task<Void, Never>?
  /// True from just before `sub.start` is sent until the source stops: the gate for observation events.
  private var observationsWanted = false
  private var reassembler = MECONFrameReassembler()
  private var lastObservation: (epoch: Int64, seq: Int64)?
  private var nextXid: UInt8 = 0
  private var nextRequestNumber = 1
  private let requestPrefix = "rc-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)

  /// - Parameters:
  ///   - capacity: Maximum records held awaiting delivery; the oldest is dropped (and counted) beyond it.
  ///   - batchSize: Maximum records per sink call.
  ///   - flushInterval: Delay between background delivery passes.
  ///   - now: Clock returning milliseconds since the Unix epoch (UTC).
  ///   - observations: When set, the device's `observations` stream is used as a second source if its `hello` lists it.
  public init(
    session: MeshCoreSession,
    sink: any ReceptionSink,
    capacity: Int = 1000,
    batchSize: Int = 100,
    flushInterval: Duration = .seconds(2),
    now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
    observations: ObservationsSourceConfiguration? = nil
  ) {
    self.session = session
    self.sink = sink
    self.capacity = max(1, capacity)
    self.batchSize = max(1, batchSize)
    self.flushInterval = flushInterval
    self.now = now
    self.observations = observations
  }

  deinit {
    monitorTask?.cancel()
    flushTask?.cancel()
    observationsTask?.cancel()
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
    if let observations {
      reassembler = MECONFrameReassembler()
      lastObservation = nil
      observationsTask = Task(priority: .utility) { [weak self] in
        await self?.runObservations(observations)
      }
    }
  }

  private func endMonitoring() async {
    monitorTask?.cancel()
    flushTask?.cancel()
    observationsTask?.cancel()
    monitorTask = nil
    flushTask = nil
    observationsTask = nil
    let wasSubscribed = observationsWanted
    observationsWanted = false
    status.observationsActive = false
    if let id = subscriptionID {
      subscriptionID = nil
      await session.finishEvents(id: id)
    }
    if wasSubscribed, let observations {
      // Best effort: the subscription also lapses at its lifetime and ends when the link drops.
      Task(priority: .utility) { [weak self] in
        _ = await self?.request("sub.stop", args: ["stream": "observations"], timeout: observations.requestTimeout)
      }
    }
  }

  // MARK: - Observations source

  private func runObservations(_ configuration: ObservationsSourceConfiguration) async {
    guard await deviceAdvertisesObservations(configuration) else {
      logger.info("Device does not offer the observations stream; raw-log capture only")
      return
    }
    while !Task.isCancelled {
      observationsWanted = true
      let args: [String: any Sendable] = ["stream": "observations", "lifetime_s": configuration.lifetimeSeconds]
      guard case let .result(result) = await requestRetryingIncomplete("sub.start", args: args, configuration),
            result.status == "ok", !Task.isCancelled
      else {
        if !Task.isCancelled {
          logger.warning("Observations subscription not granted; raw-log capture only")
          observationsWanted = false
          status.observationsActive = false
        }
        return
      }
      status.observationsActive = true
      try? await Task.sleep(for: configuration.renewInterval)
    }
  }

  /// Reads `hello`, following its capability pages, and reports whether `stream.observations` is listed.
  private func deviceAdvertisesObservations(_ configuration: ObservationsSourceConfiguration) async -> Bool {
    var cursor: Int?
    for _ in 0..<configuration.maxHelloPages {
      var args: [String: any Sendable] = [:]
      if let cursor { args["cursor"] = cursor }
      guard case let .result(result) = await requestRetryingIncomplete("hello", args: args, configuration),
            result.status == "ok", let body = result.body
      else { return false }
      if body.capabilities?.contains(ObservationsSourceConfiguration.capability) == true { return true }
      guard let next = body.next else { return false }
      cursor = next
    }
    return false
  }

  private func requestRetryingIncomplete(
    _ op: String, args: [String: any Sendable], _ configuration: ObservationsSourceConfiguration
  ) async -> MECONRequestOutcome? {
    var attempt = 0
    while true {
      let outcome = await request(op, args: args, timeout: configuration.requestTimeout)
      guard case let .result(result) = outcome, result.status == "invalid", result.error == "incomplete",
            attempt < configuration.incompleteRetries, !Task.isCancelled
      else { return outcome }
      attempt += 1
      try? await Task.sleep(for: .milliseconds(800))
    }
  }

  /// Sends one single-frame interface request and waits for its answer under the session's request serializer,
  /// so a stock Companion's error reply is taken as this request's answer and never reaches another command.
  private func request(_ op: String, args: [String: any Sendable], timeout: TimeInterval) async -> MECONRequestOutcome? {
    let id = "\(requestPrefix)-\(nextRequestNumber)"
    nextRequestNumber += 1
    var envelope: [String: Any] = ["v": 1, "id": id, "op": op]
    if !args.isEmpty { envelope["args"] = args }
    guard let message = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]),
          let frames = MECONInterfaceFrames.frames(for: message, xid: nextXid), frames.count == 1
    else { return nil }
    nextXid &+= 1
    let matcher = MECONResultMatcher(id: id)
    return try? await session.sendAndWait(frames[0], matching: { matcher.match($0) }, timeout: timeout)
  }

  private func handleInterfaceFrame(_ frame: Data) async {
    guard observationsWanted else { return }
    guard let message = reassembler.accept(frame),
          case let .event(event) = MECONEnvelope.decode(message),
          event.stream == "observations", let data = event.data
    else { return }
    if let last = lastObservation, last.epoch == event.epoch, event.seq > last.seq + 1 {
      status.deviceSequenceGapCount += Int(clamping: event.seq - last.seq - 1)
    }
    lastObservation = (event.epoch, event.seq)
    status.deviceDroppedCount += max(0, data.dropped ?? 0)
    let fields = ObservationFields(
      fingerprintHex: data.fp,
      frequencyMHz: data.freqMHz,
      bandwidthKHz: data.bwKHz,
      spreadingFactor: data.sf,
      codingRate: data.cr,
      outcome: data.outcome,
      pathLength: data.pathLen,
      deviceEpoch: event.epoch,
      deviceSequence: event.seq,
      deviceTimestamp: event.ts,
      deviceDropped: data.dropped
    )
    await record(
      raw: data.raw, snr: data.snrDb, rssi: data.rssiDbm, parsed: data.fp != nil,
      payloadType: data.type, routeType: data.routeTypeRawValue, source: .observations, observation: fields
    )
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
    case let .parseFailure(data, _) where MECONInterfaceFrames.isInterfaceFrame(data):
      await handleInterfaceFrame(data)
    default:
      break
    }
  }

  private func record(
    raw: Data, snr: Double?, rssi: Int?, parsed: Bool, payloadType: UInt8?, routeType: UInt8?,
    source: ReceptionSource = .rxLog, observation: ObservationFields? = nil
  ) async {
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
      routeType: routeType,
      source: source,
      observation: observation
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

/// How the capture uses the device's `observations` stream.
public struct ObservationsSourceConfiguration: Sendable {
  static let capability = "stream.observations"

  /// How long to wait for each interface answer (the contract's "about 8 s").
  public var requestTimeout: TimeInterval
  /// The subscription's lifetime on the device, 10 to 600 s.
  public var lifetimeSeconds: Int
  /// How often the subscription is renewed; shorter than its lifetime.
  public var renewInterval: Duration
  /// The most `hello` capability pages read.
  public var maxHelloPages: Int
  /// Resends of a request the device answered `invalid` / `incomplete`.
  public var incompleteRetries: Int

  public init(
    requestTimeout: TimeInterval = 8,
    lifetimeSeconds: Int = 300,
    renewInterval: Duration = .seconds(240),
    maxHelloPages: Int = 4,
    incompleteRetries: Int = 2
  ) {
    self.requestTimeout = requestTimeout
    self.lifetimeSeconds = min(600, max(10, lifetimeSeconds))
    self.renewInterval = renewInterval
    self.maxHelloPages = max(1, maxHelloPages)
    self.incompleteRetries = max(0, incompleteRetries)
  }

  public static let standard = ObservationsSourceConfiguration()
}

enum MECONRequestOutcome: Sendable {
  /// The interface answered with this result envelope.
  case result(MECONResult)
  /// The Companion answered with a native frame (an error, or an OK) instead: it does not speak the interface,
  /// or refused the frame. Under the request serializer no other command can own that reply.
  case nativeReply
}

/// Matches the answer to one interface request among the session's events, reassembling its frames.
final class MECONResultMatcher: Sendable {
  private let id: String
  private let reassembler = Mutex(MECONFrameReassembler())

  init(id: String) {
    self.id = id
  }

  func match(_ event: MeshEvent) -> MECONRequestOutcome? {
    switch event {
    case .error, .ok:
      return .nativeReply
    case let .parseFailure(data, _) where MECONInterfaceFrames.isInterfaceFrame(data):
      guard let message = reassembler.withLock({ $0.accept(data) }),
            case let .result(result) = MECONEnvelope.decode(message)
      else { return nil }
      // An answer with an empty id is the device's answer to a request it could not read.
      return result.id == id || result.id.isEmpty ? .result(result) : nil
    default:
      return nil
    }
  }
}
