import Foundation
@testable import MeshCore
import Testing

@Suite("LoginSuccessParser")
struct LoginSuccessParserTests {
  /// Builds the 13-byte payload as `Parsers.LoginSuccess.parse` sees it (after
  /// `PacketParser` strips the 0x85 opcode).
  private static func extendedPayload(
    isAdminByte: UInt8,
    pubkeyPrefix: Data = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]),
    timestamp: UInt32 = 0,
    aclPermissions: UInt8,
    firmwareVersion: UInt8 = 2
  ) -> Data {
    var data = Data()
    data.append(isAdminByte)
    data.append(pubkeyPrefix)
    var ts = timestamp.littleEndian
    withUnsafeBytes(of: &ts) { data.append(contentsOf: $0) }
    data.append(aclPermissions)
    data.append(firmwareVersion)
    return data
  }

  private static func extractLogin(_ event: MeshEvent) -> LoginInfo? {
    if case let .loginSuccess(info) = event { return info }
    return nil
  }

  @Test(arguments: [
    (UInt8(1), UInt8(0x03), true, UInt8(0x02)),
    (UInt8(0), UInt8(0x00), false, UInt8(0x00)),
    (UInt8(0), UInt8(0x02), false, UInt8(0x01)),
    (UInt8(2), UInt8(0x00), false, UInt8(0x00)),
    (UInt8(0), UInt8(0x01), false, UInt8(0x00)),
    (UInt8(1), UInt8(0x02), true, UInt8(0x02)),
  ])
  func `extended login normalizes C++ and pyMC admin and ACL permissions`(
    isAdminByte: UInt8,
    aclPermissions: UInt8,
    expectedIsAdmin: Bool,
    expectedPermissions: UInt8
  ) {
    let payload = Self.extendedPayload(isAdminByte: isAdminByte, aclPermissions: aclPermissions)
    let info = Self.extractLogin(Parsers.LoginSuccess.parse(payload))
    #expect(info?.isAdmin == expectedIsAdmin)
    #expect(info?.permissions == expectedPermissions)
  }

  @Test
  func `Legacy 7-byte payload with companion-radio hardcoded 0 parses as non-admin`() {
    let payload = Data([0x00, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
    let info = Self.extractLogin(Parsers.LoginSuccess.parse(payload))
    #expect(info?.isAdmin == false)
    #expect(info?.permissions == 0x01)
    #expect(info?.serverTime == nil)
    #expect(info?.firmwareLevel == nil)
  }

  @Test
  func `Payload shorter than 7 bytes returns zero LoginInfo fallback`() {
    let payload = Data([0x01, 0x02])
    let info = Self.extractLogin(Parsers.LoginSuccess.parse(payload))
    #expect(info?.isAdmin == false)
    #expect(info?.permissions == 0)
    #expect(info?.publicKeyPrefix.isEmpty == true)
  }

  @Test(arguments: [
    (UInt32(1_784_300_000), Date(timeIntervalSince1970: 1_784_300_000) as Date?),
    (UInt32(0), nil as Date?),
  ])
  func `Extended-format server timestamp parses non-zero epoch and yields nil for zero`(
    epoch: UInt32,
    expected: Date?
  ) {
    let payload = Self.extendedPayload(isAdminByte: 1, timestamp: epoch, aclPermissions: 0x03)
    let info = Self.extractLogin(Parsers.LoginSuccess.parse(payload))
    #expect(info?.serverTime == expected)
  }

  @Test
  func `Extended-format extracts firmwareLevel and pubkey prefix`() {
    let prefix = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66])
    let payload = Self.extendedPayload(
      isAdminByte: 1,
      pubkeyPrefix: prefix,
      aclPermissions: 0x03,
      firmwareVersion: 1
    )
    let info = Self.extractLogin(Parsers.LoginSuccess.parse(payload))
    #expect(info?.firmwareLevel == 1)
    #expect(info?.publicKeyPrefix == prefix)
  }
}
