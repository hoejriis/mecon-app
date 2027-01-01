import Foundation
@testable import MECONReaderAPI
import Testing

/// One credential for every endpoint, and the record of those the uploader says are revoked.
private final class ForgettingCredentials: CoverageCredentialProvider {
  let revoked = Lock([String]())

  func credential(for _: URL) async -> String? {
    "tok"
  }

  func credentialWasRevoked(_ credential: String) async {
    revoked.with { $0.append(credential) }
  }
}

/// The upload through the generated client: what goes out is what the app's own types say, and every answer is read as before.
@Suite(.timeLimit(.minutes(1))) struct CoverageUploadClientTests {
  /// One observation of every kind, with every member of the contract somewhere.
  private let everything = [
    CoverageObservation(
      observationID: obsID(1), kind: .tx, capturedAt: 1_768_770_000, position: .init(lat: 55.5, lon: -12.25),
      altitude: .init(meters: -3, reference: .ellipsoid, accuracyM: 4),
      radio: .init(frequencyMHz: 869.525, bandwidthKHz: 62.5, spreadingFactor: 8, codingRate: 5),
      externalAntenna: true, noiseFloorDbm: -110, txPowerW: 0.16, contactPrefix: "0A1B2C3D", zoneCode: "CPH",
      heard: [.init(repeaterID: "A1", idBytes: 1, snrDb: -7.25), .init(repeaterID: "B2C3", idBytes: 2)]
    ),
    CoverageObservation(
      observationID: obsID(2), kind: .disc, capturedAt: 1_768_770_001, position: .init(lat: 1, lon: 2),
      altitude: .init(meters: 10, reference: .msl), externalAntenna: false,
      node: .init(repeaterID: "A1", idBytes: 1, nodeType: .ROOM, publicKey: String(repeating: "A1", count: 32), localSnrDb: 3.5,
                  localRssiDbm: -90, remoteSnrDb: -2)
    ),
    CoverageObservation(observationID: obsID(3), kind: .disc, capturedAt: 1_768_770_002, position: .init(lat: 1, lon: 2), noneHeard: true),
    CoverageObservation(
      observationID: obsID(4), kind: .trace, capturedAt: 1_768_770_003, position: .init(lat: 1, lon: 2),
      node: .init(repeaterID: "A1", idBytes: 1, nodeType: .REPEATER)
    ),
    CoverageObservation(observationID: obsID(5), kind: .defer_, capturedAt: 1_768_770_004, position: .init(lat: 1, lon: 2), held: .disc),
    CoverageObservation(
      observationID: obsID(6), kind: .scopes, capturedAt: 1_768_770_005, position: .init(lat: 1, lon: 2),
      scopes: .init(publicKey: String(repeating: "0F", count: 32), names: ["*", "a/b \"ø\""])
    ),
    rx(7)
  ]

  private func upload(_ observations: [CoverageObservation], _ transport: ScriptedTransport) async throws -> CoverageUploadAnswer {
    try await CoverageUploadClient.upload(observations, to: endpointA, bearer: "tok", idempotencyKey: "n_1.7", transport: transport)
  }

  @Test func `the request has the contract's path and every member of the observations, in the bytes of before`() async throws {
    #expect(Set(everything.map(\.kind)) == Set(CoverageKind.allCases))
    let transport = ScriptedTransport(script: [CoverageHTTPResponse(status: 500)])
    _ = try await upload(everything, transport)
    let sent = try #require(transport.all.first)
    #expect(transport.all.count == 1)
    #expect(sent.endpoint == endpointA)
    #expect(sent.path == "/api/coverage/v1/observations")
    #expect(sent.bearer == "tok")
    #expect(sent.idempotencyKey == "n_1.7")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    #expect(try sent.body == encoder.encode(CoverageUploadRequest(observations: everything)))
    #expect(try sent.body == CoverageUploadClient.body(everything))
  }

  @Test(arguments: [201, 204, 302, 400, 404, 413, 429, 500, 503]) func `another status is kept with its Retry-After when its body is no error body`(
    status: Int
  ) async throws {
    let answer = try await upload([rx(1)], ScriptedTransport(script: [
      CoverageHTTPResponse(status: status, retryAfterSeconds: 17, body: Data("<html>".utf8))
    ]))
    #expect(answer.status == status)
    #expect(answer.retryAfterSeconds == 17)
    #expect(answer.code == nil)
    #expect(answer.result == nil)
  }

  @Test func `a code, a reason and a member this contract does not have are read`() async throws {
    let refused = try await upload([rx(1)], ScriptedTransport(script: [errorResponse(403, "a_newer_code")]))
    #expect(refused.status == 403)
    #expect(refused.code == "a_newer_code")
    let body = """
    {"durable":true,"accepted":0,"duplicate":0,"rejected":1,"ignored":0,"newer":1,
     "results":[{"index":0,"status":"rejected","reason":"a_newer_reason","retryable":false,"newer":[1]}]}
    """
    let answered = try await upload([rx(1)], ScriptedTransport(script: [CoverageHTTPResponse(status: 200, body: Data(body.utf8))]))
    #expect(answered.result?.results == [
      CoverageItemResult(index: 0, status: .rejected, observationID: nil, reason: "a_newer_reason", retryable: false)
    ])
  }

  /// Main's behaviour: the code alone decides, whatever else the body lacks.
  @Test func `a refusal with nothing but its code still revokes the credential and stops on consent`() async throws {
    let body = { (code: String) in Data(#"{"code":"\#(code)"}"#.utf8) }
    let credentials = ForgettingCredentials()
    let (uploader, transport) = try await uploader(credentials, CoverageHTTPResponse(status: 401, body: body("credential_revoked")))
    #expect(try await uploader.flush() == .blocked(.credentialRefused(code: "credential_revoked")))
    #expect(credentials.revoked.with { $0 } == ["tok"])
    #expect(try await uploader.flush() == .blocked(.credentialRefused(code: "credential_revoked")))
    #expect(transport.all.count == 1)

    for code in ["consent_required", "consent_withdrawn"] {
      let (uploader, _) = try await self.uploader(ForgettingCredentials(), CoverageHTTPResponse(status: 403, body: body(code)))
      #expect(try await uploader.flush() == .blocked(.consentRefusedByBackend(code: code)))
    }
  }

  private func uploader(_ credentials: ForgettingCredentials, _ answer: CoverageHTTPResponse) async throws -> (CoverageUploader, ScriptedTransport) {
    let transport = ScriptedTransport(script: [answer])
    let uploader = try await CoverageUploader(
      outbox: CoverageOutbox(storage: MemoryStorage(), sealer: TestSealer()), transport: transport, credentials: credentials,
      consent: FakeConsent(), clock: FakeClock(), random: FakeRandom(), configuration: CoverageUploaderConfiguration(endpoints: [endpointA])
    )
    #expect(try await uploader.record(rx(1)) == .queued)
    return (uploader, transport)
  }

  @Test(arguments: [
    "", "not json", "{}",
    #"{"durable":true,"accepted":1,"duplicate":0,"rejected":0,"ignored":0,"results":[{"index":0,"status":"a_newer_status"}]}"#
  ]) func `a 200 that is not the contract's has no result`(body: String) async throws {
    let answer = try await upload([rx(1)], ScriptedTransport(script: [CoverageHTTPResponse(status: 200, body: Data(body.utf8))]))
    #expect(answer.status == 200)
    #expect(answer.result == nil)
  }

  @Test func `the transport's error comes out as it is`() async throws {
    await #expect(throws: CoverageTransportError.insecureEndpoint) {
      _ = try await upload([rx(1)], ScriptedTransport { _, _ in throw CoverageTransportError.insecureEndpoint })
    }
  }
}
