import CryptoKit
import Foundation

/// The device signatures of the MECON authority contract that an app can check with the Companion's own public key
/// (the node key, which is the native MeshCore public key the Companion reports in its self-info).
///
/// - `device_id` binding (contract section 3.5): Ed25519 over `MECON-DEVID-v1` 0x00, the 16-byte `device_id`,
///   the 32-byte node key and the caller's nonce, raw bytes with no separators. `hello` returns it for `args.nonce`
///   as `device_id_sig_nonce`, so a fresh nonce shows the key is held now.
/// - Signed events and results (section 3.4): Ed25519 over `MECON-UPLINK-v1` 0x00 `<stream>` 0x00 `<text>`, where
///   `<text>` is the message with its trailing `,"usig":"<88 base64>"` member removed textually. Only an enrolled
///   device signs; an unsigned event is normal.
enum MECONSignatures {
  static let deviceIdDomain = Data("MECON-DEVID-v1".utf8) + Data([0])
  static let uplinkDomain = Data("MECON-UPLINK-v1".utf8) + Data([0])
  static let signatureMemberPrefix = Data(#","usig":""#.utf8)
  static let signatureMemberSuffix = Data(#""}"#.utf8)
  static let signatureBase64Length = 88

  /// Whether `signatureBase64` is the node key's signature binding `deviceIdHex` to it, over `nonce` when given.
  static func verifyDeviceIdBinding(deviceIdHex: String, nodeKeyHex: String, nonce: String?, signatureBase64: String) -> Bool {
    guard deviceIdHex.utf8.count == 32, nodeKeyHex.utf8.count == 64,
          let deviceId = Data(meconHex: deviceIdHex), let nodeKey = Data(meconHex: nodeKeyHex),
          let signature = Data(base64Encoded: signatureBase64), signature.count == 64,
          let key = try? Curve25519.Signing.PublicKey(rawRepresentation: nodeKey)
    else { return false }
    var message = deviceIdDomain
    message.append(deviceId)
    message.append(nodeKey)
    if let nonce {
      message.append(Data(nonce.utf8))
    }
    return key.isValidSignature(signature, for: message)
  }

  enum UplinkCheck: Equatable {
    /// The message carries no signature.
    case unsigned
    /// The signature verifies with the key.
    case valid
    /// The message claims a signature that does not verify, or that is not where the contract puts it.
    case invalid
  }

  /// Checks the signature of one received message, exactly as its bytes arrived.
  ///
  /// - Parameters:
  ///   - message: The reassembled message.
  ///   - stream: The event's stream name, or `result`.
  ///   - claimsSignature: Whether the decoded object has a top-level `usig` member. One that does but does not end
  ///     with the signature member is invalid: the contract always puts it last.
  ///   - nodeKey: The 32-byte public key to verify with.
  static func checkUplink(_ message: Data, stream: String, claimsSignature: Bool, nodeKey: Data) -> UplinkCheck {
    let memberLength = signatureMemberPrefix.count + signatureBase64Length + signatureMemberSuffix.count
    let bytes = Data(message)
    guard bytes.count > memberLength,
          bytes.suffix(signatureMemberSuffix.count) == signatureMemberSuffix,
          bytes.dropLast(signatureBase64Length + signatureMemberSuffix.count).suffix(signatureMemberPrefix.count)
          == signatureMemberPrefix
    else { return claimsSignature ? .invalid : .unsigned }
    let base64 = bytes.dropLast(signatureMemberSuffix.count).suffix(signatureBase64Length)
    guard let signature = Data(base64Encoded: Data(base64)), signature.count == 64,
          let key = try? Curve25519.Signing.PublicKey(rawRepresentation: nodeKey)
    else { return .invalid }
    var signed = uplinkDomain
    signed.append(Data(stream.utf8))
    signed.append(0)
    signed.append(bytes.dropLast(memberLength))
    signed.append(Data("}".utf8))
    return key.isValidSignature(signature, for: signed) ? .valid : .invalid
  }

  /// A nonce for `hello`: 24 characters of `[0-9a-f]`, within the contract's 1 to 32 of `[0-9A-Za-z._-]`.
  static func makeNonce() -> String {
    var generator = SystemRandomNumberGenerator()
    return (0..<12).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
  }

  /// What the device's `hello` answer proves about `selfKeyHex`, the key the Companion reports in its self-info.
  ///
  /// - `.proven`: `node_key` is that key, the nonce is the one sent, and `device_id_sig_nonce` verifies with it.
  /// - `.claimed`: nothing to check: no self-info key, or a build that sends no nonce signature.
  /// - `.refused`: anything offered fails: another key, another nonce, or a signature that does not verify.
  static func deviceKeyProof(hello body: ResultBody, sentNonce: String, selfKeyHex: String?) -> DeviceKeyProof {
    guard let selfKeyHex else { return .claimed }
    if let fixed = body.deviceIdSig {
      guard let deviceId = body.deviceId, let nodeKey = body.nodeKey, nodeKey.lowercased() == selfKeyHex.lowercased(),
            verifyDeviceIdBinding(deviceIdHex: deviceId, nodeKeyHex: nodeKey, nonce: nil, signatureBase64: fixed)
      else { return .refused }
    }
    guard let signature = body.deviceIdSigNonce else { return .claimed }
    guard body.nonce == sentNonce,
          let deviceId = body.deviceId, let nodeKey = body.nodeKey, nodeKey.lowercased() == selfKeyHex.lowercased(),
          verifyDeviceIdBinding(deviceIdHex: deviceId, nodeKeyHex: nodeKey, nonce: sentNonce, signatureBase64: signature)
    else { return .refused }
    return .proven
  }
}
