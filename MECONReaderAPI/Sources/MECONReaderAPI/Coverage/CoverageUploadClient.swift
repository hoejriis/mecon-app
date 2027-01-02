import Foundation
import HTTPTypes
import MECONCoverageClient
import OpenAPIRuntime

// The upload route through the client generated from the coverage ingestion contract: it names the path and the headers, writes the body and
// reads the answer. What is sent when, to which endpoint and what an answer means is `CoverageUploader`'s.

/// What the endpoint answered to one upload.
struct CoverageUploadAnswer {
  var status: Int
  var retryAfterSeconds: Int?
  /// The error body's code, when the answer was not a 200 and its body is the contract's.
  var code: String?
  /// What a 200 said; nil when its body is not the contract's.
  var result: CoverageUploadResult?
}

enum CoverageUploadClient {
  /// One request through `transport`, whose errors come out as they are.
  static func upload(
    _ observations: [CoverageObservation], to endpoint: URL, bearer: String, idempotencyKey: String, transport: any CoverageTransport
  ) async throws -> CoverageUploadAnswer {
    let client = try Client(
      serverURL: Servers.Server1.url(), configuration: Configuration(jsonEncodingOptions: [.sortedKeys]),
      transport: UploadTransport(endpoint: endpoint, bearer: bearer, idempotencyKey: idempotencyKey, transport: transport)
    )
    do {
      let body = try Operations.UploadObservations.Input.Body.json(generated(observations))
      let answer = try await client.uploadObservations(headers: .init(idempotencyKey: idempotencyKey), body: body).ok.body.json
      return try CoverageUploadAnswer(status: 200, result: CoverageUploadResult(answer))
    } catch {
      switch (error as? ClientError)?.underlyingError ?? error {
      case let other as OtherStatus:
        let code = (try? JSONDecoder().decode(CoverageErrorBody.self, from: other.response.body))?.code
        return CoverageUploadAnswer(status: other.response.status, retryAfterSeconds: other.response.retryAfterSeconds, code: code)
      case is DecodingError:
        return CoverageUploadAnswer(status: 200)
      case let other:
        throw other
      }
    }
  }

  /// The body `upload` sends for these observations, byte for byte; the batch is cut to its size.
  static func body(_ observations: [CoverageObservation]) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(generated(observations))
  }

  private static func generated(_ observations: [CoverageObservation]) throws -> Components.Schemas.NativeUploadRequest {
    try .init(observations: observations.map(Components.Schemas.NativeObservation.init))
  }
}

/// An answer other than 200. The generated client never sees one: a refusal counts by its status also when its body is not the contract's, such as
/// a gateway's page, and `Retry-After` with it.
private struct OtherStatus: Error {
  var response: CoverageHTTPResponse
}

/// The uploader's transport as the generated client's, for one request to one endpoint.
private struct UploadTransport: ClientTransport {
  let endpoint: URL
  let bearer: String
  let idempotencyKey: String
  let transport: any CoverageTransport

  func send(_ request: HTTPTypes.HTTPRequest, body: HTTPBody?, baseURL: URL, operationID _: String) async throws
    -> (HTTPTypes.HTTPResponse, HTTPBody?) {
    let bytes = if let body { try await Data(collecting: body, upTo: .max) } else { Data() }
    let response = try await transport.send(CoverageHTTPRequest(
      endpoint: endpoint, path: baseURL.path + (request.path ?? ""), bearer: bearer, idempotencyKey: idempotencyKey, body: bytes
    ))
    guard response.status == 200 else { throw OtherStatus(response: response) }
    return (HTTPTypes.HTTPResponse(status: .ok), HTTPBody(response.body))
  }
}

private extension Components.Schemas.ObservationFields {
  init(_ observation: CoverageObservation) throws {
    try self.init(
      observationId: observation.observationID,
      kind: same(observation.kind),
      capturedAt: observation.capturedAt,
      position: .init(lat: observation.position.lat, lon: observation.position.lon),
      altitude: observation.altitude.map { try .init(meters: $0.meters, reference: same($0.reference), accuracyM: $0.accuracyM) },
      radio: observation.radio.map {
        .init(frequencyMhz: $0.frequencyMHz, bandwidthKhz: $0.bandwidthKHz, spreadingFactor: $0.spreadingFactor, codingRate: $0.codingRate)
      },
      externalAntenna: observation.externalAntenna,
      noiseFloorDbm: observation.noiseFloorDbm,
      txPowerW: observation.txPowerW,
      contactPrefix: observation.contactPrefix,
      zoneCode: observation.zoneCode,
      heard: observation.heard?.map { .init(repeaterId: $0.repeaterID, idBytes: $0.idBytes, snrDb: $0.snrDb) },
      node: observation.node.map {
        try .init(
          repeaterId: $0.repeaterID, idBytes: $0.idBytes, nodeType: $0.nodeType.map(same), publicKey: $0.publicKey,
          localSnrDb: $0.localSnrDb, localRssiDbm: $0.localRssiDbm, remoteSnrDb: $0.remoteSnrDb
        )
      },
      noneHeard: observation.noneHeard,
      held: observation.held.map(same),
      scopes: observation.scopes.map { .init(publicKey: $0.publicKey, names: $0.names) }
    )
  }
}

extension CoverageUploadResult: ReaderAPIAnswer {
  public init(_ answer: Components.Schemas.UploadResult) throws {
    try self.init(
      durable: answer.durable, accepted: answer.accepted, duplicate: answer.duplicate, rejected: answer.rejected, ignored: answer.ignored,
      results: answer.results.map(CoverageItemResult.init)
    )
  }
}

extension CoverageItemResult: ReaderAPIAnswer {
  public init(_ answer: Components.Schemas.ItemResult) throws {
    try self.init(
      index: answer.index, status: same(answer.status), observationID: answer.observationId, reason: answer.reason, retryable: answer.retryable
    )
  }
}

extension CoverageErrorBody: ReaderAPIAnswer {
  public init(_ answer: Components.Schemas._Error) {
    self.init(code: answer.code, message: answer.message, requestID: answer.requestId, retryable: answer.retryable)
  }
}
