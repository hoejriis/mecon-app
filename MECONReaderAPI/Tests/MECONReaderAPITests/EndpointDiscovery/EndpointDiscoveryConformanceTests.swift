import Foundation
@testable import MECONReaderAPI
import Testing

/// One case of one case file of the contract.
struct DiscoveryCaseRef: Sendable, CustomTestStringConvertible {
  var file: String
  var id: String
  var testDescription: String {
    "\(file) \(id)"
  }
}

enum DiscoveryCases {
  static let refs: [DiscoveryCaseRef] = DiscoveryContract.caseFiles.flatMap { file -> [DiscoveryCaseRef] in
    guard let doc = try? DiscoveryFixtures.caseFile(file) else { return [DiscoveryCaseRef(file: file, id: "unreadable")] }
    return (doc["cases"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }.map { DiscoveryCaseRef(file: file, id: $0) }
  }

  static func caseValue(_ ref: DiscoveryCaseRef) throws -> JSONValue {
    let doc = try DiscoveryFixtures.caseFile(ref.file)
    return try unwrap((doc["cases"]?.arrayValue ?? []).first { $0["id"]?.stringValue == ref.id })
  }
}

/// Replays every case of mecon-backend's endpoint-discovery v1 contract against the production client.
@Suite(.timeLimit(.minutes(2))) struct EndpointDiscoveryConformanceTests {
  @Test(arguments: DiscoveryCases.refs) func `case replays`(_ ref: DiscoveryCaseRef) async throws {
    let spec = try DiscoveryFixtures.world()
    let c = try DiscoveryCases.caseValue(ref)
    let errors = await DiscoveryCaseRunner.replay(c, spec: spec)
    for e in errors {
      Issue.record(Comment(rawValue: e))
    }
    expectTrue(errors.isEmpty, "\(ref.id) did not replay")
  }

  @Test func `there are 104 distinct cases in the 9 files`() {
    expectEqual(DiscoveryCases.refs.count, 104)
    expectEqual(Set(DiscoveryCases.refs.map(\.id)).count, 104)
  }

  @Test func `every case ends on an assertion and cites a rule`() throws {
    for ref in DiscoveryCases.refs {
      let c = try DiscoveryCases.caseValue(ref)
      expectNotNil(c["steps"]?.arrayValue?.last?["expect"], "\(ref.id) ends on an assertion")
      expectFalse((c["rules"]?.arrayValue ?? []).isEmpty, "\(ref.id) cites a rule")
    }
  }

  @Test func `a case that expects the wrong thing is reported`() async throws {
    var c = try DiscoveryCases.caseValue(DiscoveryCaseRef(file: "catalogue", id: "cat-01"))
    guard case var .object(o) = c, case var .array(steps)? = o["steps"], case var .object(first) = steps[0] else { return failTest("shape") }
    first["expect"] = .object(["accepted": .bool(true), "version": .int(7)])
    steps[0] = .object(first)
    o["steps"] = .array(steps)
    c = .object(o)
    let errors = try await DiscoveryCaseRunner.replay(c, spec: DiscoveryFixtures.world())
    expectEqual(errors.count, 1)
    expectTrue(errors.first?.contains("expected") == true)
  }

  @Test func `a case with an unknown step is refused`() async throws {
    let c = JSONValue.object([
      "id": .string("x-01"), "setup": .object(["client": .string("native")]),
      "steps": .array([.object(["do": .string("teleport"), "expect": .object(["a": .int(1)])])])
    ])
    let errors = try await DiscoveryCaseRunner.replay(c, spec: DiscoveryFixtures.world())
    expectTrue(errors.first?.contains("unknown step") == true)
  }
}
