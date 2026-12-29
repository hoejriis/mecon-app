import Foundation
import Testing

/// The one pin of the three vendored contracts, `Contract/PIN.md`, written by `scripts/contracts.py`.
enum ContractPin {
  static let directories = ["coverage-ingestion-v1", "endpoint-discovery-v1", "reader-api-v1"]

  static func text() throws -> String {
    try String(contentsOf: Contract.directory.appendingPathComponent("PIN.md"), encoding: .utf8)
  }

  /// The pinned sha256 of every vendored file, by its path under `Contract/`.
  static func checksums() throws -> [String: String] {
    var result = [String: String]()
    for line in try text().split(separator: "\n") {
      let parts = line.components(separatedBy: "  ")
      if parts.count == 2, parts[0].count == 64, parts[0].allSatisfy({ "0123456789abcdef".contains($0) }) {
        result[parts[1]] = parts[0]
      }
    }
    return result
  }

  /// The value in backticks of the one line that starts with `prefix`.
  static func value(_ prefix: String) throws -> String {
    let lines = try text().split(separator: "\n").filter { $0.hasPrefix(prefix) }
    expectEqual(lines.count, 1, "PIN.md has one line \(prefix)")
    let parts = try unwrap(lines.first).split(separator: "`")
    return try String(unwrap(parts.dropFirst().first))
  }

  /// The version PIN.md's table gives for a contract directory.
  static func version(_ directory: String) throws -> String {
    let row = try unwrap(text().split(separator: "\n").first { $0.hasPrefix("| `\(directory)/` |") })
    let cell = try unwrap(row.split(separator: "|").last { $0.contains("`") })
    return cell.trimmingCharacters(in: CharacterSet(charactersIn: " `"))
  }
}

@Suite(.timeLimit(.minutes(1))) struct ContractPinTests {
  @Test func `SHA 256 implementation against known vectors`() {
    expectEqual(SHA256.hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    expectEqual(SHA256.hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
  }

  @Test func `every vendored file matches its pinned checksum`() throws {
    let pinned = try ContractPin.checksums()
    for directory in ContractPin.directories {
      expectGreater(pinned.keys.filter { $0.hasPrefix(directory + "/") }.count, 20)
    }
    for (path, expected) in pinned {
      let data = try Data(contentsOf: Contract.directory.appendingPathComponent(path))
      expectEqual(SHA256.hex(data), expected, "\(path) differs from PIN.md")
    }
  }

  @Test func `no vendored file is missing from the pin`() throws {
    let pinned = try Set(ContractPin.checksums().keys)
    var onDisk = Set<String>()
    for directory in ContractPin.directories {
      let root = Contract.directory.appendingPathComponent(directory)
      let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
      while let url = enumerator?.nextObject() as? URL {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
        onDisk.insert(directory + "/" + url.path.replacingOccurrences(of: root.path + "/", with: ""))
      }
    }
    expectEqual(onDisk, pinned)
  }

  @Test func `the pin names one release tag, its commit and the source`() throws {
    let tag = try ContractPin.value("- Release tag: ")
    let numbers = tag.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
    expectTrue(tag.hasPrefix("v") && numbers.count == 3 && numbers.allSatisfy { Int($0) != nil }, "\(tag) is no release tag")
    let commit = try ContractPin.value("- Commit: ")
    expectTrue(commit.count == 40 && commit.allSatisfy { "0123456789abcdef".contains($0) }, "\(commit) is no commit")
    try expectTrue(ContractPin.text().contains("https://github.com/hoejriis/mecon-backend"))
  }

  @Test func `the pinned Reader API version is the vendored document's own`() throws {
    let spec = try String(contentsOf: Contract.v1.appendingPathComponent("openapi.yaml"), encoding: .utf8)
    let version = try unwrap(spec.split(separator: "\n").first { $0.hasPrefix("  version: ") }).dropFirst("  version: ".count)
    expectTrue(version.hasPrefix("1.0.0-draft."))
    try expectEqual(ContractPin.version("reader-api-v1"), String(version))
  }
}
