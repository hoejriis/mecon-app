import Foundation
@testable import MeshCore
import Testing

/// Tests that verify Swift PacketBuilder produces identical bytes to Python meshcore_py.
///
/// These tests compare Swift-generated packets against reference bytes extracted from
/// the Python meshcore_py library, ensuring byte-level protocol compatibility.
@Suite("Python Reference")
struct PythonReferenceTests {
  // MARK: - Device Commands

  @Test
  func `appStart matches Python`() {
    let packet = PacketBuilder.appStart()
    #expect(packet == PythonReferenceBytes.appStart,
            "appStart mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.appStart.hexString)")
  }

  @Test(arguments: [
    ("deviceQuery", PacketBuilder.deviceQuery(), PythonReferenceBytes.deviceQuery),
    ("getBattery", PacketBuilder.getBattery(), PythonReferenceBytes.getBattery),
    ("getTime", PacketBuilder.getTime(), PythonReferenceBytes.getTime),
    ("sendAdvertisement", PacketBuilder.sendAdvertisement(flood: false), PythonReferenceBytes.sendAdvertisement),
    ("sendAdvertisement_flood", PacketBuilder.sendAdvertisement(flood: true), PythonReferenceBytes.sendAdvertisement_flood),
    ("reboot", PacketBuilder.reboot(), PythonReferenceBytes.reboot),
    ("getContacts", PacketBuilder.getContacts(), PythonReferenceBytes.getContacts),
    ("getMessage", PacketBuilder.getMessage(), PythonReferenceBytes.getMessage),
    ("getChannel_0", PacketBuilder.getChannel(index: 0), PythonReferenceBytes.getChannel_0),
    ("getStatsCore", PacketBuilder.getStatsCore(), PythonReferenceBytes.getStatsCore),
    ("getStatsRadio", PacketBuilder.getStatsRadio(), PythonReferenceBytes.getStatsRadio),
    ("getStatsPackets", PacketBuilder.getStatsPackets(), PythonReferenceBytes.getStatsPackets),
    ("getSelfTelemetry", PacketBuilder.getSelfTelemetry(), PythonReferenceBytes.getSelfTelemetry),
    ("exportPrivateKey", PacketBuilder.exportPrivateKey(), PythonReferenceBytes.exportPrivateKey),
    ("signStart", PacketBuilder.signStart(), PythonReferenceBytes.signStart),
    ("signFinish", PacketBuilder.signFinish(), PythonReferenceBytes.signFinish),
  ])
  func `fixed commands match Python reference bytes`(name: String, actual: Data, expected: Data) {
    #expect(actual == expected, "\(name) mismatch - Swift: \(actual.hexString), Python: \(expected.hexString)")
  }

  @Test
  func `setTime matches Python`() {
    // Python: b"\x06" + timestamp.to_bytes(4, "little")
    let date = Date(timeIntervalSince1970: 1_704_067_200)
    let packet = PacketBuilder.setTime(date)
    #expect(packet == PythonReferenceBytes.setTime_1704067200,
            "setTime mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.setTime_1704067200.hexString)")
  }

  @Test
  func `setName matches Python`() {
    // Python: b"\x08" + name.encode("utf-8")
    let packet = PacketBuilder.setName("TestNode")
    #expect(packet == PythonReferenceBytes.setName_TestNode)
  }

  @Test
  func `setCoordinates matches Python`() {
    // Python: lat/lon * 1e6 as signed little-endian int32
    let packet = PacketBuilder.setCoordinates(latitude: 37.7749, longitude: -122.4194)
    #expect(packet == PythonReferenceBytes.setCoords_SF,
            "setCoords mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.setCoords_SF.hexString)")
  }

  @Test
  func `setTxPower matches Python`() {
    // Python: b"\x0c" + power.to_bytes(4, "little")
    let packet = PacketBuilder.setTxPower(20)
    #expect(packet == PythonReferenceBytes.setTxPower_20)
  }

  @Test
  func `setRadio matches Python`() {
    // Python: freq/bw * 1000 as uint32 LE, sf/cr as uint8
    let packet = PacketBuilder.setRadio(
      frequency: 906.875,
      bandwidth: 250.0,
      spreadingFactor: 11,
      codingRate: 8
    )
    #expect(packet == PythonReferenceBytes.setRadio_default,
            "setRadio mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.setRadio_default.hexString)")
  }

  // MARK: - Messaging Commands

  @Test
  func `sendMessage matches Python`() {
    // Python: b"\x02\x00" + attempt + timestamp(4LE) + dst(6) + msg
    let dst = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB])
    let timestamp = Date(timeIntervalSince1970: 1_704_067_200)
    let packet = PacketBuilder.sendMessage(
      to: dst,
      text: "Hello",
      timestamp: timestamp,
      attempt: 0
    )
    #expect(packet == PythonReferenceBytes.sendMessage_Hello,
            "sendMessage mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.sendMessage_Hello.hexString)")
  }

  @Test
  func `sendCommand matches Python`() {
    let dst = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB])
    let timestamp = Date(timeIntervalSince1970: 1_704_067_200)
    let packet = PacketBuilder.sendCommand(
      to: dst,
      command: "status",
      textType: .cliData,
      timestamp: timestamp
    )
    #expect(packet[1] == 0x01)
    #expect(packet == PythonReferenceBytes.sendCommand_status,
            "sendCommand mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.sendCommand_status.hexString)")
  }

  @Test
  func `sendCommand writes cliCommand text type`() {
    let dst = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB])
    let timestamp = Date(timeIntervalSince1970: 1_704_067_200)
    let packet = PacketBuilder.sendCommand(
      to: dst,
      command: "status",
      textType: .cliCommand,
      timestamp: timestamp
    )
    var expected = PythonReferenceBytes.sendCommand_status
    expected[1] = 0x03
    #expect(packet[1] == 0x03)
    #expect(packet == expected)
  }

  @Test
  func `sendChannelMessage matches Python`() {
    let timestamp = Date(timeIntervalSince1970: 1_704_067_200)
    let packet = PacketBuilder.sendChannelMessage(
      channel: 0,
      text: "Hi",
      timestamp: timestamp
    )
    #expect(packet == PythonReferenceBytes.sendChannelMessage_0_Hi,
            "sendChannelMessage mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.sendChannelMessage_0_Hi.hexString)")
  }

  @Test
  func `sendLogin matches Python`() {
    // Python: b"\x1A" + dst(32) + password
    let dst = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB]) + Data(repeating: 0, count: 26)
    let packet = PacketBuilder.sendLogin(to: dst, password: "secret")
    #expect(packet == PythonReferenceBytes.sendLogin,
            "sendLogin mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.sendLogin.hexString)")
  }

  @Test
  func `sendLogout matches Python`() {
    // Python: b"\x1D" + dst(32)
    let dst = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB]) + Data(repeating: 0, count: 26)
    let packet = PacketBuilder.sendLogout(to: dst)
    #expect(packet == PythonReferenceBytes.sendLogout,
            "sendLogout mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.sendLogout.hexString)")
  }

  @Test
  func `sendStatusRequest matches Python`() {
    // Python: b"\x1B" + dst(32)
    let dst = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB]) + Data(repeating: 0, count: 26)
    let packet = PacketBuilder.sendStatusRequest(to: dst)
    #expect(packet == PythonReferenceBytes.sendStatusRequest,
            "sendStatusRequest mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.sendStatusRequest.hexString)")
  }

  // MARK: - Channel Commands

  @Test
  func `setChannel matches Python`() {
    let secret = Data(0..<16)
    let packet = PacketBuilder.setChannel(index: 0, name: "General", secret: secret)
    #expect(packet == PythonReferenceBytes.setChannel_0_General,
            "setChannel mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.setChannel_0_General.hexString)")
  }

  // MARK: - Path Discovery Commands

  @Test
  func `pathDiscovery matches Python`() {
    let dst = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB]) + Data(repeating: 0, count: 26)
    let packet = PacketBuilder.sendPathDiscovery(to: dst)
    #expect(packet == PythonReferenceBytes.pathDiscovery,
            "pathDiscovery mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.pathDiscovery.hexString)")
  }

  @Test
  func `sendTrace matches Python`() {
    let packet = PacketBuilder.sendTrace(
      tag: 12345,
      authCode: 67890,
      flags: 0
    )
    #expect(packet == PythonReferenceBytes.sendTrace,
            "sendTrace mismatch - Swift: \(packet.hexString), Python: \(PythonReferenceBytes.sendTrace.hexString)")
  }
}
