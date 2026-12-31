import Foundation
@testable import MC1
import Testing

@Suite("MECON strings beside the upstream tables")
struct MeconStringsTests {
  private static let locales = ["de", "en", "es", "fr", "it", "ko", "nl", "pl", "pt", "ru", "uk", "zh-Hans"]

  private static func bundle(_ locale: String) throws -> Bundle {
    let path = try #require(Bundle.main.path(forResource: locale, ofType: "lproj"), "no \(locale).lproj in the app")
    return try #require(Bundle(path: path))
  }

  @Test(arguments: locales)
  func `an upstream string MECON words differently reads as MECON's`(locale: String) throws {
    let bundle = try Self.bundle(locale)
    let key = "deviceSelection.setupFooter"
    let upstream = bundle.localizedString(forKey: key, value: nil, table: "Settings")
    let shown = MeconStrings.localizedString(forKey: key, value: nil, table: "Settings", in: bundle)
    #expect(upstream.contains("MeshCore One"))
    #expect(shown.contains("MeshContinuum"))
    #expect(!shown.contains("MeshCore One"))
  }

  @Test
  func `every other string reads from its own table`() throws {
    let bundle = try Self.bundle("de")
    let upstream = bundle.localizedString(forKey: "bleStatus.disconnect", value: nil, table: "Settings")
    #expect(MeconStrings.localizedString(forKey: "bleStatus.disconnect", value: nil, table: "Settings", in: bundle) == upstream)
    #expect(MeconStrings.localizedString(forKey: "no.such.key", value: "fallback", table: "Settings", in: bundle) == "fallback")
  }

  @Test
  func `L10n reads through the overrides and the MECON tables`() {
    #expect(L10n.Onboarding.Welcome.title == "MeshContinuum")
    #expect(L10n.MeconBackend.title == "MECON Backend")
  }
}
