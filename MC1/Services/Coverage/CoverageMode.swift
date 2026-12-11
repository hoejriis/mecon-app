import Foundation

/// How the app contributes coverage. Each mode that sends anything has its own consent; Off is the default.
enum CoverageMode: String, Sendable, CaseIterable {
  case off
  /// Each captured reception becomes one observation, matched to the phone's own position.
  case passive
  /// A short coverage test the user starts: one discovery request, its answers matched to the phone's position.
  case active

  static let defaultsKey = "mecon.coverage.mode"

  /// A stored value that is missing or unknown reads as Off.
  static func load(from defaults: UserDefaults) -> CoverageMode {
    defaults.string(forKey: defaultsKey).flatMap(CoverageMode.init(rawValue:)) ?? .off
  }

  func save(to defaults: UserDefaults) {
    defaults.set(rawValue, forKey: Self.defaultsKey)
  }
}

extension CoverageMode: Identifiable {
  var id: String {
    rawValue
  }
}

/// What the reception sink checks before it builds anything. Readable from any thread.
final class CoverageGate: @unchecked Sendable {
  private let lock = NSLock()
  private var mode: CoverageMode
  private var consent: Bool
  private var locationAuthorized: Bool

  init(mode: CoverageMode = .off, consent: Bool = false, locationAuthorized: Bool = false) {
    self.mode = mode
    self.consent = consent
    self.locationAuthorized = locationAuthorized
  }

  func update(mode: CoverageMode? = nil, consent: Bool? = nil, locationAuthorized: Bool? = nil) {
    lock.lock(); defer { lock.unlock() }
    if let mode { self.mode = mode }
    if let consent { self.consent = consent }
    if let locationAuthorized { self.locationAuthorized = locationAuthorized }
  }

  /// Passive mode is on, its consent is stored and location is allowed while the app is in use.
  var isPassiveActive: Bool {
    lock.lock(); defer { lock.unlock() }
    return mode == .passive && consent && locationAuthorized
  }
}
