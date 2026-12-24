import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct ContractPinTests {
  private func pinText() throws -> String {
    try String(contentsOf: Contract.directory.appendingPathComponent("PIN.md"), encoding: .utf8)
  }

  private func checksums() throws -> [String: String] {
    var result = [String: String]()
    for line in try pinText().split(separator: "\n") {
      let parts = line.components(separatedBy: "  ")
      if parts.count == 2, parts[0].count == 64, parts[0].allSatisfy({ "0123456789abcdef".contains($0) }) {
        result[parts[1]] = parts[0]
      }
    }
    return result
  }

  @Test func `SHA 256 implementation against known vectors`() {
    expectEqual(SHA256.hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    expectEqual(SHA256.hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
  }

  @Test func `the pinned contract version is the vendored document's own`() throws {
    let pinned = try pinText().split(separator: "\n").first { $0.contains("Contract version (`info.version`)") }
    let openapi = try String(contentsOf: Contract.v1.appendingPathComponent("openapi.yaml"), encoding: .utf8)
    let version = openapi.split(separator: "\n").first { $0.hasPrefix("  version: ") }?.dropFirst("  version: ".count)
    let served = try #require(version.map(String.init))
    #expect(served.hasPrefix("1.0.0-draft."))
    #expect(pinned?.contains("`\(served)`") == true, "PIN.md names \(pinned ?? "no version"), openapi.yaml \(served)")
  }

  @Test func `every vendored file matches its pinned checksum`() throws {
    let pinned = try checksums()
    expectGreater(pinned.count, 30)
    for (path, expected) in pinned {
      let data = try Data(contentsOf: Contract.directory.appendingPathComponent(path))
      expectEqual(SHA256.hex(data), expected, "\(path) differs from PIN.md")
    }
  }

  @Test func `no vendored file is missing from the pin`() throws {
    let pinned = try Set(checksums().keys)
    var onDisk = Set<String>()
    let enumerator = FileManager.default.enumerator(at: Contract.v1, includingPropertiesForKeys: [.isRegularFileKey])
    while let url = enumerator?.nextObject() as? URL {
      guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
      onDisk.insert("reader-api-v1/" + url.path.replacingOccurrences(of: Contract.v1.path + "/", with: ""))
    }
    expectEqual(onDisk, pinned)
  }

  @Test func `pin names commit and the contract version of the spec`() throws {
    let pin = try pinText()
    expectTrue(pin.contains("7f791fa0ea48cb4abcdff85b6588c22f1f559b9b"))
    expectTrue(pin.contains("https://git.deimos.dk/hoejriis/mecon-backend"))
    let spec = try String(contentsOf: Contract.v1.appendingPathComponent("openapi.yaml"), encoding: .utf8)
    let version = try unwrap(spec.split(separator: "\n").first { $0.hasPrefix("  version: ") })
      .replacingOccurrences(of: "  version: ", with: "")
    expectTrue(pin.contains("`\(version)`"), "PIN.md must state info.version \(version)")
  }
}
