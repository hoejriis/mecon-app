import Foundation
import Testing

enum DiscoveryContract {
  static let v1 = Contract.directory.appendingPathComponent("endpoint-discovery-v1")
  static let cases = v1.appendingPathComponent("cases")
  static let fixtures = v1.appendingPathComponent("fixtures")
  static let caseFiles = ["catalogue", "trust", "sessions", "selection", "switching", "reconcile", "commands", "negative", "invitation"]
}

@Suite(.timeLimit(.minutes(1))) struct EndpointDiscoveryPinTests {
  @Test func `the pinned version is the vendored profile's own`() throws {
    let profile = try String(contentsOf: DiscoveryContract.v1.appendingPathComponent("profile.json"), encoding: .utf8)
    let line = try unwrap(profile.split(separator: "\n").first { $0.contains("\"version\"") })
    let version = try String(unwrap(line.split(separator: "\"").dropFirst(3).first))
    try expectEqual(ContractPin.version("endpoint-discovery-v1"), version)
  }

  @Test func `the nine case files hold 109 cases`() throws {
    var total = 0
    var ids = Set<String>()
    for name in DiscoveryContract.caseFiles {
      let data = try Data(contentsOf: DiscoveryContract.cases.appendingPathComponent("\(name).json"))
      let root = try unwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let cases = try unwrap(root["cases"] as? [[String: Any]])
      for c in cases {
        try ids.insert(unwrap(c["id"] as? String))
      }
      total += cases.count
    }
    expectEqual(total, 109)
    expectEqual(ids.count, 109)
  }
}
