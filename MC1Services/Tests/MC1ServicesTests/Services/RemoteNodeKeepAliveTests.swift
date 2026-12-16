import Foundation
@testable import MC1Services
import MeshCore
import Testing

@Suite("RemoteNodeService keep-alive retry logic")
struct RemoteNodeKeepAliveTests {
  private struct PersistenceError: Error {}

  enum PolicyCase: CaseIterable, Sendable {
    case singleTimeout
    case secondTimeout
    case sessionNotFound
    case contactNotFound
    case deviceError
    case notConnected
    case floodRouted
    case cancellationError
    case remoteNodeCancelled
    case unknownError
  }

  @Test(arguments: PolicyCase.allCases)
  func `evaluate classifies keep-alive errors and updates consecutive failures`(policyCase: PolicyCase) {
    let error: Error
    var failures: Int
    let expectedFailures: Int
    let expectedAction: KeepAliveRetryPolicy.Action

    switch policyCase {
    case .singleTimeout:
      error = RemoteNodeError.sessionError(.timeout)
      failures = 0
      expectedFailures = 1
      expectedAction = .retryNextInterval
    case .secondTimeout:
      error = RemoteNodeError.sessionError(.timeout)
      failures = 1
      expectedFailures = 2
      expectedAction = .disconnect
    case .sessionNotFound:
      error = RemoteNodeError.sessionNotFound
      failures = 0
      expectedFailures = 0
      expectedAction = .disconnectNow
    case .contactNotFound:
      error = RemoteNodeError.contactNotFound
      failures = 0
      expectedFailures = 0
      expectedAction = .disconnectNow
    case .deviceError:
      error = RemoteNodeError.sessionError(.deviceError(code: 7))
      failures = 0
      expectedFailures = 1
      expectedAction = .retryNextInterval
    case .notConnected:
      error = RemoteNodeError.sessionError(.notConnected)
      failures = 0
      expectedFailures = 1
      expectedAction = .retryNextInterval
    case .floodRouted:
      error = RemoteNodeError.floodRouted
      failures = 0
      expectedFailures = 0
      expectedAction = .skip
    case .cancellationError:
      error = CancellationError()
      failures = 0
      expectedFailures = 0
      expectedAction = .stop
    case .remoteNodeCancelled:
      error = RemoteNodeError.cancelled
      failures = 0
      expectedFailures = 0
      expectedAction = .stop
    case .unknownError:
      error = PersistenceError()
      failures = 0
      expectedFailures = 0
      expectedAction = .disconnectNow
    }

    let action = KeepAliveRetryPolicy.evaluate(error: error, consecutiveFailures: &failures)
    #expect(failures == expectedFailures)
    #expect(action == expectedAction)
  }

  @Test
  func `success resets failure counter`() {
    var failures = 1
    KeepAliveRetryPolicy.recordSuccess(consecutiveFailures: &failures)
    #expect(failures == 0)
  }
}
