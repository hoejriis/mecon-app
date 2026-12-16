import Foundation
@testable import MC1Services
import Testing

@Suite("DevicePlatform Channel Sync Config")
struct DevicePlatformChannelSyncConfigTests {
  @Test
  @MainActor
  func `WiFi uses ESP32 channel sync cooldown`() throws {
    let (manager, _) = try ConnectionManager.createForTesting()
    let radioID = UUID()
    let attemptedAt = Date()

    manager.setTestState(
      detectedPlatform: .esp32,
      lastAttemptedChannelSync: (radioID: radioID, attemptedAt: attemptedAt)
    )

    let config = manager.currentChannelSyncConfig(for: radioID, transportType: .wifi)

    #expect(config.channelSyncSkipWindow == .seconds(30))
    #expect(config.lastAttemptedChannelSync == attemptedAt)
  }

  @Test(arguments: [
    (DevicePlatform.nrf52, TransportType.bluetooth, true),
    (DevicePlatform.nrf52, TransportType.wifi, false),
    (DevicePlatform.esp32, TransportType.bluetooth, false),
    (DevicePlatform.esp32, TransportType.wifi, true)
  ])
  @MainActor
  func `Pipelined channel reads depend on platform and transport`(
    platform: DevicePlatform,
    transportType: TransportType,
    expectedPipelined: Bool
  ) throws {
    let (manager, _) = try ConnectionManager.createForTesting()
    manager.setTestState(detectedPlatform: platform)

    let config = manager.currentChannelSyncConfig(for: UUID(), transportType: transportType)

    #expect(config.usePipelinedChannelRead == expectedPipelined)
  }

  @Test
  @MainActor
  func `WiFi connect resolves a recognized ESP32 model to ESP32`() throws {
    let (manager, _) = try ConnectionManager.createForTesting()

    manager.detectAndStorePlatform(model: "Heltec V3", transportType: .wifi)

    #expect(manager.detectedPlatform == .esp32)
  }

  @Test
  @MainActor
  func `WiFi connect resolves an unrecognized model to ESP32 (WiFi implies ESP32-class)`() throws {
    let (manager, _) = try ConnectionManager.createForTesting()

    manager.detectAndStorePlatform(model: "Totally Unknown Radio 9000", transportType: .wifi)

    #expect(manager.detectedPlatform == .esp32)

    // The skip window is earned and, because the resolved platform is ESP32 over WiFi,
    // the channel-read pipeline is also enabled.
    let config = manager.currentChannelSyncConfig(for: UUID(), transportType: .wifi)
    #expect(config.channelSyncSkipWindow == .seconds(30))
    #expect(config.usePipelinedChannelRead)
  }

  @Test
  @MainActor
  func `BLE connect leaves an unrecognized model as unknown (no WiFi coalesce)`() throws {
    let (manager, _) = try ConnectionManager.createForTesting()

    manager.detectAndStorePlatform(model: "Totally Unknown Radio 9000", transportType: .bluetooth)

    #expect(manager.detectedPlatform == .unknown)
  }

  @Test
  @MainActor
  func `BLE connect resolves an nRF52 model to nRF52`() throws {
    let (manager, _) = try ConnectionManager.createForTesting()

    manager.detectAndStorePlatform(model: "T1000-E", transportType: .bluetooth)

    #expect(manager.detectedPlatform == .nrf52)
  }
}
