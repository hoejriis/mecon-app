import Foundation
@testable import MC1Services
import Testing

@Suite("EnvInputs theme token")
struct EnvInputsThemeTokenTests {
  @Test
  func `preferredLanguageCode from locale collapses region and script`() {
    #expect(EnvInputs.preferredLanguageCode(from: Locale(identifier: "en-US")) == "en")
    #expect(EnvInputs.preferredLanguageCode(from: Locale(identifier: "zh-Hans")) == "zh")
    #expect(EnvInputs.preferredLanguageCode(from: Locale(identifier: "de-DE")) == "de")
  }
}
