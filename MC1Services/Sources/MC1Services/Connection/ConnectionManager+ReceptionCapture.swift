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
  /// Whether the radio's observations stream is in use on the current connection.
  public var observationsActive: Bool
  /// Observations the radio itself did not send: its own drop counts plus gaps in its sequence.
  public var radioDroppedCount: Int
  /// Whether the radio proved its key on the current connection.
  public var deviceKeyProof: DeviceKeyProof
  /// Radio signatures that failed on the current connection: a refused key proof or a failed or replayed event.
  public var signatureFailureCount: Int

  public init(
    enabled: Bool, capturedCount: Int, droppedCount: Int, storedCount: Int,
    observationsActive: Bool = false, radioDroppedCount: Int = 0,
    deviceKeyProof: DeviceKeyProof = .claimed, signatureFailureCount: Int = 0
  ) {
    self.enabled = enabled
    self.capturedCount = capturedCount
    self.droppedCount = droppedCount
    self.storedCount = storedCount
    self.observationsActive = observationsActive
    self.radioDroppedCount = radioDroppedCount
    self.deviceKeyProof = deviceKeyProof
    self.signatureFailureCount = signatureFailureCount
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
      storedCount: store.storedCount,
      observationsActive: capture.observationsActive,
      radioDroppedCount: capture.deviceDroppedCount + capture.deviceSequenceGapCount,
      deviceKeyProof: capture.deviceKeyProof,
      signatureFailureCount: capture.signatureFailureCount
    )
  }
}
