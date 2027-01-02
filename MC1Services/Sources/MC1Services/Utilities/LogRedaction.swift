import Foundation

/// Centralized redaction utility for logging sensitive data.
public enum LogRedaction {
  private static let maxUnredactedCommandLength = 40
  private static let passwordCommand = "password"
  private static let setCommand = "set"
  private static let redactedSetKeys: Set<String> = [
    "password",
    "guest.password",
    "wifi.pwd",
    "pin",
    "bridge.secret",
    "prv.key",
    "ro.password",
    "mqtt.password",
    "mqtt.token",
  ]
  /// Profile keys and their secret fields: `set wifi.profile <n> pwd <password>`, and
  /// `set mqtt.profile <n> pwd|user <value>` (the firmware masks both). A key that starts with one
  /// of these is matched, so a mistyped form (no profile number, a stray word, a dotted key) is
  /// redacted too: the command is logged before the radio answers.
  private static let profileSecretFields: [(prefix: String, fields: Set<String>)] = [
    ("wifi.profile", ["pwd", "password", "pass", "psk"]),
    ("mqtt.profile", ["pwd", "password", "pass", "user", "token"]),
  ]

  /// Formats public key prefix as hex string.
  /// Public keys are not redacted since they're public.
  /// - Parameters:
  ///   - key: The public key data
  ///   - prefixLength: Number of bytes to include (default 6)
  /// - Returns: Hex string representation
  static func publicKeyHex(_ key: Data, prefixLength: Int = 6) -> String {
    key.prefix(prefixLength).map { String(format: "%02x", $0) }.joined()
  }

  /// Redacts a node/room name to first 3 chars + "***".
  /// - Parameter name: The node or room name
  /// - Returns: Redacted name
  static func nodeName(_ name: String) -> String {
    guard name.count > 3 else { return "***" }
    return String(name.prefix(3)) + "***"
  }

  /// Redacts secret values in CLI commands (passwords, PINs, bridge secrets, private keys).
  public static func cliCommand(_ command: String) -> String {
    let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
    if parts.count >= 2, parts[0].lowercased() == passwordCommand {
      return "\(parts[0]) \(passwordPlaceholder)"
    }
    if parts.count >= 3,
       parts[0].lowercased() == setCommand,
       redactedSetKeys.contains(parts[1].lowercased()) {
      return "\(parts[0]) \(parts[1]) \(passwordPlaceholder)"
    }
    if let redacted = redactedProfileCommand(trimmed) { return redacted }
    return command.count <= maxUnredactedCommandLength
      ? command
      : String(command.prefix(maxUnredactedCommandLength)) + "..."
  }

  /// The words of a `set <profile key>...` command up to its first secret field, then the
  /// placeholder; nil when the command is not one, or names no secret field followed by a value.
  private static func redactedProfileCommand(_ command: String) -> String? {
    let words = command.split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
    guard words.count >= 3, words[0].lowercased() == setCommand else { return nil }
    let key = words[1].lowercased()
    guard let fields = profileSecretFields.first(where: { key.hasPrefix($0.prefix) })?.fields else { return nil }
    let namesField = { (word: Substring) in word.lowercased().split(separator: ".").contains { fields.contains(String($0)) } }
    guard let field = words.indices.dropFirst().first(where: { namesField(words[$0]) }),
          field < words.count - 1 else { return nil }
    return (words[...field].map(String.init) + [passwordPlaceholder]).joined(separator: " ")
  }

  /// Placeholder for password values that should never be logged.
  static let passwordPlaceholder = "[REDACTED]"
}
