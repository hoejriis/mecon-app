@MainActor
final class MainActorTestGate {
  private(set) var arrived = false
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  var isWaiting: Bool {
    !waiters.isEmpty
  }

  func wait() async {
    arrived = true
    guard !isOpen else { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  func open() {
    isOpen = true
    let pending = waiters
    waiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
  }
}
