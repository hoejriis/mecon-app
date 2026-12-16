import CryptoKit
import Foundation
@testable import MC1Services
import Testing

@Suite("KeyGenerationService Tests")
struct KeyGenerationServiceTests {
  @Test
  func `Generated expanded key is 64 bytes and public key is 32 bytes`() async throws {
    let result = try await KeyGenerationService.generateIdentity(hexPrefix: nil)

    #expect(result.expandedPrivateKey.count == 64)
    #expect(result.publicKey.count == 32)
  }

  @Test
  func `Public key never starts with 0x00 or 0xFF`() async throws {
    // Generate multiple keys and verify none start with reserved bytes
    for _ in 0..<20 {
      let result = try await KeyGenerationService.generateIdentity(hexPrefix: nil)
      let firstByte = result.publicKey[result.publicKey.startIndex]
      #expect(firstByte != 0x00, "Public key should never start with 0x00")
      #expect(firstByte != 0xFF, "Public key should never start with 0xFF")
    }
  }

  @Test(arguments: ["A", "7", "3", "0", "F", "AA", "42", "7F", "A7B"])
  func `Vanity prefix is respected`(prefix: String) async throws {
    let result = try await KeyGenerationService.generateIdentity(hexPrefix: prefix)
    let publicHex = result.publicKey.map { String(format: "%02X", $0) }.joined()
    #expect(publicHex.hasPrefix(prefix), "Expected public key hex to start with \(prefix), got \(publicHex)")
  }

  @Test
  func `4-char vanity prefix is respected`() async throws {
    let targetSeed = Data(repeating: 0x42, count: 32)
    let targetPublic = try Curve25519.Signing.PrivateKey(rawRepresentation: targetSeed).publicKey.rawRepresentation
    let prefix = String(targetPublic.map { String(format: "%02X", $0) }.joined().prefix(4))
    let seeds = [
      Data(repeating: 0x11, count: 32),
      Data(repeating: 0x22, count: 32),
      Data(repeating: 0x33, count: 32),
      targetSeed
    ]
    var index = 0
    let result = try await KeyGenerationService.generateIdentity(hexPrefix: prefix) {
      let seed = seeds[index]
      index += 1
      return seed
    }
    let publicHex = result.publicKey.map { String(format: "%02X", $0) }.joined()
    #expect(publicHex.hasPrefix(prefix), "Expected public key hex to start with \(prefix), got \(publicHex)")
    #expect(index == seeds.count)
  }

  @Test(arguments: ["00", "FF", "00A1", "FFB2"])
  func `Reserved prefixes throw reservedPrefix error`(prefix: String) async {
    await #expect(throws: KeyGenerationError.reservedPrefix) {
      _ = try await KeyGenerationService.generateIdentity(hexPrefix: prefix)
    }
  }

  @Test
  func `Cancellation is respected`() async {
    let task = Task {
      // Use a very unlikely 4-char prefix to make the loop run long
      _ = try await KeyGenerationService.generateIdentity(hexPrefix: "0101")
    }

    // Cancel immediately
    task.cancel()

    let result = await task.result
    switch result {
    case .success:
      // If the key was found before cancellation, that's fine
      break
    case let .failure(error):
      #expect(error is CancellationError, "Expected CancellationError, got \(error)")
    }
  }

  @Test
  func `Expanded key has correct SHA-512 clamping`() async throws {
    let result = try await KeyGenerationService.generateIdentity(hexPrefix: nil)
    let expanded = result.expandedPrivateKey

    // RFC 8032 bit clamping checks:
    // expanded[0] lowest 3 bits must be clear
    #expect(expanded[0] & 0x07 == 0, "Lowest 3 bits of first byte should be cleared")

    // expanded[31] highest bit must be clear, second-highest must be set
    #expect(expanded[31] & 0x80 == 0, "Highest bit of byte 31 should be cleared")
    #expect(expanded[31] & 0x40 == 0x40, "Second-highest bit of byte 31 should be set")
  }

  @Test
  func `Multiple generations produce different keys`() async throws {
    let result1 = try await KeyGenerationService.generateIdentity(hexPrefix: nil)
    let result2 = try await KeyGenerationService.generateIdentity(hexPrefix: nil)

    #expect(result1.publicKey != result2.publicKey, "Two generated keys should be different")
    #expect(result1.expandedPrivateKey != result2.expandedPrivateKey)
  }

  // MARK: - validateExpandedKey Tests

  @Test
  func `Valid expanded key passes validation`() async throws {
    let result = try await KeyGenerationService.generateIdentity(hexPrefix: nil)
    try KeyGenerationService.validateExpandedKey(result.expandedPrivateKey)
  }

  @Test(arguments: [32, 63, 65, 0])
  func `Wrong length throws invalidKey`(length: Int) {
    let data = Data(repeating: 0x40, count: length)
    #expect(throws: KeyGenerationError.invalidKey) {
      try KeyGenerationService.validateExpandedKey(data)
    }
  }

  @Test(arguments: [
    (0, UInt8(0x07), true),
    (31, UInt8(0x80), true),
    (31, UInt8(0x40), false)
  ])
  func `Bad clamping throws invalidKey`(byteIndex: Int, mask: UInt8, setBits: Bool) async throws {
    var key = try await KeyGenerationService.generateIdentity(hexPrefix: nil).expandedPrivateKey
    if setBits {
      key[byteIndex] |= mask
    } else {
      key[byteIndex] &= ~mask
    }
    #expect(throws: KeyGenerationError.invalidKey) {
      try KeyGenerationService.validateExpandedKey(key)
    }
  }

  @Test
  func `Validation works on a non-zero-based Data slice`() async throws {
    let key = try await KeyGenerationService.generateIdentity(hexPrefix: nil).expandedPrivateKey
    // A slice keeps its parent's indices, so startIndex is non-zero here.
    let padded = Data([0xFF, 0xFF, 0xFF, 0xFF]) + key
    let slice = padded.suffix(key.count)
    #expect(slice.startIndex != 0)
    try KeyGenerationService.validateExpandedKey(slice)
  }
}
