import SwiftUI

extension View {
  /// Sets an identifier from `MeconIdentifiers`; `item` tells repeated controls apart.
  func meconIdentifier(_ identifier: MeconIdentifiers, item: String? = nil) -> some View {
    accessibilityIdentifier(identifier.id(item: item))
  }

  /// Sets the `accessibilityValue` for a state the screen shows no text for; nil sets none.
  func meconValue(_ state: MeconState?) -> some View {
    accessibilityValue(state?.text ?? "")
  }
}

/// The states of the MECON screens that no visible label says. VoiceOver reads the value
/// aloud, so where text already says the state there is no value and tests read the label.
/// The raw value only names the state.
enum MeconState: String, CaseIterable {
  /// A contact list row's star, a symbol.
  case favourite = "contact.favourite"
  /// Kept conversations being unlocked: the screen still reads as locked.
  case shellUnlocking = "offline.unlocking"

  var text: String {
    switch self {
    case .favourite: L10n.Settings.MeconBackend.Contacts.favourite
    case .shellUnlocking: L10n.Chats.Chats.Backend.A11y.unlocking
    }
  }
}
