actor TestAsyncGate {
  private(set) var arrived = false
  private(set) var finished = false
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  var isWaiting: Bool {
    !waiters.isEmpty
  }

  func wait() async {
    arrived = true
    if !isOpen {
      await withCheckedContinuation { waiters.append($0) }
    }
    finished = true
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
