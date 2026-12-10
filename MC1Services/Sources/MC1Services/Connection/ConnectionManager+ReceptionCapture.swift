import Foundation

/// What the reception-capture settings page shows.
public struct ReceptionCaptureSummary: Sendable, Equatable {
  public var enabled: Bool
  /// Records captured by the current connection; zero while disconnected.
  public var capturedCount: Int
  /// Records lost: dropped from the capture buffer, dropped from the store to keep it within its bounds,
  /// and discarded from an unreadable store file.
  public var droppedCount: Int
  /// Records held on the device.
  public var storedCount: Int

  public init(enabled: Bool, capturedCount: Int, droppedCount: Int, storedCount: Int) {
    self.enabled = enabled
    self.capturedCount = capturedCount
    self.droppedCount = droppedCount
    self.storedCount = storedCount
  }
}

public extension ConnectionManager {
  internal static let receptionCaptureEnabledKey = "receptionCapture.enabled"

  /// Persists the setting and applies it to the current connection. Turning it off stops capture and keeps what is stored.
  func setReceptionCaptureEnabled(_ enabled: Bool) async {
    isReceptionCaptureEnabled = enabled
    defaults.set(enabled, forKey: Self.receptionCaptureEnabledKey)
    // A connection still being prepared reads the setting when its event monitoring starts.
    await services?.receptionCaptureService.setEnabled(enabled)
  }

  /// Deletes every stored reception and anything the current connection has not yet stored. The setting is unchanged.
  func clearCapturedReceptions() async throws {
    await services?.receptionCaptureService.discardBuffered()
    try await receptionStore.clear()
  }

  /// Current counts for the settings page. Store counts read as zero when the store cannot be read (for example before first unlock).
  func receptionCaptureSummary() async -> ReceptionCaptureSummary {
    let capture = await services?.receptionCaptureService.currentStatus() ?? ReceptionCaptureStatus()
    let store = await (try? receptionStore.status()) ?? ReceptionStoreStatus()
    return ReceptionCaptureSummary(
      enabled: isReceptionCaptureEnabled,
      capturedCount: capture.capturedCount,
      droppedCount: capture.droppedCount + store.droppedCount + store.discardedCorruptCount,
      storedCount: store.storedCount
    )
  }
}
