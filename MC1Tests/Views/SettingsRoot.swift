@testable import MC1
import Testing

enum SettingsRoot: CaseIterable, Sendable, CustomTestStringConvertible {
  case deviceInfo
  case radio
  case location
  case connection
  case advanced
  case notifications
  case chats
  case blocksAndFilters
  case appearance
  case maps
  case language
  case backup
  case meconBackend
  case receptionCapture
  case coverage
  case feedback
  case license

  var detail: SettingsDetail {
    switch self {
    case .deviceInfo: .deviceInfo
    case .radio: .radio
    case .location: .location
    case .connection: .connection
    case .advanced: .advanced
    case .notifications: .notifications
    case .chats: .chats
    case .blocksAndFilters: .blocksAndFilters
    case .appearance: .appearance
    case .maps: .maps
    case .language: .language
    case .backup: .backup
    case .meconBackend: .meconBackend
    case .receptionCapture: .receptionCapture
    case .coverage: .coverage
    case .feedback: .feedback
    case .license: .license
    }
  }

  var requiresDevice: Bool {
    detail.requiresDevice
  }

  var title: String {
    switch self {
    case .deviceInfo: L10n.Settings.DeviceInfo.title
    case .radio: L10n.Settings.Radio.header
    case .location: L10n.Settings.Location.header
    case .connection: L10n.Settings.Connection.header
    case .advanced: L10n.Settings.AdvancedSettings.title
    case .notifications: L10n.Settings.Notifications.header
    case .chats: L10n.Settings.ChatSettings.title
    case .blocksAndFilters: L10n.Settings.BlocksAndFilters.title
    case .appearance: L10n.Settings.Appearance.title
    case .maps: L10n.Settings.Maps.title
    case .language: L10n.Settings.Language.title
    case .backup: L10n.Settings.Settings.Backup.title
    case .meconBackend: L10n.Settings.MeconBackend.title
    case .receptionCapture: L10n.Settings.ReceptionCapture.title
    case .coverage: L10n.Settings.Coverage.title
    case .feedback: L10n.Settings.Feedback.title
    case .license: L10n.Settings.About.license
    }
  }

  var markers: [String] {
    switch self {
    case .deviceInfo:
      [L10n.Settings.DeviceInfo.publicKey]
    case .radio:
      [L10n.Settings.Radio.repeatMode]
    case .location:
      [L10n.Settings.Location.autoUpdate]
    case .connection:
      [L10n.Settings.Bluetooth.header]
    case .advanced:
      [L10n.Chats.Chats.ChannelInfo.Region.manageRegions]
    case .notifications:
      [L10n.Settings.Notifications.enable, L10n.Settings.Notifications.disabled, L10n.Settings.Notifications.contactMessages]
    case .chats:
      [L10n.Settings.ReplyWithQuote.toggle]
    case .blocksAndFilters:
      [L10n.Settings.Blocking.channelSenders]
    case .appearance:
      [L10n.Settings.Appearance.Scheme.header]
    case .maps:
      [L10n.Settings.Maps.appearance]
    case .language:
      [L10n.Settings.Language.TranslationOffers.title]
    case .backup:
      [L10n.Settings.Settings.Backup.FileBackup.header]
    case .meconBackend:
      [L10n.Settings.MeconBackend.Mode.header]
    case .receptionCapture:
      [L10n.Settings.ReceptionCapture.toggle]
    case .coverage:
      [L10n.Settings.Coverage.Mode.header]
    case .feedback:
      [L10n.Settings.Feedback.GitHub.link]
    case .license:
      ["GNU GENERAL PUBLIC LICENSE Version 3, 29 June 2007", "Preamble"]
    }
  }

  var testDescription: String {
    switch self {
    case .deviceInfo: "deviceInfo"
    case .radio: "radio"
    case .location: "location"
    case .connection: "connection"
    case .advanced: "advanced"
    case .notifications: "notifications"
    case .chats: "chats"
    case .blocksAndFilters: "blocksAndFilters"
    case .appearance: "appearance"
    case .maps: "maps"
    case .language: "language"
    case .backup: "backup"
    case .meconBackend: "meconBackend"
    case .receptionCapture: "receptionCapture"
    case .coverage: "coverage"
    case .feedback: "feedback"
    case .license: "license"
    }
  }
}
