import MECONReaderClient

/// What `POST /leases` came to. Errors other than these two refusals throw `ReaderAPIError`.
/// In every case but `issued` offline sending is not permitted; a lease already held stays
/// usable only until its own expiry.
public enum LeaseIssueOutcome: Sendable, Equatable {
  /// A signed lease. Verify it with `LeaseVerifier` before trusting anything in it.
  case issued(LeaseIssued)
  /// 503 `lease_signing_unavailable`: the Backend issues leases but cannot sign now. Not
  /// retryable: asking again soon does not help.
  case signingUnavailable(APIErrorBody?)
  /// 404: this Backend does not offer leases.
  case notOffered(APIErrorBody?)
}

/// What `GET /leases/keys` came to.
public enum LeaseKeysOutcome: Sendable, Equatable {
  case keys(LeaseKeyList)
  /// 404: this Backend does not offer leases.
  case notOffered(APIErrorBody?)
}

public extension ReaderAPIClient {
  /// `POST /leases` (M3 draft): issues or renews the caller's offline lease. The request has
  /// no body (the Backend decides every field) and carries `X-CSRF-Token` and `Origin` like
  /// every write, with the one retry on 403 `csrf_failed`.
  func createLease() async throws -> LeaseIssueOutcome {
    do {
      return try await .issued(write(LeaseIssued.init) { try await $0.createLease(headers: .init(xCSRFToken: $1)).ok.body.json })
    } catch let ReaderAPIError.notFound(body) {
      return .notOffered(body)
    } catch let ReaderAPIError.server(status, body) where status == 503 && body?.code == "lease_signing_unavailable" {
      return .signingUnavailable(body)
    }
  }

  /// `GET /leases/keys` (M3 draft): the public keys that verify leases. Keep the list and
  /// replace it on every successful read, so a revoked key (dropped from the list) stops
  /// verifying.
  func leaseKeys() async throws -> LeaseKeysOutcome {
    do {
      return try await .keys(read(LeaseKeyList.init) { try await $0.listLeaseKeys().ok.body.json })
    } catch let ReaderAPIError.notFound(body) {
      return .notOffered(body)
    }
  }
}
