import Foundation
@testable import MECONReaderAPI
import Testing

/// Enrolment against an invitation that may name the Deployment's genesis key (`cat-genesis`): a given id needs the key, a derived id
/// does not, and a key that is named is always the one that must match.
@Suite(.timeLimit(.minutes(1))) struct CatalogueCheckerGenesisTests {
  private let world: FakeDiscoveryWorld
  private let checker = CatalogueChecker(verifier: FakeCrypto())

  init() throws {
    world = try FakeDiscoveryWorld(spec: DiscoveryFixtures.world())
  }

  private func refusal(_ catalogue: String, deployment: String, genesis: String?) throws -> CatalogueRefusal? {
    let doc = try unwrap(world.catalogues[catalogue])
    return checker.refusal(
      doc, trust: .invitation(deploymentId: world.deploymentID(deployment), genesisKey: genesis.map { world.genesisKey($0) }), now: 0
    )
  }

  @Test func `a given id with the matching genesis key is accepted`() throws {
    try expectNil(refusal("cat-given-id", deployment: "D3", genesis: "D3"))
  }

  @Test func `a given id with another genesis key is refused`() throws {
    try expectEqual(refusal("cat-given-id", deployment: "D3", genesis: "D1"), .genesisMismatch)
    try expectEqual(refusal("cat-given-id", deployment: "D3", genesis: "D2"), .genesisMismatch)
  }

  @Test func `a given id without a genesis key is refused`() throws {
    try expectEqual(refusal("cat-given-id", deployment: "D3", genesis: nil), .genesisMismatch)
  }

  @Test func `a derived id without a genesis key is still accepted`() throws {
    try expectNil(refusal("cat-v1", deployment: "D1", genesis: nil))
  }

  @Test func `a derived id with the matching genesis key is accepted`() throws {
    try expectNil(refusal("cat-v1", deployment: "D1", genesis: "D1"))
  }

  @Test func `a derived id with another genesis key is refused`() throws {
    try expectEqual(refusal("cat-v1", deployment: "D1", genesis: "D2"), .genesisMismatch)
  }

  @Test func `a named genesis key does not excuse another Deployment id`() throws {
    try expectEqual(refusal("cat-v1", deployment: "D3", genesis: "D1"), .deploymentMismatch)
  }

  /// A matching genesis key replaces only the derivation check: the chain and the signature are still checked.
  @Test func `a given id with the matching genesis key still needs a valid chain and signature`() throws {
    let doc = try unwrap(world.catalogues["cat-given-id"])
    let trust = CatalogueTrust.invitation(deploymentId: world.deploymentID("D3"), genesisKey: world.genesisKey("D3"))
    guard case let .object(original) = doc.json, let sig = original["signature"]?.stringValue else { return failTest("no signature") }
    var o = original
    o["signature"] = .string((sig.first == "A" ? "B" : "A") + sig.dropFirst())
    try expectEqual(checker.refusal(EndpointCatalogue(json: .object(o)), trust: trust, now: 0), .badSignature)
    o = original
    o["root_key"] = .string(world.genesisKey("D1"))
    try expectEqual(checker.refusal(EndpointCatalogue(json: .object(o)), trust: trust, now: 0), .badChain)
  }

  @Test func `a pinned catalogue is not judged by a genesis key`() throws {
    let doc = try unwrap(world.catalogues["cat-given-id"])
    let pin = PinnedRoot(deploymentId: doc.deploymentId, rootKey: doc.rootKey, version: 1, digests: [:])
    expectNil(checker.refusal(doc, trust: .pinned(pin), now: 0))
  }
}
