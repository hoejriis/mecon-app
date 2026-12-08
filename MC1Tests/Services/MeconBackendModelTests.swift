import Foundation
@testable import MC1
import Testing

@Suite("MECON Backend endpoint store")
struct MeconBackendEndpointStoreTests {
  private func store() throws -> (UserDefaultsEndpointStore, UserDefaults) {
    let name = "MeconBackendEndpointStoreTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    return (UserDefaultsEndpointStore(defaults: defaults), defaults)
  }

  @Test
  func `an endpoint round-trips and clearing removes it`() throws {
    let (store, defaults) = try store()
    let url = try #require(URL(string: "https://reader.example.invalid/api/reader/v1"))
    #expect(try store.load() == nil)
    try store.save(url)
    #expect(try store.load() == url)
    try store.save(nil)
    #expect(try store.load() == nil)
    #expect(defaults.object(forKey: UserDefaultsEndpointStore.key) == nil)
  }

  @Test
  func `the session cookie is never kept in user defaults`() throws {
    let (store, defaults) = try store()
    try store.save(#require(URL(string: "https://reader.example.invalid/api/reader/v1")))
    let values = defaults.dictionaryRepresentation().values.compactMap { $0 as? String }
    #expect(values.allSatisfy { !$0.contains("mecon_session") })
  }
}
