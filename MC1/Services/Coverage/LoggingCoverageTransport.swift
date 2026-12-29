import Foundation
import MECONReaderAPI

/// Logs each coverage upload: its start and batch size, then the answer. Every batch goes through the
/// transport, including those the controller's own retry timer sends. The bearer and body are not logged.
struct LoggingCoverageTransport: CoverageTransport {
  let inner: any CoverageTransport

  func send(_ request: CoverageHTTPRequest) async throws -> CoverageHTTPResponse {
    let size = (try? JSONDecoder().decode(CoverageUploadRequest.self, from: request.body))?.observations.count
    let batch = size.map(String.init) ?? "unreadable"
    MeconLog.coverage.info("coverage upload started host=\(MeconLog.id(request.endpoint.host)) batch=\(batch) "
      + "bytes=\(request.body.count)")
    let started = ContinuousClock.now
    do {
      let response = try await inner.send(request)
      let body = try? JSONDecoder().decode(CoverageErrorBody.self, from: response.body)
      var line = "coverage upload answered status=\(response.status) batch=\(batch) "
        + "duration_ms=\(MeconLog.milliseconds(since: started))"
      if response.status == 200 {
        MeconLog.coverage.info(line)
      } else {
        line += " code=\(MeconLog.id(body?.code)) request_id=\(MeconLog.id(body?.requestID))"
        MeconLog.coverage.warning(line)
      }
      return response
    } catch {
      MeconLog.coverage.warning("coverage upload got no answer batch=\(batch) "
        + "duration_ms=\(MeconLog.milliseconds(since: started)) \(MeconLog.describe(error))")
      throw error
    }
  }

  /// A flush result with the Backend's codes kept only when shaped like identifiers.
  static func describe(_ result: CoverageFlushResult) -> String {
    switch result {
    case .idle: "idle"
    case let .delivered(accepted, duplicate, rejected, remaining):
      "delivered accepted=\(accepted) duplicate=\(duplicate) rejected=\(rejected) remaining=\(remaining)"
    case let .retryScheduled(_, status): "retry scheduled status=\(status.map(String.init) ?? "none")"
    case let .batchShrunk(size): "batch shrunk to=\(size)"
    case let .blocked(block):
      switch block {
      case .noConsent: "blocked no consent"
      case .noCredential: "blocked no credential"
      case let .credentialRefused(code): "blocked credential refused code=\(MeconLog.id(code))"
      case let .consentRefusedByBackend(code): "blocked consent refused code=\(MeconLog.id(code))"
      case let .requestRefused(code): "blocked request refused code=\(MeconLog.id(code))"
      case .backingOff: "blocked backing off"
      case let .configurationFault(fault): "blocked configuration \(fault.rawValue)"
      }
    }
  }
}
