import Foundation
@testable import MECONReaderAPI
import Testing

/// Device assignment offers: what is asked, what is withheld, and what an answer proves.
@Suite(.timeLimit(.minutes(1))) struct AssignmentOfferTests {
  private static let offerID = "aoff_synthetic_1"

  private func backend(_ state: String = "available", _ answer: @escaping @Sendable (HTTPRequest) throws -> HTTPResponse) -> MockTransport {
    MockTransport { request in
      guard request.url.path.hasSuffix("/session") else { return try answer(request) }
      return jsonResponse(sessionData(extra: ["assignment_offers": state]))
    }
  }

  /// The contract's offer, in another state or with members changed.
  private static func offer(_ state: String = "pending", _ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
    let page = try Contract.fixtureObject("assignment-offers")
    var offer = try unwrap((page["items"] as? [[String: Any]])?.first)
    offer["state"] = state
    change(&offer)
    return jsonData(offer)
  }

  @Test func `the contract's list decodes`() async throws {
    let client = makeClient(backend { _ in try jsonResponse(Contract.fixture("assignment-offers")) })
    let page = try await client.assignmentOffers()
    let offer = try unwrap(page.items.first)
    expectEqual(page.items.count, 1)
    expectNil(page.nextCursor)
    expectEqual(offer.id, Self.offerID)
    expectEqual(offer.device, .init(id: "dev_synthetic_1", role: .companion, label: "North companion (synthetic)"))
    expectEqual(offer.offeredBy, "Olga (synthetic)")
    expectEqual(offer.expiresAt.date, Timestamp.parse("2030-01-08T00:00:00Z"))
    expectEqual(offer.state, .pending)
  }

  @Test(arguments: ["accept", "decline"]) func `an answer posts to the offer with CSRF and the key, and no body`(answer: String) async throws {
    let body = try Self.offer(answer == "accept" ? "accepted" : "declined")
    let transport = backend { _ in jsonResponse(body) }
    let client = makeClient(transport)
    let offer = answer == "accept"
      ? try await client.acceptAssignmentOffer(id: Self.offerID, idempotencyKey: "idem_synthetic_1")
      : try await client.declineAssignmentOffer(id: Self.offerID, idempotencyKey: "idem_synthetic_1")
    expectEqual(offer.state, answer == "accept" ? .accepted : .declined)
    let post = try unwrap(transport.requests.last)
    expectEqual(post.method, .post)
    expectEqual(post.url.path, "/api/reader/v1/assignment-offers/\(Self.offerID)/\(answer)")
    expectEqual(post.header("Idempotency-Key"), "idem_synthetic_1")
    expectEqual(post.header("X-CSRF-Token"), "csrf_synthetic_0123456789abcdef")
    expectEqual(post.header("Origin"), "https://reader.example.invalid")
    expectNil(post.body)
  }

  @Test(arguments: ["unavailable", "forbidden"]) func `without the capability nothing is asked`(state: String) async throws {
    let transport = backend(state) { _ in HTTPResponse(status: 500) }
    let client = makeClient(transport)
    let calls: [() async throws -> Void] = [
      { _ = try await client.assignmentOffers() },
      { _ = try await client.acceptAssignmentOffer(id: Self.offerID, idempotencyKey: "k") },
      { _ = try await client.declineAssignmentOffer(id: Self.offerID, idempotencyKey: "k") }
    ]
    for call in calls {
      do { try await call(); failTest("no error") } catch ReaderAPIError.unsupportedOperation {}
    }
    expectTrue(transport.requests.allSatisfy { $0.url.path.hasSuffix("/session") })
  }

  @Test func `an id or key outside 1 to 128 characters is refused before a request`() async throws {
    let transport = backend { _ in HTTPResponse(status: 500) }
    let client = makeClient(transport)
    for (id, key) in [("", "k"), (String(repeating: "a", count: 129), "k"), ("a", ""), ("a", String(repeating: "k", count: 129))] {
      do { _ = try await client.acceptAssignmentOffer(id: id, idempotencyKey: key); failTest("no error") } catch ReaderAPIError.invalidArgument {}
    }
    expectTrue(transport.requests.isEmpty)
  }

  @Test(arguments: AssignmentOfferRefusal.allCases) func `each refusal is definite, named and not repeated`(refusal: AssignmentOfferRefusal) async throws {
    let transport = backend { _ in jsonResponse(409, errorBody(refusal.rawValue)) }
    do {
      _ = try await makeClient(transport).acceptAssignmentOffer(id: Self.offerID, idempotencyKey: "k"); failTest("no error")
    } catch let error as ReaderAPIError {
      expectEqual(error.assignmentOfferRefusal, refusal)
      expectTrue(error.isDefiniteSendRefusal)
    }
    expectEqual(transport.requests.count { $0.method == .post }, 1)
  }

  @Test func `only a 409 of the contract's list is an offer refusal`() {
    let error = { (code: String) in try? JSONDecoder().decode(APIErrorBody.self, from: errorBody(code)) }
    expectNil(ReaderAPIError.conflict(error("revision_conflict")).assignmentOfferRefusal)
    expectNil(ReaderAPIError.notFound(error("offer_expired")).assignmentOfferRefusal)
    expectNil(ReaderAPIError.conflict(nil).assignmentOfferRefusal)
  }

  @Test func `a lost answer is ambiguous and is not repeated by the client`() async throws {
    let transport = backend { _ in HTTPResponse(status: 503) }
    do {
      _ = try await makeClient(transport).acceptAssignmentOffer(id: Self.offerID, idempotencyKey: "k"); failTest("no error")
    } catch let error as ReaderAPIError { expectFalse(error.isDefiniteSendRefusal) }
    expectEqual(transport.requests.count { $0.method == .post }, 1)
  }

  @Test func `an answer that is another offer or another state is not taken as done`() async throws {
    let answers = try [Self.offer("pending"), Self.offer("declined"), Self.offer("accepted") { $0["id"] = "aoff_other" }]
    for body in answers {
      do {
        _ = try await makeClient(backend { _ in jsonResponse(body) }).acceptAssignmentOffer(id: Self.offerID, idempotencyKey: "k"); failTest("no error")
      } catch let error as ReaderAPIError {
        guard case .decoding = error else { failTest("\(error)"); continue }
        expectFalse(error.isDefiniteSendRefusal)
      }
    }
  }

  @Test func `what the contract does not allow is refused`() throws {
    let wrong = try [
      Self.offer { $0["id"] = "" },
      Self.offer { $0["offered_by"] = ["display_name": ""] },
      Self.offer { $0["offered_by"] = ["display_name": String(repeating: "x", count: 65)] },
      Self.offer { $0["device"] = ["id": "", "role": "companion", "label": "x"] },
      Self.offer { $0["device"] = ["id": "d", "role": "toaster", "label": "x"] },
      Self.offer("revoked")
    ]
    for body in wrong {
      expectNil(try? JSONDecoder().decode(AssignmentOffer.self, from: body))
    }
  }
}
