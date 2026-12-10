import Foundation
@testable import MC1
import MECONReaderAPI
import Testing

@Suite("MECON Backend sign-in code")
@MainActor
struct MeconBackendSignInCodeTests {
  @Test func `a typed code is normalised to the Backend's form`() {
    #expect(MeconBackendModel.normalizedCode("abcd-2345") == "ABCD2345")
    #expect(MeconBackendModel.normalizedCode(" AB CD 23 45 ") == "ABCD2345")
    #expect(MeconBackendModel.normalizedCode("ZZZZ9999") == "ZZZZ9999")
  }

  @Test(arguments: ["", "ABCD234", "ABCD23456", "ABCD234O", "ABCD2340", "ABCD2341", "ABCD234I", "ABCD234L", "ABCD234!"])
  func `a code of the wrong form is refused before anything is sent`(_ text: String) {
    #expect(MeconBackendModel.normalizedCode(text) == nil)
  }

  private func body(_ json: String) throws -> APIErrorBody {
    try JSONDecoder().decode(APIErrorBody.self, from: Data(json.utf8))
  }

  @Test func `a wrong code says how many attempts are left; the last one leaves it to the state`() throws {
    let two = try body(#"{"code":"code_rejected","message":"wrong code","request_id":"req_1","retryable":false,"attempts_left":2}"#)
    #expect(MeconBackendModel.confirmErrorText(.invalidRequest(two)) == L10n.Settings.MeconBackend.Code.attemptsLeft(2))
    let none = try body(#"{"code":"code_rejected","message":"wrong code","request_id":"req_1","retryable":false,"attempts_left":0}"#)
    #expect(MeconBackendModel.confirmErrorText(.invalidRequest(none)) == nil)
  }

  @Test func `not approved, throttled and ended answers read as such`() throws {
    let notApproved = try body(#"{"code":"not_approved","message":"m","request_id":"req_1","retryable":false}"#)
    #expect(MeconBackendModel.confirmErrorText(.conflict(notApproved)) == L10n.Settings.MeconBackend.Code.notApproved)
    #expect(MeconBackendModel.confirmErrorText(.rateLimited(retryAfter: 4.2, nil)) == L10n.Settings.MeconBackend.Code.throttled(5))
    #expect(MeconBackendModel.confirmErrorText(.rateLimited(retryAfter: nil, nil)) == L10n.Settings.MeconBackend.Code.throttledPlain)
    #expect(MeconBackendModel.confirmErrorText(.notFound(nil)) == nil)
  }
}
