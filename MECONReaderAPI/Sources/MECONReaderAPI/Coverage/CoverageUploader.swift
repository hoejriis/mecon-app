import Foundation

// Native upload of coverage observations: bounded batches, partial acknowledgement, retry with backoff,
// endpoint failover, and no request at all without consent or a credential. No URLSession here: the network
// is behind `CoverageTransport`.

/// One request on the native route. The bearer credential is held for the transport only and never printed.
public struct CoverageHTTPRequest: Sendable, CustomStringConvertible {
  public let endpoint: URL
  public let path = CoverageBounds.nativePath
  public let bearer: String
  /// Names the batch for logs; duplicates are decided by `observation_id`, never by this header.
  public let idempotencyKey: String
  public let body: Data
  public var description: String {
    "POST \(endpoint.absoluteString)\(path) (\(body.count) bytes)"
  }
}

public struct CoverageHTTPResponse: Sendable {
  public var status: Int
  public var retryAfterSeconds: Int?
  public var body: Data
  public init(status: Int, retryAfterSeconds: Int? = nil, body: Data = Data()) {
    self.status = status
    self.retryAfterSeconds = retryAfterSeconds
    self.body = body
  }
}

/// Sends one request. Throws when no answer arrived (a lost answer: the outcome is unknown).
public protocol CoverageTransport: Sendable {
  func send(_ request: CoverageHTTPRequest) async throws -> CoverageHTTPResponse
}

/// Scoped credential injection: the native credential of one source on one Deployment.
public protocol CoverageCredentialProvider: Sendable {
  func credential(for endpoint: URL) async -> String?
  /// The upload route refused `credential` with 401 `credential_revoked`: it will never work again. A provider that
  /// keeps credentials deletes it here; the uploader makes no further request with it.
  func credentialWasRevoked(_ credential: String) async
}

public extension CoverageCredentialProvider {
  func credentialWasRevoked(_ credential: String) async {}
}

/// Whether the user's consent to upload is on record. Checked before every request and every queueing.
public protocol CoverageConsentProvider: Sendable {
  func isGranted() async -> Bool
}

public protocol CoverageClock: Sendable {
  /// Unix seconds.
  func now() -> Int
}

public protocol CoverageRandom: Sendable {
  func nextUInt64() -> UInt64
}

public struct SystemCoverageClock: CoverageClock {
  public init() {}
  public func now() -> Int {
    Int(Date().timeIntervalSince1970)
  }
}

public struct SystemCoverageRandom: CoverageRandom {
  public init() {}
  public func nextUInt64() -> UInt64 {
    var g = SystemRandomNumberGenerator()
    return g.next()
  }
}

public enum CoverageObservationID {
  /// `n_` and 128 random bits as 32 lower-case hex digits. Make it when the observation is recorded and keep it.
  public static func make(random: any CoverageRandom) -> String {
    let hi = String(random.nextUInt64(), radix: 16)
    let lo = String(random.nextUInt64(), radix: 16)
    return "n_" + String(repeating: "0", count: 16 - hi.count) + hi + String(repeating: "0", count: 16 - lo.count) + lo
  }
}

public struct CoverageRetryPolicy: Sendable, Equatable {
  public var baseSeconds: Int
  public var maxSeconds: Int
  /// 0...1: the share of the delay that is randomised downwards.
  public var jitter: Double
  public init(baseSeconds: Int = 5, maxSeconds: Int = 900, jitter: Double = 0.5) {
    self.baseSeconds = max(1, baseSeconds)
    self.maxSeconds = max(self.baseSeconds, maxSeconds)
    self.jitter = min(1, max(0, jitter))
  }
}

public struct CoverageUploaderConfiguration: Sendable {
  /// Endpoints of one Deployment, in order of preference. A batch goes to one at a time; failover follows a failure.
  public var endpoints: [URL]
  public var retry: CoverageRetryPolicy
  /// The contact key is sent only for a source that opted in (`contact-opt-in`); otherwise it is removed before queueing.
  public var contactOptIn: Bool
  public init(endpoints: [URL], retry: CoverageRetryPolicy = CoverageRetryPolicy(), contactOptIn: Bool = false) {
    self.endpoints = endpoints
    self.retry = retry
    self.contactOptIn = contactOptIn
  }
}

public enum CoverageRecordResult: Sendable, Equatable {
  case queued
  case alreadyQueued
  case tooLarge
  /// No consent: nothing is stored.
  case notConsented
  case invalid(CoverageRejection)
}

public enum CoverageBlock: Sendable, Equatable {
  case noConsent
  case noCredential
  /// The Backend refused the credential (401, `wrong_credential_kind`); stops until the provider gives another one.
  case credentialRefused(code: String)
  /// The Backend has no consent on record or it was withdrawn there; stops until consent is granted again.
  case consentRefusedByBackend(code: String)
  /// The request itself was refused as malformed; not retried unchanged.
  case requestRefused(code: String)
  case backingOff(until: Int)
  /// The configuration cannot work (an endpoint that is not https): no retry, no backoff. Clears only when the
  /// endpoint configuration changes.
  case configurationFault(CoverageConfigurationFault)
}

/// A fault in how the uploader is configured, not in the network or the Backend. Retrying cannot fix it.
public enum CoverageConfigurationFault: String, Sendable, Equatable {
  /// An endpoint is not https (the transport refused it before any network access).
  case insecureEndpoint = "insecure_endpoint"
}

public enum CoverageFlushResult: Sendable, Equatable {
  /// Nothing queued.
  case idle
  /// No request was made.
  case blocked(CoverageBlock)
  /// The Backend answered durably. `remaining` is what is still queued.
  case delivered(accepted: Int, duplicate: Int, rejected: Int, remaining: Int)
  /// The batch stays queued, unchanged, and is sent again from `retryAt`.
  case retryScheduled(at: Int, status: Int?)
  /// A 413: the batch is split before it is sent again.
  case batchShrunk(to: Int)
}

public actor CoverageUploader {
  private let outbox: CoverageOutbox
  private let transport: any CoverageTransport
  private let credentials: any CoverageCredentialProvider
  private let consent: any CoverageConsentProvider
  private let clock: any CoverageClock
  private let random: any CoverageRandom
  private var config: CoverageUploaderConfiguration

  private var inFlight: Batch?
  private var attempts = 0
  private var nextAttemptAt = 0
  private var endpointIndex = 0
  private var batchLimit = CoverageBounds.maxBatchObservations
  private var withdrawn = false
  private var generation = 0
  private var refusedCredential: String?
  private var refusedCode = ""
  private var consentRefused = false
  private var requestRefused: String?
  /// Set when the transport refuses the configuration itself; cleared only by `updateEndpoints` with other endpoints.
  public private(set) var configurationFault: CoverageConfigurationFault?

  struct Batch {
    var observations: [CoverageObservation]
    var body: Data
    var key: String
  }

  public init(
    outbox: CoverageOutbox, transport: any CoverageTransport, credentials: any CoverageCredentialProvider, consent: any CoverageConsentProvider,
    clock: any CoverageClock, random: any CoverageRandom, configuration: CoverageUploaderConfiguration
  ) {
    self.outbox = outbox
    self.transport = transport
    self.credentials = credentials
    self.consent = consent
    self.clock = clock
    self.random = random
    config = configuration
  }

  // MARK: Recording

  /// Builds an observation with a fresh stable identifier and queues it.
  public func record(_ make: (String) -> CoverageObservation) async throws -> CoverageRecordResult {
    try await record(make(CoverageObservationID.make(random: random)))
  }

  /// Queues an observation made earlier. Without consent nothing is stored.
  public func record(_ observation: CoverageObservation) async throws -> CoverageRecordResult {
    guard !withdrawn, await consent.isGranted(), !withdrawn else { return .notConsented }
    var o = observation
    if !config.contactOptIn { o.contactPrefix = nil }
    if let why = CoverageValidator.validate(o, now: clock.now()) { return .invalid(why) }
    let stored = try await outbox.enqueue(o)
    // Consent may have been withdrawn while this record was being stored: it must not outlive the purge.
    if withdrawn {
      try await outbox.purge()
      return .notConsented
    }
    switch stored {
    case .queued: return .queued
    case .alreadyQueued: return .alreadyQueued
    case .tooLarge: return .tooLarge
    }
  }

  // MARK: Consent

  /// Consent withdrawn: stops every request now, purges the outbox and discards the answer of a request in flight.
  public func withdrawConsent() async throws {
    withdrawn = true
    generation += 1
    inFlight = nil
    attempts = 0
    nextAttemptAt = 0
    try await outbox.purge()
  }

  /// Consent given again (the provider must say so too). Clears a refusal the Backend made on consent.
  public func grantConsent() {
    withdrawn = false
    consentRefused = false
  }

  /// Clears a halt after the user acted on it (a protocol fault); a refused credential clears when a new one arrives.
  /// A configuration fault is not cleared here: only `updateEndpoints` with a changed list clears it.
  public func resume() {
    requestRefused = nil
  }

  /// Replaces the Deployment's endpoints. A changed list clears a configuration fault and starts at the first endpoint;
  /// the same list again changes nothing. A batch in flight stays queued and goes to the new endpoints.
  public func updateEndpoints(_ endpoints: [URL]) {
    guard endpoints != config.endpoints else { return }
    config.endpoints = endpoints
    endpointIndex = 0
    configurationFault = nil
  }

  // MARK: Sending

  /// One attempt: at most one request. Call again when `retryAt` or the backoff has passed.
  public func flush() async throws -> CoverageFlushResult {
    guard !withdrawn, await consent.isGranted(), !withdrawn else { return .blocked(.noConsent) }
    if consentRefused { return .blocked(.consentRefusedByBackend(code: "consent")) }
    if let fault = configurationFault { return .blocked(.configurationFault(fault)) }
    if let code = requestRefused { return .blocked(.requestRefused(code: code)) }
    guard let (endpoint, credential) = await nextEndpointWithCredential() else { return .blocked(.noCredential) }
    if credential == refusedCredential { return .blocked(.credentialRefused(code: refusedCode)) }
    let now = clock.now()
    if now < nextAttemptAt { return .blocked(.backingOff(until: nextAttemptAt)) }
    guard let batch = try await currentBatch() else { return .idle }

    let startedIn = generation
    let request = CoverageHTTPRequest(endpoint: endpoint, bearer: credential, idempotencyKey: batch.key, body: batch.body)
    let response: CoverageHTTPResponse
    do { response = try await transport.send(request) } catch CoverageTransportError.insecureEndpoint {
      guard startedIn == generation else { return .blocked(.noConsent) }
      // Not a lost answer: nothing left the device and no retry can change that. The batch stays queued.
      configurationFault = .insecureEndpoint
      return .blocked(.configurationFault(.insecureEndpoint))
    } catch {
      guard startedIn == generation else { return .blocked(.noConsent) }
      return scheduleRetry(retryAfter: nil, status: nil)
    }
    // Consent was withdrawn while the request was out: the answer is of no use and the outbox is already empty.
    guard startedIn == generation else { return .blocked(.noConsent) }
    return try await handle(response, batch: batch, credential: credential)
  }

  /// The next endpoint in rotation that has a credential; the credential is asked for per endpoint.
  private func nextEndpointWithCredential() async -> (URL, String)? {
    for step in 0..<config.endpoints.count {
      let endpoint = config.endpoints[(endpointIndex + step) % config.endpoints.count]
      if let credential = await credentials.credential(for: endpoint), !credential.isEmpty {
        endpointIndex = (endpointIndex + step) % config.endpoints.count
        return (endpoint, credential)
      }
    }
    return nil
  }

  private func currentBatch() async throws -> Batch? {
    if let inFlight { return inFlight }
    var limit = batchLimit
    while limit >= 1 {
      let head = await outbox.head(limit: limit)
      if head.isEmpty { return nil }
      let body = try Self.encode(CoverageUploadRequest(observations: head))
      if body.count <= CoverageBounds.maxBodyBytes || head.count == 1 {
        let batch = Batch(observations: head, body: body, key: Self.key(for: head))
        inFlight = batch
        return batch
      }
      limit = head.count / 2
    }
    return nil
  }

  static func encode(_ request: CoverageUploadRequest) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(request)
  }

  static func key(for batch: [CoverageObservation]) -> String {
    "\(batch[0].observationID).\(batch.count)"
  }

  private func handle(_ response: CoverageHTTPResponse, batch: Batch, credential: String) async throws -> CoverageFlushResult {
    let code = (try? JSONDecoder().decode(CoverageErrorBody.self, from: response.body))?.code
    switch response.status {
    case 200:
      return try await acknowledge(response, batch: batch)
    case 429, 503:
      return scheduleRetry(retryAfter: response.retryAfterSeconds, status: response.status)
    case 401, 403:
      if response.status == 403, code == "consent_required" || code == "consent_withdrawn" {
        consentRefused = true
        return .blocked(.consentRefusedByBackend(code: code ?? ""))
      }
      // A revoked credential is gone for good: the provider forgets it, and the uploader stops using it.
      if response.status == 401, code == "credential_revoked" { await credentials.credentialWasRevoked(credential) }
      refusedCredential = credential
      refusedCode = code ?? "http_\(response.status)"
      return .blocked(.credentialRefused(code: refusedCode))
    case 413:
      return try await shrink(batch)
    case 400, 404, 405, 406, 410, 415, 422:
      requestRefused = code ?? "http_\(response.status)"
      inFlight = nil
      return .blocked(.requestRefused(code: requestRefused ?? ""))
    default:
      // 502 outcome_unknown, 504 upstream_timeout, other 5xx and anything unforeseen: not known to be stored.
      return scheduleRetry(retryAfter: response.retryAfterSeconds, status: response.status)
    }
  }

  private func acknowledge(_ response: CoverageHTTPResponse, batch: Batch) async throws -> CoverageFlushResult {
    guard let result = try? JSONDecoder().decode(CoverageUploadResult.self, from: response.body), result.durable else {
      // Not a durable answer: the outcome is unknown, so the same batch goes again.
      return scheduleRetry(retryAfter: nil, status: 200)
    }
    let now = clock.now()
    let settled = CoverageAcknowledgement.settle(result, batch: batch.observations, now: now)
    let delivered = settled.delivered
    let dropped = settled.dropped
    let accepted = settled.accepted
    let duplicate = settled.duplicate
    let settledAny = settled.settledItems > 0
    try await outbox.remove(ids: delivered)
    try await outbox.drop(dropped)
    inFlight = nil
    if !settledAny {
      // A durable answer that settled nothing: do not spin on it.
      return scheduleRetry(retryAfter: nil, status: 200)
    }
    attempts = 0
    nextAttemptAt = 0
    refusedCredential = nil
    return await .delivered(accepted: accepted, duplicate: duplicate, rejected: dropped.count, remaining: outbox.count)
  }

  private func shrink(_ batch: Batch) async throws -> CoverageFlushResult {
    inFlight = nil
    if batch.observations.count == 1 {
      // One record alone is too large: it can never be sent.
      let o = batch.observations[0]
      try await outbox.drop([CoverageDroppedRecord(observationID: o.observationID, reason: "payload_too_large", at: clock.now())])
      return await .delivered(accepted: 0, duplicate: 0, rejected: 1, remaining: outbox.count)
    }
    batchLimit = max(1, batch.observations.count / 2)
    return .batchShrunk(to: batchLimit)
  }

  /// The same batch stays in flight; the next endpoint is tried after the wait.
  private func scheduleRetry(retryAfter: Int?, status: Int?) -> CoverageFlushResult {
    attempts += 1
    let policy = config.retry
    let delay: Int
    if let retryAfter, retryAfter >= 1 {
      delay = min(retryAfter, 3600)
    } else {
      let exponent = min(attempts - 1, 30)
      let raw = min(policy.maxSeconds, policy.baseSeconds << exponent)
      let r = Double(random.nextUInt64() >> 11) / Double(1 << 53)
      delay = max(1, Int((Double(raw) * (1 - policy.jitter * r)).rounded(.up)))
    }
    nextAttemptAt = clock.now() + delay
    endpointIndex += 1
    return .retryScheduled(at: nextAttemptAt, status: status)
  }
}

/// Applies a durable answer to the batch it answers, by item index (a rejected item carries no identifier).
public enum CoverageAcknowledgement {
  public struct Settled: Sendable, Equatable {
    /// Accepted or duplicate: committed on the Backend, removed from the outbox.
    public var delivered: Set<String> = []
    /// Rejected for good (or ignored): removed, with the reason.
    public var dropped: [CoverageDroppedRecord] = []
    public var accepted = 0
    public var duplicate = 0
    /// Items of the batch the answer says nothing usable about; they stay queued.
    public var unsettled = 0
    public var settledItems: Int {
      accepted + duplicate + dropped.count
    }
  }

  public static func settle(_ result: CoverageUploadResult, batch: [CoverageObservation], now: Int) -> Settled {
    var out = Settled()
    var seen = Set<Int>()
    for item in result.results where batch.indices.contains(item.index) && !seen.contains(item.index) {
      let id = batch[item.index].observationID
      // A result that names another observation than the one at its index is not trusted.
      if let named = item.observationID, named != id { continue }
      seen.insert(item.index)
      switch item.status {
      case .accepted: out.delivered.insert(id); out.accepted += 1
      case .duplicate: out.delivered.insert(id); out.duplicate += 1
      case .rejected, .ignored: out.dropped.append(CoverageDroppedRecord(observationID: id, reason: item.reason ?? item.status.rawValue, at: now))
      }
    }
    out.unsettled = batch.count - seen.count
    return out
  }
}
