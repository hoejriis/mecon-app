import MC1Services
import SwiftUI

/// The cosmetic theme (the app ships only `Theme.meshContinuum`): accent + chat colors + optional surfaces + optional forced color scheme.
/// Built-in themes are static factory values (below), not subtypes.
struct Theme: Identifiable, Equatable {
  let id: String
  let accentColor: Color
  let outgoingTextColor: Color
  let hashtagColor: Color
  let preferredColorScheme: ColorScheme?
  let surfaces: Surfaces?
  /// The theme's identity-color space for contact avatars, channel sender names, and mentions.
  /// Varied per identity, drawn from the theme's character hues.
  let identityGamut: IdentityGamut
  /// Optionally pins channel / repeater / room avatars to fixed colors. `nil` (MeshContinuum)
  /// derives the category colors from `identityGamut`.
  let categoryAvatarOverride: CategoryAvatarColors?
  /// Curated channel / repeater / room avatar hues for a gamut theme, each picked from the theme's
  /// anchors to be on-palette and distinct. `nil` falls back to a distinct auto-anchor pick.
  let categoryHues: CategoryHues?

  init(
    id: String,
    accentColor: Color,
    outgoingTextColor: Color,
    hashtagColor: Color,
    preferredColorScheme: ColorScheme?,
    surfaces: Surfaces? = nil,
    identityGamut: IdentityGamut,
    categoryAvatarOverride: CategoryAvatarColors? = nil,
    categoryHues: CategoryHues? = nil
  ) {
    self.id = id
    self.accentColor = accentColor
    self.outgoingTextColor = outgoingTextColor
    self.hashtagColor = hashtagColor
    self.preferredColorScheme = preferredColorScheme
    self.surfaces = surfaces
    self.identityGamut = identityGamut
    self.categoryAvatarOverride = categoryAvatarOverride
    self.categoryHues = categoryHues
  }
}

extension Theme {
  /// Canvas (system grouped replacement) + card (secondary system grouped replacement) for paid themes.
  /// `card == nil` means "paint the canvas but leave card rows on the system tier" (a canvas-only theme).
  struct Surfaces: Equatable {
    let canvas: Color
    let card: Color?

    init(canvas: Color, card: Color? = nil) {
      self.canvas = canvas
      self.card = card
    }

    /// Fill for a card-tier list row. Returns `nil` when `flatten` is set (the iPad Settings
    /// sidebar column), so rows stay transparent: the column canvas shows through and the native
    /// `.sidebar` selection highlight survives, which any `listRowBackground` would suppress.
    /// Otherwise returns the card tier — the inset-grouped "card on grouped gray" look used
    /// everywhere else. `nil` for surfaces without a card tier (a canvas-only theme).
    func rowFill(flatten: Bool) -> Color? {
      flatten ? nil : card
    }
  }

  /// Tint to impose on global chrome (buttons, links, controls) at the scene root.
  var chromeTint: Color? {
    accentColor
  }

  /// Incoming message bubble fill. Themed surfaces use the card tier, which is tuned to
  /// contrast with the canvas; a theme without a card tier keeps the system gray that reads
  /// correctly on `systemBackground`.
  var incomingBubbleColor: Color {
    surfaces?.card ?? AppColors.Message.incomingBubble
  }
}

extension Theme {
  /// The MeshContinuum brand theme and the theme a fresh install starts on. Palette and contrast
  /// rules: the MeshContinuum repository's `docs/BRAND.md`. Turquoise appears only on the dark
  /// canvas (never as text on light); the light accent is a deeper violet that clears 4.5:1.
  static let meshContinuum = Theme(
    id: EnvInputs.defaultThemeID,
    accentColor: Color("Theme/MeshContinuum/Accent"),
    outgoingTextColor: Color("Theme/MeshContinuum/OutgoingText"),
    hashtagColor: Color("Theme/MeshContinuum/Hashtag"),
    preferredColorScheme: nil,
    surfaces: .init(canvas: Color("Theme/MeshContinuum/Canvas"), card: Color("Theme/MeshContinuum/Card")),
    identityGamut: IdentityGamut(
      hueAnchors: [168, 176, 186, 205, 232, 247, 262, 278],
      saturation: 0.40...0.70
    ),
    categoryHues: CategoryHues(channel: 247, repeater: 176, room: 278)
  )
}
