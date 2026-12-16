@testable import MC1
import SwiftUI
import Testing
import UIKit

@Suite("Theme structure")
struct ThemeStructureTests {
  @Test
  func `MeshContinuum imposes its accent on chrome`() {
    #expect(Theme.meshContinuum.chromeTint == Theme.meshContinuum.accentColor)
  }

  @Test
  func `MeshContinuum defines both canvas and card tiers`() throws {
    let surfaces = try #require(Theme.meshContinuum.surfaces)
    #expect(surfaces.card != nil)
  }

  @Test
  func `MeshContinuum defines a usable identity gamut`() {
    let gamut = Theme.meshContinuum.identityGamut
    #expect(!gamut.hueAnchors.isEmpty)
    #expect(gamut.hueAnchors.allSatisfy { (0..<360).contains($0) })
    #expect(gamut.saturation.lowerBound >= 0 && gamut.saturation.upperBound <= 1)
    #expect(gamut.saturation.lowerBound < gamut.saturation.upperBound)
  }

  @Test
  func `MeshContinuum derives category colors from its gamut`() {
    #expect(Theme.meshContinuum.categoryAvatarOverride == nil)
  }

  @Test
  func `MeshContinuum's outgoingTextColor resolves differently in light vs dark`() {
    let light = UITraitCollection(userInterfaceStyle: .light)
    let dark = UITraitCollection(userInterfaceStyle: .dark)
    let lightResolved = UIColor(Theme.meshContinuum.outgoingTextColor).resolvedColor(with: light)
    let darkResolved = UIColor(Theme.meshContinuum.outgoingTextColor).resolvedColor(with: dark)
    #expect(lightResolved != darkResolved)
  }

  @Test
  func `MeshContinuum does not force a color scheme`() {
    #expect(Theme.meshContinuum.preferredColorScheme == nil)
  }
}
