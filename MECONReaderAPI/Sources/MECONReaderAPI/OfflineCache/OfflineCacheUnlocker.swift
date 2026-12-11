import Foundation

/// Trusted local unlock: the device owner proves presence before the offline cache is read
/// without a trusted Backend. There is no app PIN: the platform decides how (Face ID, Touch ID
/// or the device passcode).
public protocol OfflineCacheUnlocker: Sendable {
  /// True only when the device owner authenticated now. `reason` is shown in the system prompt.
  func unlock(reason: String) async -> Bool
}

#if canImport(LocalAuthentication)
  import LocalAuthentication

  /// LocalAuthentication's `.deviceOwnerAuthentication`: biometrics with the device passcode as
  /// fallback. A device with no passcode set cannot unlock, so its cache is never read offline.
  public struct DeviceOwnerUnlocker: OfflineCacheUnlocker {
    public init() {}

    public func unlock(reason: String) async -> Bool {
      let context = LAContext()
      var error: NSError?
      guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return false }
      do {
        return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
      } catch {
        return false
      }
    }
  }
#endif

/// Never unlocks: for platforms without LocalAuthentication, and the default where no unlocker
/// is given, so the offline read path fails closed.
public struct RefusingUnlocker: OfflineCacheUnlocker {
  public init() {}

  public func unlock(reason _: String) async -> Bool {
    false
  }
}
