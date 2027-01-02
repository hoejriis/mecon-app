import Foundation
import MECONReaderClient

// Device assignment offers (contract `offers`, served only with the capability
// `assignment_offers`): `GET /assignment-offers` and `POST /assignment-offers/{id}/accept`
// and `/decline`.
//
// Accepting assigns the device to the caller at once: read the devices, identities and
// conversations again (`AccountSync.reloadAfterChange()`). A repeat after an ambiguous
// failure (5xx, timeout, unreadable answer) is safe only with the same `Idempotency-Key`.

/// `AssignmentOffer`: an offer to assign one device to the caller's account.
public struct AssignmentOffer: ReaderAPIAnswer, Sendable, Equatable {
  /// Every state but `pending` is final.
  public enum State: String, Sendable { case pending, accepted, declined, withdrawn, expired }

  public struct OfferedDevice: Sendable, Equatable {
    /// The id `GET /devices` lists the device by once it is assigned to the caller.
    public var id: String
    public var role: Device.Role
    public var label: String
  }

  public var id: String
  public var device: OfferedDevice
  /// The offerer's display name; the contract names them by nothing else.
  public var offeredBy: String
  public var createdAt: Timestamp
  public var expiresAt: Timestamp
  public var state: State

  public init(_ answer: Components.Schemas.AssignmentOffer) throws {
    id = answer.id
    device = try OfferedDevice(id: answer.device.id, role: same(answer.device.role), label: answer.device.label)
    offeredBy = answer.offeredBy.displayName
    createdAt = answer.createdAt
    expiresAt = answer.expiresAt
    state = try same(answer.state)
    try check((1...128).contains(id.count) && (1...128).contains(device.id.count), "id outside 1 to 128 characters")
    try check((1...64).contains(offeredBy.count), "display_name outside 1 to 64 characters")
  }
}

/// The closed list of 409 refusals of an answer to an offer (`OfferConflict`).
public enum AssignmentOfferRefusal: String, Sendable, Equatable, CaseIterable {
  case expired = "offer_expired"
  /// Already accepted or declined.
  case answered = "offer_answered"
  /// Withdrawn, or replaced by a newer offer for the device.
  case withdrawn = "offer_withdrawn"
  /// The offerer may no longer assign the device. The offer stays pending: offer a decline only.
  case authorityLost = "offer_authority_lost"
  /// The device is assigned to another account. The offer stays pending.
  case deviceAssigned = "device_assigned"
  /// The `Idempotency-Key` was used for another request.
  case keyReused = "conflict"
}

public extension ReaderAPIError {
  /// For a 409 of the offer routes, which refusal it is; nil for any other error.
  var assignmentOfferRefusal: AssignmentOfferRefusal? {
    guard case let .conflict(body) = self, let code = body?.code else { return nil }
    return AssignmentOfferRefusal(rawValue: code)
  }
}

public extension ReaderAPIClient {
  /// `GET /assignment-offers`: the offers made to the caller that are still pending, newest
  /// first. Not paged.
  func assignmentOffers() async throws -> Page<AssignmentOffer> {
    try await require(.assignmentOffers, "listAssignmentOffers")
    return try await read({ try Page<AssignmentOffer>($0.value1, $0.value2.items) }, { try await $0.listAssignmentOffers().ok.body.json })
  }

  /// `POST /assignment-offers/{id}/accept`: assigns the device to the caller. Answers the
  /// offer, now accepted.
  ///
  /// Nothing is retried. After an ambiguous failure (`isDefiniteSendRefusal` is false) the
  /// only safe follow-up is this call again with the same offer and `idempotencyKey`.
  func acceptAssignmentOffer(id: String, idempotencyKey: String) async throws -> AssignmentOffer {
    try await answerOffer(id, leaves: .accepted, key: idempotencyKey, operation: "acceptAssignmentOffer") {
      try await $0.acceptAssignmentOffer(path: .init(offerId: id), headers: .init(xCSRFToken: $1, idempotencyKey: idempotencyKey)).ok.body.json
    }
  }

  /// `POST /assignment-offers/{id}/decline`: ends the offer and assigns nothing. Answers the
  /// offer, now declined. Idempotency as for `acceptAssignmentOffer`.
  func declineAssignmentOffer(id: String, idempotencyKey: String) async throws -> AssignmentOffer {
    try await answerOffer(id, leaves: .declined, key: idempotencyKey, operation: "declineAssignmentOffer") {
      try await $0.declineAssignmentOffer(path: .init(offerId: id), headers: .init(xCSRFToken: $1, idempotencyKey: idempotencyKey)).ok.body.json
    }
  }

  private func answerOffer(
    _ id: String, leaves state: AssignmentOffer.State, key: String, operation: String,
    _ call: @escaping @Sendable (Client, String) async throws -> Components.Schemas.AssignmentOffer
  ) async throws -> AssignmentOffer {
    try Self.checkOpaqueID(id, "offer_id")
    try Self.checkOpaqueID(key, "Idempotency-Key")
    try await require(.assignmentOffers, operation)
    let offer = try await write(AssignmentOffer.init, call)
    // Anything else is not this request's answer: unreadable, never taken as done.
    guard offer.id == id else { throw ReaderAPIError.decoding("answer is another offer") }
    guard offer.state == state else { throw ReaderAPIError.decoding("offer is \(offer.state.rawValue), not \(state.rawValue)") }
    return offer
  }
}
