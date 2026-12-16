import Foundation
@testable import MeshCore
import Testing

@Suite("PathDiscovery Parsing")
struct PathDiscoveryParsingTests {
  struct PathCase: Sendable {
    let payload: Data
    let expectedPubkeyHex: String
    let expectedOutPathLength: UInt8
    let expectedOutPath: Data
    let expectedOutHopCount: Int?
    let expectedInPathLength: UInt8
    let expectedInPath: Data
    let expectedInHopCount: Int?
  }

  private static let validCases: [PathCase] = [
    PathCase(
      payload: Data([0x00, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x02, 0x11, 0x22, 0x03, 0x33, 0x44, 0x55]),
      expectedPubkeyHex: "aabbccddeeff",
      expectedOutPathLength: 0x02,
      expectedOutPath: Data([0x11, 0x22]),
      expectedOutHopCount: 2,
      expectedInPathLength: 0x03,
      expectedInPath: Data([0x33, 0x44, 0x55]),
      expectedInHopCount: 3
    ),
    PathCase(
      payload: Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x00, 0x00]),
      expectedPubkeyHex: "112233445566",
      expectedOutPathLength: 0x00,
      expectedOutPath: Data(),
      expectedOutHopCount: 0,
      expectedInPathLength: 0x00,
      expectedInPath: Data(),
      expectedInHopCount: 0
    ),
    PathCase(
      payload: Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x42, 0xA1, 0xB2, 0xC3, 0xD4, 0x00, 0x00]),
      expectedPubkeyHex: "112233445566",
      expectedOutPathLength: 0x42,
      expectedOutPath: Data([0xA1, 0xB2, 0xC3, 0xD4]),
      expectedOutHopCount: 2,
      expectedInPathLength: 0x00,
      expectedInPath: Data(),
      expectedInHopCount: 0
    ),
    PathCase(
      payload: Data([0x00, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0x83, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x00]),
      expectedPubkeyHex: "778899aabbcc",
      expectedOutPathLength: 0x83,
      expectedOutPath: Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09]),
      expectedOutHopCount: 3,
      expectedInPathLength: 0x00,
      expectedInPath: Data(),
      expectedInHopCount: 0
    ),
    PathCase(
      payload: Data([0x00, 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01, 0x02, 0xA0, 0xA1, 0x81, 0xB0, 0xB1, 0xB2]),
      expectedPubkeyHex: "deadbeef0001",
      expectedOutPathLength: 0x02,
      expectedOutPath: Data([0xA0, 0xA1]),
      expectedOutHopCount: 2,
      expectedInPathLength: 0x81,
      expectedInPath: Data([0xB0, 0xB1, 0xB2]),
      expectedInHopCount: 1
    ),
    PathCase(
      payload: Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0xC0, 0x00]),
      expectedPubkeyHex: "112233445566",
      expectedOutPathLength: 0xC0,
      expectedOutPath: Data(),
      expectedOutHopCount: nil,
      expectedInPathLength: 0x00,
      expectedInPath: Data(),
      expectedInHopCount: 0
    ),
  ]

  @Test(arguments: validCases)
  func `pathDiscoveryResponse parses valid and reserved path modes`(testCase: PathCase) {
    let event = Parsers.PathDiscoveryResponse.parse(testCase.payload)

    guard case let .pathResponse(pathInfo) = event else {
      Issue.record("Expected pathResponse, got \(event)")
      return
    }

    #expect(pathInfo.publicKeyPrefix.hexString == testCase.expectedPubkeyHex)
    #expect(pathInfo.outPathLength == testCase.expectedOutPathLength)
    #expect(pathInfo.outPath == testCase.expectedOutPath)
    #expect(pathInfo.outHopCount == testCase.expectedOutHopCount)
    #expect(pathInfo.inPathLength == testCase.expectedInPathLength)
    #expect(pathInfo.inPath == testCase.expectedInPath)
    #expect(pathInfo.inHopCount == testCase.expectedInHopCount)
  }

  @Test
  func `pathDiscoveryResponse rejects short payload`() {
    let shortPayload = Data([0x00, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE])

    let event = Parsers.PathDiscoveryResponse.parse(shortPayload)

    guard case .parseFailure = event else {
      Issue.record("Expected parseFailure for short payload")
      return
    }
  }

  @Test(arguments: [
    (Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66]), Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66] + Array(repeating: 0xAB, count: 26)), true),
    (Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66]), Data(repeating: 0xCD, count: 32), false),
    (Data(), Data(repeating: 0xCD, count: 32), false),
  ])
  func `matches checks non-empty public key prefix`(prefix: Data, key: Data, expected: Bool) {
    let info = PathInfo(
      publicKeyPrefix: prefix,
      outPathLength: 0,
      outPath: Data(),
      inPathLength: 0,
      inPath: Data()
    )
    #expect(info.matches(publicKey: key) == expected)
  }
}
