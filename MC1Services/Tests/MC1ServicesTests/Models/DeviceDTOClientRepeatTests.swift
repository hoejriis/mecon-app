import Foundation
@testable import MC1Services
@testable import MeshCore
import Testing

@Suite("DeviceDTO Client Repeat Tests")
struct DeviceDTOClientRepeatTests {
  // MARK: - Test Data

  private static let testSelfInfo = SelfInfo(
    advertisementType: 1,
    txPower: 20,
    maxTxPower: 30,
    publicKey: Data(repeating: 0xAB, count: 32),
    latitude: 37.7749,
    longitude: -122.4194,
    multiAcks: 2,
    advertisementLocationPolicy: 1,
    telemetryModeEnvironment: 0,
    telemetryModeLocation: 0,
    telemetryModeBase: 2,
    manualAddContacts: false,
    radioFrequency: 906.875,
    radioBandwidth: 250.0,
    radioSpreadingFactor: 11,
    radioCodingRate: 8,
    name: "UpdatedNode"
  )

  private func makeDevice(
    firmwareVersion: UInt8 = 9,
    frequency: UInt32 = 915_000,
    bandwidth: UInt32 = 250_000,
    spreadingFactor: UInt8 = 8,
    codingRate: UInt8 = 5,
    clientRepeat: Bool = false,
    preRepeatFrequency: UInt32? = nil,
    preRepeatBandwidth: UInt32? = nil,
    preRepeatSpreadingFactor: UInt8? = nil,
    preRepeatCodingRate: UInt8? = nil
  ) -> DeviceDTO {
    DeviceDTO.testDevice(
      firmwareVersion: firmwareVersion,
      frequency: frequency,
      bandwidth: bandwidth,
      spreadingFactor: spreadingFactor,
      codingRate: codingRate
    ).copy {
      $0.clientRepeat = clientRepeat
      $0.preRepeatFrequency = preRepeatFrequency
      $0.preRepeatBandwidth = preRepeatBandwidth
      $0.preRepeatSpreadingFactor = preRepeatSpreadingFactor
      $0.preRepeatCodingRate = preRepeatCodingRate
    }
  }

  @Test
  func `supportsRadioCLI is false for v13 even when the version string is v1_17_1`() {
    let v13 = DeviceDTO.testDevice(
      firmwareVersion: 13,
      firmwareVersionString: "v1.17.1"
    )
    let v14 = DeviceDTO.testDevice(
      firmwareVersion: 14,
      firmwareVersionString: "v1.17.1"
    )
    #expect(v13.supportsRadioCLI == false)
    #expect(v14.supportsRadioCLI == true)
  }

  @Test(arguments: [
    (UInt8(13), "v1.19.0", false),
    (UInt8(14), "v1.18.0", false),
    (UInt8(14), "v1.18.1", false),
    (UInt8(14), "", false),
    (UInt8(14), "PowerSaving18", false),
    (UInt8(14), "v1.19.0", true),
    (UInt8(14), "v1.20.0", true),
    (UInt8(15), "", true),
    (UInt8(15), "PowerSaving18", true),
  ])
  func `supportsFractionalTimezoneOffset gates on radio CLI and v1_19 or code 15`(
    firmwareVersion: UInt8,
    firmwareVersionString: String,
    expected: Bool
  ) {
    let device = DeviceDTO.testDevice(
      firmwareVersion: firmwareVersion,
      firmwareVersionString: firmwareVersionString
    )
    #expect(device.supportsFractionalTimezoneOffset == expected)
  }

  @Test(arguments: [
    (UInt8(14), "PowerSaving18", true, true),
    (UInt8(8), "v1.12.0", true, false),
    (UInt8(8), "v1.11.0", false, false),
    (UInt8(8), "PowerSaving18", false, false),
    (UInt8(9), "", true, false),
    (UInt8(10), "", true, true),
  ])
  func `auto-add support uses the firmware code or the display version`(
    firmwareVersion: UInt8,
    firmwareVersionString: String,
    configuration: Bool,
    maxHops: Bool
  ) {
    let device = DeviceDTO.testDevice(
      firmwareVersion: firmwareVersion,
      firmwareVersionString: firmwareVersionString
    )

    #expect(device.supportsAutoAddConfig == configuration)
    #expect(device.supportsAutoAddMaxHops == maxHops)
  }

  // MARK: - savingPreRepeatSettings

  @Test
  func `savingPreRepeatSettings copies current radio params`() {
    let device = makeDevice(
      frequency: 915_000,
      bandwidth: 250_000,
      spreadingFactor: 8,
      codingRate: 5
    )
    let saved = device.savingPreRepeatSettings()

    #expect(saved.preRepeatFrequency == 915_000)
    #expect(saved.preRepeatBandwidth == 250_000)
    #expect(saved.preRepeatSpreadingFactor == 8)
    #expect(saved.preRepeatCodingRate == 5)
  }

  // MARK: - clearingPreRepeatSettings

  @Test
  func `clearingPreRepeatSettings sets all preRepeat fields to nil`() {
    let device = makeDevice(
      preRepeatFrequency: 915_000,
      preRepeatBandwidth: 250_000,
      preRepeatSpreadingFactor: 8,
      preRepeatCodingRate: 5
    )
    let cleared = device.clearingPreRepeatSettings()

    #expect(cleared.preRepeatFrequency == nil)
    #expect(cleared.preRepeatBandwidth == nil)
    #expect(cleared.preRepeatSpreadingFactor == nil)
    #expect(cleared.preRepeatCodingRate == nil)
    #expect(cleared.hasPreRepeatSettings == false)
  }

  // MARK: - hasPreRepeatSettings

  @Test
  func `hasPreRepeatSettings requires all four fields`() {
    #expect(makeDevice().hasPreRepeatSettings == false)

    let partial = makeDevice(preRepeatFrequency: 915_000)
    #expect(partial.hasPreRepeatSettings == false)

    let complete = makeDevice(
      preRepeatFrequency: 915_000,
      preRepeatBandwidth: 250_000,
      preRepeatSpreadingFactor: 8,
      preRepeatCodingRate: 5
    )
    #expect(complete.hasPreRepeatSettings == true)
  }

  // MARK: - updating(from: SelfInfo) carries forward client repeat fields

  @Test
  func `updating(from: SelfInfo) carries forward clientRepeat`() {
    let device = makeDevice(clientRepeat: true)
    let updated = device.updating(from: Self.testSelfInfo)

    #expect(updated.clientRepeat == true)
  }

  @Test
  func `updating(from: SelfInfo) carries forward preRepeat settings`() {
    let device = makeDevice(
      preRepeatFrequency: 915_000,
      preRepeatBandwidth: 250_000,
      preRepeatSpreadingFactor: 8,
      preRepeatCodingRate: 5
    )
    let updated = device.updating(from: Self.testSelfInfo)

    #expect(updated.preRepeatFrequency == 915_000)
    #expect(updated.preRepeatBandwidth == 250_000)
    #expect(updated.preRepeatSpreadingFactor == 8)
    #expect(updated.preRepeatCodingRate == 5)
    #expect(updated.hasPreRepeatSettings == true)
  }

  @Test
  func `updating(from: SelfInfo) updates radio params from SelfInfo`() {
    let device = makeDevice(
      frequency: 915_000,
      bandwidth: 250_000,
      spreadingFactor: 8,
      codingRate: 5
    )
    let updated = device.updating(from: Self.testSelfInfo)

    // SelfInfo has radioFrequency: 906.875 MHz -> 906875 kHz
    #expect(updated.frequency == 906_875)
    // SelfInfo has radioBandwidth: 250.0 kHz -> 250000 kHz
    #expect(updated.bandwidth == 250_000)
    #expect(updated.spreadingFactor == 11)
    #expect(updated.codingRate == 8)
    #expect(updated.nodeName == "UpdatedNode")
  }
}
