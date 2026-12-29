import Foundation
import Testing

enum CoverageContract {
  static let v1 = Contract.directory.appendingPathComponent("coverage-ingestion-v1")
  static let fixtures = v1.appendingPathComponent("fixtures")

  static func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: fixtures.appendingPathComponent("\(name).json"))
  }

  static func rules() throws -> [(id: String, text: String)] {
    let root = try unwrap(JSONSerialization.jsonObject(with: Data(contentsOf: v1.appendingPathComponent("rules.json"))) as? [String: Any])
    let rules = try unwrap(root["rules"] as? [[String: Any]])
    return try rules.map { try (unwrap($0["id"] as? String), unwrap($0["text"] as? String)) }
  }
}

@Suite(.timeLimit(.minutes(1))) struct CoveragePinTests {
  @Test func `the pinned version is the vendored document's own`() throws {
    let spec = try String(contentsOf: CoverageContract.v1.appendingPathComponent("openapi.yaml"), encoding: .utf8)
    let version = try unwrap(spec.split(separator: "\n").first { $0.hasPrefix("  version: ") }).dropFirst("  version: ".count)
    try expectEqual(ContractPin.version("coverage-ingestion-v1"), String(version))
  }

  @Test func `the contract has 39 rules and 41 cases`() throws {
    let rules = try CoverageContract.rules()
    expectEqual(rules.count, Set(rules.map(\.id)).count)
    expectEqual(rules.count, 39)
    var cases = 0
    for name in ["ingestion", "adapter", "federation"] {
      let root = try unwrap(JSONSerialization.jsonObject(with: Data(contentsOf: CoverageContract.v1.appendingPathComponent("cases/\(name).json"))) as? [String: Any])
      cases += try unwrap(root["cases"] as? [Any]).count
    }
    expectEqual(cases, 41)
  }
}
