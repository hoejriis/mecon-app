import Foundation

/// Marks files and directories excluded from device backups, so that a restored backup cannot carry
/// state that belongs to this device only. The flag exists only on Apple platforms; elsewhere these do nothing.
enum BackupExclusion {
  static func exclude(_ url: URL) throws {
    #if canImport(Darwin)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var target = url
      try target.setResourceValues(values)
    #endif
  }

  /// Whether `url` reads as excluded from backups (always false where the flag does not exist).
  static func isExcluded(_ url: URL) -> Bool {
    #if canImport(Darwin)
      var fresh = url
      fresh.removeAllCachedResourceValues()
      return (try? fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true
    #else
      return false
    #endif
  }
}
