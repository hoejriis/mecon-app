import Foundation

final class FringeDisconnectionRecorder: @unchecked Sendable {
  struct Event {
    let deviceID: UUID
    let error: Error?
  }

  private(set) var events: [Event] = []
  private let lock = NSLock()

  func append(deviceID: UUID, error: Error?) {
    lock.lock()
    events.append(Event(deviceID: deviceID, error: error))
    lock.unlock()
  }
}
