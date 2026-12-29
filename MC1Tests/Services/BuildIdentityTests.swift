@testable import MC1
import Testing

@Suite("Build identity line")
struct BuildIdentityTests {
  private func line(commit: String?, host: String?) -> String {
    BuildIdentity(version: "0.1.9", build: "42", commit: commit, contract: "1.0.0-draft.28", host: host).line
  }

  @Test
  func `with a SHA and a Backend`() {
    #expect(line(commit: "0123abcd", host: "mecon.cloud") == "0.1.9 (42, 0123abcd) · contract 1.0.0-draft.28 · mecon.cloud")
  }

  @Test
  func `without a Backend`() {
    #expect(line(commit: "0123abcd", host: nil) == "0.1.9 (42, 0123abcd) · contract 1.0.0-draft.28 · no Backend")
  }

  @Test(arguments: [nil, "", "$(MECON_COMMIT)", "abc"])
  func `without a SHA it reads dev`(commit: String?) {
    #expect(line(commit: commit, host: "mecon.cloud") == "0.1.9 (42, dev) · contract 1.0.0-draft.28 · mecon.cloud")
  }

  @Test
  func `a configured Backend is named with its state`() {
    #expect(BuildIdentity.backend(host: "mecon.cloud", state: .signedOut, isOffline: false) == "mecon.cloud (signed out)")
    #expect(BuildIdentity.backend(host: "mecon.cloud", state: .signedOut, isOffline: true) == "mecon.cloud (offline)")
    #expect(BuildIdentity.backend(host: nil, state: .noEndpoint, isOffline: false) == nil)
  }

  @Test
  func `a long SHA is cut to eight characters`() {
    #expect(line(commit: "0123456789abcdef", host: nil).contains("(42, 01234567)"))
  }
}
