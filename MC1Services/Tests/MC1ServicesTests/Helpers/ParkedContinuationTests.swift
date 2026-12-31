import Testing

@Suite("Parked continuation")
struct ParkedContinuationTests {
  private struct Refused: Error {}

  /// With the polled variable this replaced, this many rounds crashed the process (Issue #214).
  @Test
  func `parking and resuming many times neither leaks nor crashes`() async {
    for _ in 0..<100_000 {
      let parked = await ParkedContinuation.park()
      parked.continuation?.resume()
    }
  }

  @Test
  func `the outcome is how it was resumed`() async {
    let returned = await ParkedContinuation.park()
    #expect(!returned.isResumed)
    returned.continuation?.resume()
    #expect(await returned.waitUntilResumed())
    #expect(throws: Never.self) { try returned.outcome?.get() }

    let refused = await ParkedContinuation.park()
    refused.continuation?.resume(throwing: Refused())
    #expect(await refused.waitUntilResumed())
    #expect(throws: Refused.self) { try refused.outcome?.get() }
  }

  @Test
  func `waiting for one that nobody resumes ends`() async {
    let parked = await ParkedContinuation.park()
    #expect(await !parked.waitUntilResumed(within: .milliseconds(50)))
    parked.continuation?.resume()
    #expect(await parked.waitUntilResumed())
  }
}
