@testable import MC1Services
import Testing

@Suite("DevicePlatform Detection Tests")
struct DevicePlatformTests {
  @Test(arguments: [
    "Heltec V2",
    "Heltec V3",
    "Heltec V4",
    "Heltec Tracker",
    "Heltec E290",
    "Heltec E213",
    "Heltec T190",
    "Heltec CT62",
    "T-Beam",
    "T-Deck",
    "T-LoRa",
    "TLora",
    "Xiao S3 WIO",
    "Xiao C3",
    "Xiao C6",
    "RAK 3112",
    "Station G2",
    "Meshadventurer",
    "Generic ESP32",
    "ThinkNode M2"
  ])
  func `ESP32 models detect as ESP32`(model: String) {
    #expect(DevicePlatform.detect(from: model) == .esp32)
  }

  @Test(arguments: [
    "MeshPocket",
    "Mesh Pocket",
    "T114",
    "Mesh Solar",
    "Xiao-nrf52",
    "Xiao_nrf52",
    "WM1110",
    "Wio Tracker",
    "T1000-E",
    "SenseCap Solar",
    "WisMesh Tag",
    "RAK 4631",
    "RAK 3401",
    "T-Echo",
    "ThinkNode-M1",
    "ThinkNode M3",
    "ThinkNode-M6",
    "Ikoka",
    "ProMicro",
    "Minewsemi",
    "Meshtiny",
    "Keepteen",
    "Nano G2 Ultra"
  ])
  func `nRF52 models detect as nRF52`(model: String) {
    #expect(DevicePlatform.detect(from: model) == .nrf52)
  }

  @Test(arguments: [
    "Heltec",
    "",
    "SomeNewDevice XYZ"
  ])
  func `Bare vendor prefix, empty, and unrecognized models detect as unknown`(model: String) {
    #expect(DevicePlatform.detect(from: model) == .unknown)
  }
}
