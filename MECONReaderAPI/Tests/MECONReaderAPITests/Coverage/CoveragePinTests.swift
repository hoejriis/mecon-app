import Foundation
import Testing

enum CoverageContract {
  static let pin = Contract.directory.appendingPathComponent("PIN-coverage-ingestion.md")
  static let v1 = Contract.directory.appendingPathComponent("coverage-ingestion-v1")
  static let fixtures = v1.appendingPathComponent("fixtures")
  static let commit = "c17227f7a757723b0d42021a2e758f05f8fbb3df"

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
  private func pinText() throws -> String {
    try String(contentsOf: CoverageContract.pin, encoding: .utf8)
  }

  private func checksums() throws -> [String: String] {
    var result = [String: String]()
    for line in try pinText().split(separator: "\n") {
      let parts = line.components(separatedBy: "  ")
      if parts.count == 2, parts[0].count == 64, parts[0].allSatisfy({ "0123456789abcdef".contains($0) }) { result[parts[1]] = parts[0] }
    }
    return result
  }

  @Test func `every vendored coverage file matches its pinned checksum`() throws {
    let pinned = try checksums()
    expectEqual(pinned.count, 22)
    for (path, expected) in pinned {
      let data = try Data(contentsOf: Contract.directory.appendingPathComponent(path))
      expectEqual(SHA256.hex(data), expected, "\(path) differs from PIN-coverage-ingestion.md")
    }
  }

  @Test func `no vendored coverage file is missing from the pin`() throws {
    let pinned = try Set(checksums().keys)
    var onDisk = Set<String>()
    let enumerator = FileManager.default.enumerator(at: CoverageContract.v1, includingPropertiesForKeys: [.isRegularFileKey])
    while let url = enumerator?.nextObject() as? URL {
      guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
      onDisk.insert("coverage-ingestion-v1/" + url.path.replacingOccurrences(of: CoverageContract.v1.path + "/", with: ""))
    }
    expectEqual(onDisk, pinned)
  }

  @Test func `pin names the commit, the source and the contract version`() throws {
    let pin = try pinText()
    expectTrue(pin.contains(CoverageContract.commit))
    expectTrue(pin.contains("https://git.deimos.dk/hoejriis/mecon-backend"))
    let spec = try String(contentsOf: CoverageContract.v1.appendingPathComponent("openapi.yaml"), encoding: .utf8)
    let version = try unwrap(spec.split(separator: "\n").first { $0.hasPrefix("  version: ") })
      .replacingOccurrences(of: "  version: ", with: "")
    expectTrue(pin.contains("`\(version)`"), "the pin must state info.version \(version)")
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
