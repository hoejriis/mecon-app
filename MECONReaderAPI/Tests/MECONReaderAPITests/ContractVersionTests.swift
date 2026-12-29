import Foundation
import MECONReaderAPI
import Testing

struct ContractVersionTests {
  @Test func `the version constant is the vendored contract's`() throws {
    let text = try String(contentsOf: Contract.directory.appendingPathComponent("reader-api-v1/openapi.yaml"), encoding: .utf8)
    let line = try #require(text.split(separator: "\n").first { $0.hasPrefix("  version:") })
    #expect(line.dropFirst("  version:".count).trimmingCharacters(in: .whitespaces) == ReaderContract.version)
  }
}
