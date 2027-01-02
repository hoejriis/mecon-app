import Foundation
@testable import MC1
import Testing

@Suite("The app's license page")
@MainActor
struct MeconLicenseViewTests {
  @Test
  func `the page shows every word of the license file`() throws {
    let file = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent() // Settings
      .deletingLastPathComponent() // Views
      .deletingLastPathComponent() // MC1Tests
      .deletingLastPathComponent()
      .appendingPathComponent("LICENSE")
    let license = try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isWhitespace)
    let paragraphs = MeconLicenseView.paragraphs()
    #expect(paragraphs.first == "GNU GENERAL PUBLIC LICENSE Version 3, 29 June 2007")
    #expect(paragraphs.flatMap { $0.split(separator: " ") } == license)
  }

  @Test
  func `a bundle without the license gives no text`() {
    #expect(MeconLicenseView.paragraphs(in: Bundle(for: BundleToken.self)).isEmpty)
  }

  private final class BundleToken {}
}
