import Foundation
@testable import MC1Services
import MeshCore
import MeshCoreTestSupport
import Testing

/// Which correlations of a received direct message carry the contract packet hash. The hash
/// joins the radio copy to a Backend copy, so it is kept only when the RX entry is surely
/// this message's packet; a looser match still gives the path, never the hash.
@Suite("RX log lookup: contract hash only on a sure correlation")
@MainActor
struct RxLogLookupReaderHashTests {
  private let senderKey = Data([0xAB, 0x01, 0x02, 0x03, 0x04, 0x05])
  private let timestamp: UInt32 = 1_704_000_900

  private func store(radioID: UUID) async throws -> PersistenceStore {
    let container = try PersistenceStore.createContainer(inMemory: true)
    let store = PersistenceStore(modelContainer: container)
    try await store.saveDevice(DeviceDTO.testDevice(id: radioID, radioID: radioID, nodeName: "TestNode"))
    return store
  }

  /// A direct text packet whose source hash (payload byte 1) is `sourceByte`.
  private func directEntry(radioID: UUID, sourceByte: UInt8, senderTimestamp: UInt32?, pathLength: UInt8) -> RxLogEntryDTO {
    let parsed = ParsedRxLogData(
      snr: 4,
      rssi: -90,
      rawPayload: Data([0x09, 0x00]),
      routeType: .flood,
      payloadType: .textMessage,
      payloadVersion: 0,
      payloadTypeBits: 2,
      transportCode: nil,
      pathLength: pathLength,
      pathNodes: Array(repeating: 0x11, count: Int(pathLength)),
      packetPayload: Data([0x77, sourceByte, 0xC0, 0xFF, 0xEE])
    )
    return RxLogEntryDTO(radioID: radioID, from: parsed, decryptStatus: .success, senderTimestamp: senderTimestamp)
  }

  private func lookup(_ store: PersistenceStore, radioID: UUID) async throws -> SyncCoordinator.RxLogLookupResult {
    let session = MeshCoreSession(transport: SimulatorMockTransport())
    let container = ServiceContainer(session: session, dataStore: store, radioID: radioID)
    return await SyncCoordinator().lookupRxLogEntry(
      dependencies: container.syncDependencies.with(dataStore: store, messagePollingService: MockMessagePollingService()),
      radioID: radioID,
      channelIndex: nil,
      senderTimestamp: timestamp,
      senderPublicKeyPrefix: senderKey,
      defaultPathLength: 0xFF,
      channelDeduplicationKey: nil
    )
  }

  @Test
  func `a direct message matched by timestamp from the same sender carries the contract hash`() async throws {
    let radioID = UUID()
    let store = try await store(radioID: radioID)
    let entry = directEntry(radioID: radioID, sourceByte: 0xAB, senderTimestamp: timestamp, pathLength: 2)
    try await store.saveRxLogEntry(entry)

    let result = try await lookup(store, radioID: radioID)
    #expect(result.pathLength == 2)
    #expect(result.readerPacketHash == entry.readerPacketHash)
    #expect(result.readerPacketHash?.count == 16)
  }

  @Test
  func `a timestamp match from another sender gives the path but no contract hash`() async throws {
    let radioID = UUID()
    let store = try await store(radioID: radioID)
    try await store.saveRxLogEntry(directEntry(radioID: radioID, sourceByte: 0xCD, senderTimestamp: timestamp, pathLength: 2))

    let result = try await lookup(store, radioID: radioID)
    #expect(result.pathLength == 2)
    #expect(result.readerPacketHash == nil)
  }

  @Test
  func `the sender prefix fallback gives the path but no contract hash`() async throws {
    let radioID = UUID()
    let store = try await store(radioID: radioID)
    // No sender timestamp on the entry, so only the prefix fallback can find it.
    try await store.saveRxLogEntry(directEntry(radioID: radioID, sourceByte: 0xAB, senderTimestamp: nil, pathLength: 3))

    let result = try await lookup(store, radioID: radioID)
    #expect(result.pathLength == 3)
    #expect(result.packetHash != nil)
    #expect(result.readerPacketHash == nil)
  }
}
