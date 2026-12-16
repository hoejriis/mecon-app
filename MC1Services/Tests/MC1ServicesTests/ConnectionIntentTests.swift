import Foundation
@testable import MC1Services
import Testing

@Suite("ConnectionIntent Persistence Tests")
struct ConnectionIntentPersistenceTests {
  private let defaults: UserDefaults

  init() {
    defaults = UserDefaults(suiteName: "test.\(UUID().uuidString)")!
  }

  @Test
  func `userDisconnected persists and restores`() {
    ConnectionIntent.userDisconnected.persist(to: defaults)
    let restored = ConnectionIntent.restored(from: defaults)
    #expect(restored == .userDisconnected)
  }

  @Test
  func `none clears persisted userDisconnected`() {
    ConnectionIntent.userDisconnected.persist(to: defaults)
    #expect(ConnectionIntent.restored(from: defaults) == .userDisconnected)

    ConnectionIntent.none.persist(to: defaults)
    #expect(ConnectionIntent.restored(from: defaults) == .none)
  }

  @Test
  func `wantsConnection clears persisted userDisconnected`() {
    ConnectionIntent.userDisconnected.persist(to: defaults)
    #expect(ConnectionIntent.restored(from: defaults) == .userDisconnected)

    ConnectionIntent.wantsConnection().persist(to: defaults)
    #expect(ConnectionIntent.restored(from: defaults) == .none)
  }

  @Test
  func `restored returns .none when nothing persisted`() {
    #expect(ConnectionIntent.restored(from: defaults) == .none)
  }
}
