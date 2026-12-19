import Foundation
import Testing

enum DiscoveryContract {
  static let pin = Contract.directory.appendingPathComponent("PIN-endpoint-discovery.md")
  static let v1 = Contract.directory.appendingPathComponent("endpoint-discovery-v1")
  static let cases = v1.appendingPathComponent("cases")
  static let fixtures = v1.appendingPathComponent("fixtures")
  static let caseFiles = ["catalogue", "trust", "sessions", "selection", "switching", "reconcile", "commands", "negative", "invitation"]
}

@Suite(.timeLimit(.minutes(1))) struct EndpointDiscoveryPinTests {
  private func pinText() throws -> String {
    try String(contentsOf: DiscoveryContract.pin, encoding: .utf8)
  }

  private func checksums() throws -> [String: String] {
    var result = [String: String]()
    for line in try pinText().split(separator: "\n") {
      let parts = line.components(separatedBy: "  ")
      if parts.count == 2, parts[0].count == 64, parts[0].allSatisfy({ "0123456789abcdef".contains($0) }) { result[parts[1]] = parts[0] }
    }
    return result
  }

  @Test func `every vendored file matches its pinned checksum`() throws {
    let pinned = try checksums()
    expectEqual(pinned.count, 22)
    for (path, expected) in pinned {
      let data = try Data(contentsOf: Contract.directory.appendingPathComponent(path))
      expectEqual(SHA256.hex(data), expected, "\(path) differs from PIN-endpoint-discovery.md")
    }
  }

  @Test func `no vendored file is missing from the pin`() throws {
    let pinned = try Set(checksums().keys)
    var onDisk = Set<String>()
    let enumerator = FileManager.default.enumerator(at: DiscoveryContract.v1, includingPropertiesForKeys: [.isRegularFileKey])
    while let url = enumerator?.nextObject() as? URL {
      guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
      onDisk.insert("endpoint-discovery-v1/" + url.path.replacingOccurrences(of: DiscoveryContract.v1.path + "/", with: ""))
    }
    expectEqual(onDisk, pinned)
  }

  @Test func `pin names the commit, the source and the contract version`() throws {
    let pin = try pinText()
    expectTrue(pin.contains("931f5af8c4af442e32bbe81a222bc109f246c350"))
    expectTrue(pin.contains("https://git.deimos.dk/hoejriis/mecon-backend"))
    let profile = try String(contentsOf: DiscoveryContract.v1.appendingPathComponent("profile.json"), encoding: .utf8)
    let line = try unwrap(profile.split(separator: "\n").first { $0.contains("\"version\"") })
    let version = try unwrap(line.split(separator: "\"").dropFirst(3).first).description
    expectTrue(pin.contains("`\(version)`"), "the pin must state the profile version \(version)")
  }

  @Test func `the nine case files hold 104 cases`() throws {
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
    expectEqual(total, 104)
    expectEqual(ids.count, 104)
  }
}
