import CryptoKit
import Foundation
@testable import MC1Services
import MeshCore
import Testing

/// The device-key proof of reception capture: the `hello` nonce signature and the signatures on observation events.
///
/// Verification is checked against the firmware's public test vectors (`deployment_authority_public_v1.json` in the
/// firmware repository: synthetic keys derived from public labels, valid nowhere). The capture flow signs at test time
/// with keys made from fixed synthetic seeds; no private key is stored here.
@Suite("ReceptionDeviceKeyProof", .timeLimit(.minutes(1)))
struct ReceptionDeviceKeyProofTests {
  typealias Base = ReceptionCaptureServiceTests
  typealias Source = ReceptionObservationsSourceTests

  // MARK: - Public vectors

  enum Vector {
    static let deviceNodeKey = "c78ad1f42ff649e780aaa83b3c9eb160e670f133c93109594335b9069f5b46fe"
    static let instanceAKey = "0a4fd2193efbe65b1de067cfe0f653f1c7172d897dd9741de055779963397ea6"
    static let deviceId = "00112233445566778899aabbccddeeff"
    static let bindingSig = "hN4eFwJ7cydkeovXkHWB9wo9nu7bYNbDAd67ugTgz9HqoBUDqTQaNe/98am/dGBheZvqLyqmqmUBWQGWHZlKBw=="
    static let nonce = "r-7.nonce_A"
    static let bindingNonceSig = "6wfM1vPbP0d986+f+WnvrYDUaoBl69qpJKZm9DLTTREC8vz9AilKH4Ox3T1NSU1Nj8GHNiDx/zVo/2+99FNRDw=="
    static let foreignSig = "hm1lYTpb990NmpETs6fu/zTUC0HkmbI5Efpv9+yfMEmoqcShH1veuII1VUwcvb51PBxHJDwCeMXJtwwEVdK1Bg=="
    static let uplinkHealth = #"{"v":1,"ev":"health","epoch":7,"seq":3,"ts":null,"data":{"uptime_s":60},"usig_boot":7,"#
      + #""usig_seq":12,"usig":"rvUU052Hin6a26/Vl5DfcFZtWtm8WUb7roXMARthUUuFrlYWbneC+azA7rDC3LeEX8zQEIcNJzyjWlKlkWqzCw=="}"#
    static let uplinkResult = #"{"v":1,"id":"r-1","status":"ok","result":{"complete":true},"op":"config.apply","job_id":1,"#
      + #""usig_boot":7,"usig_seq":13,"usig":"YnT/xY4gijYtrOwvQ8U6olAdOelH7g6b8mtwOsjJ6cpunuMQ9Vx6+N/IlcPn73CJhmKvyQj7oUbFuSSjtF+eCw=="}"#

    static func nodeKeyData() throws -> Data {
      try #require(Data(meconHex: deviceNodeKey))
    }
  }

  @Test
  func `the device_id binding vectors verify with the device's key`() {
    #expect(MECONSignatures.verifyDeviceIdBinding(
      deviceIdHex: Vector.deviceId, nodeKeyHex: Vector.deviceNodeKey, nonce: nil, signatureBase64: Vector.bindingSig
    ))
    #expect(MECONSignatures.verifyDeviceIdBinding(
      deviceIdHex: Vector.deviceId, nodeKeyHex: Vector.deviceNodeKey, nonce: Vector.nonce, signatureBase64: Vector.bindingNonceSig
    ))
  }

  @Test
  func `a binding signature fails for another nonce, no nonce, another id or another key`() {
    let verify = MECONSignatures.verifyDeviceIdBinding
    #expect(!verify(Vector.deviceId, Vector.deviceNodeKey, "r-7.nonce_B", Vector.bindingNonceSig))
    #expect(!verify(Vector.deviceId, Vector.deviceNodeKey, nil, Vector.bindingNonceSig))
    #expect(!verify(Vector.deviceId, Vector.deviceNodeKey, Vector.nonce, Vector.bindingSig))
    #expect(!verify("00112233445566778899aabbccddeefe", Vector.deviceNodeKey, nil, Vector.bindingSig))
    #expect(!verify(Vector.deviceId, Vector.instanceAKey, nil, Vector.bindingSig))
    // The foreign vector: a valid signature by another key over this device_id.
    #expect(!verify(Vector.deviceId, Vector.deviceNodeKey, nil, Vector.foreignSig))
    #expect(verify(Vector.deviceId, Vector.instanceAKey, nil, Vector.foreignSig))
    #expect(!verify(Vector.deviceId + "00", Vector.deviceNodeKey, nil, Vector.bindingSig))
    #expect(!verify(Vector.deviceId, Vector.deviceNodeKey, nil, "not base64"))
    #expect(!verify(Vector.deviceId, Vector.deviceNodeKey, nil, Data(repeating: 0, count: 63).base64EncodedString()))
  }

  @Test
  func `the uplink vectors verify for their own stream only`() throws {
    let health = Data(Vector.uplinkHealth.utf8)
    let result = Data(Vector.uplinkResult.utf8)
    let key = try Vector.nodeKeyData()
    #expect(MECONSignatures.checkUplink(health, stream: "health", claimsSignature: true, nodeKey: key) == .valid)
    #expect(MECONSignatures.checkUplink(result, stream: "result", claimsSignature: true, nodeKey: key) == .valid)
    #expect(MECONSignatures.checkUplink(health, stream: "observations", claimsSignature: true, nodeKey: key) == .invalid)
    #expect(MECONSignatures.checkUplink(result, stream: "health", claimsSignature: true, nodeKey: key) == .invalid)
    let other = try #require(Data(meconHex: Vector.instanceAKey))
    #expect(MECONSignatures.checkUplink(health, stream: "health", claimsSignature: true, nodeKey: other) == .invalid)
  }

  @Test
  func `a changed byte or a misplaced signature fails, an unsigned message is unsigned`() throws {
    let key = try Vector.nodeKeyData()
    let tampered = Data(Vector.uplinkHealth.replacingOccurrences(of: #""uptime_s":60"#, with: #""uptime_s":61"#).utf8)
    #expect(MECONSignatures.checkUplink(tampered, stream: "health", claimsSignature: true, nodeKey: key) == .invalid)
    let unsigned = Data(#"{"v":1,"ev":"health","epoch":7,"seq":3,"ts":null,"data":{"uptime_s":60}}"#.utf8)
    #expect(MECONSignatures.checkUplink(unsigned, stream: "health", claimsSignature: false, nodeKey: key) == .unsigned)
    // A usig member that is not the last one is never searched for: the message is refused.
    let moved = Data(
      Vector.uplinkHealth.replacingOccurrences(of: #""}"#, with: #"","x":1}"#).utf8
    )
    #expect(MECONSignatures.checkUplink(moved, stream: "health", claimsSignature: true, nodeKey: key) == .invalid)
    // A signature of the wrong length is not a signature member.
    let short = Data(Vector.uplinkHealth.replacingOccurrences(of: #"Cw==""#, with: #"C==""#).utf8)
    #expect(MECONSignatures.checkUplink(short, stream: "health", claimsSignature: true, nodeKey: key) == .invalid)
    let garbled = Data(Vector.uplinkHealth.replacingOccurrences(of: #"Cw==""#, with: #"C!==""#).utf8)
    #expect(MECONSignatures.checkUplink(garbled, stream: "health", claimsSignature: true, nodeKey: key) == .invalid)
  }

  // MARK: - The hello proof, from the vectors

  static func helloBody(
    nodeKey: String? = Vector.deviceNodeKey, deviceIdSig: String? = Vector.bindingSig, nonce: String? = Vector.nonce,
    nonceSig: String? = Vector.bindingNonceSig
  ) -> ResultBody {
    ResultBody(
      capabilities: ["hello"], deviceId: Vector.deviceId, nodeKey: nodeKey, deviceIdSig: deviceIdSig, nonce: nonce,
      deviceIdSigNonce: nonceSig
    )
  }

  @Test
  func `a hello signed over the sent nonce with the reported key is proven`() {
    let proof = MECONSignatures.deviceKeyProof
    #expect(proof(Self.helloBody(), Vector.nonce, Vector.deviceNodeKey) == .proven)
    #expect(proof(Self.helloBody(), Vector.nonce, Vector.deviceNodeKey.uppercased()) == .proven)
    #expect(proof(Self.helloBody(deviceIdSig: nil), Vector.nonce, Vector.deviceNodeKey) == .proven)
  }

  @Test
  func `a hello that offers no nonce signature, or a link with no self-info key, stays claimed`() {
    let proof = MECONSignatures.deviceKeyProof
    #expect(proof(Self.helloBody(nonce: nil, nonceSig: nil), Vector.nonce, Vector.deviceNodeKey) == .claimed)
    #expect(proof(Self.helloBody(deviceIdSig: nil, nonce: nil, nonceSig: nil), Vector.nonce, Vector.deviceNodeKey) == .claimed)
    #expect(proof(Self.helloBody(), Vector.nonce, nil) == .claimed)
  }

  @Test
  func `a hello whose proof fails is refused`() {
    let proof = MECONSignatures.deviceKeyProof
    // Another nonce: an answer to someone else's challenge, or a replay.
    #expect(proof(Self.helloBody(), "r-8.other", Vector.deviceNodeKey) == .refused)
    #expect(proof(Self.helloBody(nonce: "r-8.other"), Vector.nonce, Vector.deviceNodeKey) == .refused)
    // The self-info reports another key than the one that signed.
    #expect(proof(Self.helloBody(), Vector.nonce, Vector.instanceAKey) == .refused)
    #expect(proof(Self.helloBody(nodeKey: Vector.instanceAKey), Vector.nonce, Vector.instanceAKey) == .refused)
    #expect(proof(Self.helloBody(nodeKey: nil), Vector.nonce, Vector.deviceNodeKey) == .refused)
    #expect(proof(Self.helloBody(nonceSig: Vector.bindingSig), Vector.nonce, Vector.deviceNodeKey) == .refused)
    // A bad fixed signature refuses even a good nonce signature.
    #expect(proof(Self.helloBody(deviceIdSig: Vector.foreignSig), Vector.nonce, Vector.deviceNodeKey) == .refused)
    #expect(proof(Self.helloBody(deviceIdSig: Vector.foreignSig, nonce: nil, nonceSig: nil), Vector.nonce, Vector.deviceNodeKey) == .refused)
  }

  @Test
  func `nonces are fresh and within the contract's alphabet`() {
    let nonces = (0..<50).map { _ in MECONSignatures.makeNonce() }
    #expect(Set(nonces).count == 50)
    let allowed = Set("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ._-")
    #expect(nonces.allSatisfy { (1...32).contains($0.count) && $0.allSatisfy(allowed.contains) })
  }

  // MARK: - Capture flow

  /// Synthetic device keys from fixed seeds, used only to sign in these tests.
  static let deviceKey = seededKey(0x5A)
  static let otherKey = seededKey(0xA5)

  static func seededKey(_ byte: UInt8) -> Curve25519.Signing.PrivateKey {
    // A 32-byte seed always makes a key; the fallback only keeps this non-throwing.
    (try? Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32))) ?? Curve25519.Signing.PrivateKey()
  }

  static let deviceIdHex = "0f1e2d3c4b5a69788796a5b4c3d2e1f0"
  static let testNonce = "test-nonce-1"

  static func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }

  static func selfInfoPacket(publicKey: Data) -> Data {
    var packet = Base.selfInfoPacket()
    packet.replaceSubrange(4..<36, with: publicKey)
    return packet
  }

  static func nonceSignature(_ key: Curve25519.Signing.PrivateKey, deviceId: String = deviceIdHex, nonce: String) throws -> String {
    var message = Data("MECON-DEVID-v1".utf8) + Data([0])
    try message.append(#require(Data(meconHex: deviceId)))
    message.append(key.publicKey.rawRepresentation)
    message.append(Data(nonce.utf8))
    return try key.signature(for: message).base64EncodedString()
  }

  static func hello(signedBy key: Curve25519.Signing.PrivateKey?, nodeKey: Data, nonce: String = testNonce) throws -> [String: Any] {
    var body = Source.helloWithObservations
    body["device_id"] = deviceIdHex
    body["node_key"] = hex(nodeKey)
    if let key {
      body["nonce"] = nonce
      body["device_id_sig_nonce"] = try nonceSignature(key, nonce: nonce)
    }
    return body
  }

  /// One observation event as the device sends it, signed by `key` when given.
  static func signedEvent(
    seq: Int, raw: Data, key: Curve25519.Signing.PrivateKey?, usigSeq: Int, boot: Int = 4, corrupt: Bool = false
  ) throws -> Data {
    let object = try JSONSerialization.data(withJSONObject: Source.observationEvent(seq: seq, raw: raw), options: [.sortedKeys])
    guard let key else { return object }
    var text = Data(object.dropLast())
    text.append(Data(#","usig_boot":\#(boot),"usig_seq":\#(usigSeq)}"#.utf8))
    var signed = Data("MECON-UPLINK-v1".utf8) + Data([0]) + Data("observations".utf8) + Data([0])
    signed.append(text)
    var signature = try key.signature(for: signed)
    if corrupt {
      signature[signature.startIndex] ^= 0x01
    }
    var message = Data(text.dropLast())
    message.append(Data(#","usig":"\#(signature.base64EncodedString())"}"#.utf8))
    return message
  }

  static func sendMessage(_ message: Data, xid: UInt8, to transport: MockTransport) async throws {
    let frames = try #require(MECONInterfaceFrames.frames(for: message, xid: xid))
    for frame in frames {
      await transport.simulateReceive(frame)
    }
  }

  struct Rig {
    let transport: MockTransport
    let session: MeshCoreSession
    let sink: InMemoryReceptionSink
    let service: ReceptionCaptureService
  }

  private func makeRig(selfKey: Data = deviceKey.publicKey.rawRepresentation) async throws -> Rig {
    let transport = MockTransport()
    let session = MeshCoreSession(
      transport: transport,
      configuration: SessionConfiguration(defaultTimeout: 10, clientIdentifier: "Proof-Tests")
    )
    let startTask = Task { try await session.start() }
    try await proofWaitUntil("appStart should be sent") { await transport.sentData.count >= 1 }
    await transport.simulateReceive(Self.selfInfoPacket(publicKey: selfKey))
    try await startTask.value
    await transport.clearSentData()
    var configuration = Source.fastConfiguration
    configuration.makeNonce = { Self.testNonce }
    let sink = InMemoryReceptionSink()
    let service = ReceptionCaptureService(
      session: session, sink: sink, flushInterval: .seconds(3600), now: { 1_700_000_000_000 }, observations: configuration
    )
    await service.setEnabled(true)
    await service.start()
    return Rig(transport: transport, session: session, sink: sink, service: service)
  }

  /// Answers hello with `helloBody` and the subscription with ok, and waits for the subscription.
  private func subscribe(_ rig: Rig, hello helloBody: [String: Any]) async throws {
    let hello = try await Source.request(1, from: rig.transport)
    try await Source.answer(hello, result: helloBody, xid: 1, to: rig.transport)
    let subscribe = try await Source.request(2, from: rig.transport)
    try await Source.answer(subscribe, result: ["stream": "observations", "lifetime_s": 300], xid: 2, to: rig.transport)
    try await proofWaitUntil("subscription active") { await rig.service.currentStatus().observationsActive }
  }

  private func records(_ rig: Rig, count: Int) async throws -> [CapturedReception] {
    try await proofWaitUntil("\(count) records") { await rig.service.currentStatus().capturedCount == count }
    await rig.service.flush()
    return await rig.sink.received
  }

  private func finish(_ rig: Rig) async {
    await rig.service.stop()
    await rig.session.stop()
  }

  @Test
  func `hello carries the nonce, and a valid proof marks the records proven`() async throws {
    let rig = try await makeRig()
    let hello = try await Source.request(1, from: rig.transport)
    #expect((hello["args"] as? [String: Any])?["nonce"] as? String == Self.testNonce)
    await rig.transport.simulateReceive(Base.frame(packet: Base.parsedPacket(0x01)))
    try await proofWaitUntil("record before the answer") { await rig.service.currentStatus().capturedCount == 1 }

    let selfKey = Self.deviceKey.publicKey.rawRepresentation
    try await Source.answer(hello, result: Self.hello(signedBy: Self.deviceKey, nodeKey: selfKey), xid: 1, to: rig.transport)
    let subscribe = try await Source.request(2, from: rig.transport)
    try await Source.answer(subscribe, result: ["stream": "observations", "lifetime_s": 300], xid: 2, to: rig.transport)
    try await proofWaitUntil("subscription active") { await rig.service.currentStatus().observationsActive }
    #expect(await rig.service.currentStatus().deviceKeyProof == .proven)

    await rig.transport.simulateReceive(Base.frame(packet: Base.parsedPacket(0x02)))
    try await Source.send(Source.observationEvent(seq: 1, raw: Source.rawPacket(1)), xid: 3, to: rig.transport)
    let got = try await records(rig, count: 3)
    #expect(got.map(\.deviceKey) == [.claimed, .proven, .proven], "a record before the answer is only claimed")
    #expect(got[1].deviceKeyAuthenticated)
    #expect(got.allSatisfy { $0.deviceKeyHex == Self.hex(selfKey) })
    let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(got[1])) as? [String: Any])
    #expect(object["device_key"] as? String == "proven")
    #expect(object["device_key_authenticated"] as? Bool == true)
    #expect(await rig.service.currentStatus().signatureFailureCount == 0)
    await finish(rig)
  }

  @Test
  func `a bad hello signature refuses the key, is counted, and capture goes on`() async throws {
    let rig = try await makeRig()
    // Signed by another key over the reported node key: the signature does not verify.
    let body = try Self.hello(signedBy: Self.otherKey, nodeKey: Self.deviceKey.publicKey.rawRepresentation)
    try await subscribe(rig, hello: body)
    let status = await rig.service.currentStatus()
    #expect(status.deviceKeyProof == .refused)
    #expect(status.signatureFailureCount == 1)

    await rig.transport.simulateReceive(Base.frame(packet: Base.parsedPacket(0x03)))
    try await Source.send(Source.observationEvent(seq: 1, raw: Source.rawPacket(1)), xid: 3, to: rig.transport)
    let got = try await records(rig, count: 2)
    #expect(got.map(\.deviceKey) == [.refused, .refused])
    #expect(got.allSatisfy { !$0.deviceKeyAuthenticated })
    await finish(rig)
  }

  @Test
  func `a device that proves a key other than the self-info key is refused`() async throws {
    let rig = try await makeRig()
    let body = try Self.hello(signedBy: Self.otherKey, nodeKey: Self.otherKey.publicKey.rawRepresentation)
    try await subscribe(rig, hello: body)
    #expect(await rig.service.currentStatus().deviceKeyProof == .refused)
    await rig.transport.simulateReceive(Base.frame(packet: Base.parsedPacket(0x04)))
    #expect(try await records(rig, count: 1).map(\.deviceKey) == [.refused])
    await finish(rig)
  }

  @Test
  func `a proof counts only for the key it was made with`() async throws {
    let rig = try await makeRig()
    try await subscribe(rig, hello: Self.hello(signedBy: Self.deviceKey, nodeKey: Self.deviceKey.publicKey.rawRepresentation))
    await rig.transport.simulateReceive(Base.frame(packet: Base.parsedPacket(0x06)))
    _ = try await records(rig, count: 1)
    // The Companion now reports another key (for example after an identity import): nothing has proven that one.
    await rig.transport.simulateReceive(Self.selfInfoPacket(publicKey: Self.otherKey.publicKey.rawRepresentation))
    let otherHex = Self.hex(Self.otherKey.publicKey.rawRepresentation)
    try await proofWaitUntil("new self-info") {
      await rig.session.currentSelfInfo?.publicKey == Self.otherKey.publicKey.rawRepresentation
    }
    await rig.transport.simulateReceive(Base.frame(packet: Base.parsedPacket(0x07)))
    let got = try await records(rig, count: 2)
    #expect(got.map(\.deviceKey) == [.proven, .claimed])
    #expect(got.last?.deviceKeyHex == otherHex)
    await finish(rig)
  }

  @Test
  func `an answer to a different nonce is refused`() async throws {
    let rig = try await makeRig()
    let body = try Self.hello(
      signedBy: Self.deviceKey, nodeKey: Self.deviceKey.publicKey.rawRepresentation, nonce: "replayed-nonce"
    )
    try await subscribe(rig, hello: body)
    #expect(await rig.service.currentStatus().deviceKeyProof == .refused)
    await finish(rig)
  }

  @Test
  func `a stock Companion leaves the records claimed`() async throws {
    let rig = try await makeRig()
    _ = try await Source.request(1, from: rig.transport)
    await rig.transport.simulateReceive(Data([ResponseCode.error.rawValue, 0x01]))
    await rig.transport.simulateReceive(Base.frame(packet: Base.parsedPacket(0x05)))
    #expect(try await records(rig, count: 1).map(\.deviceKey) == [.claimed])
    let status = await rig.service.currentStatus()
    #expect(status.deviceKeyProof == .claimed)
    #expect(status.signatureFailureCount == 0)
    await finish(rig)
  }

  @Test
  func `signed events are checked: valid proves, bad and replayed refuse and count`() async throws {
    let rig = try await makeRig()
    // No nonce signature: the session proof stays claimed, so each record's mark comes from its own event.
    try await subscribe(rig, hello: Self.hello(signedBy: nil, nodeKey: Self.deviceKey.publicKey.rawRepresentation))
    #expect(await rig.service.currentStatus().deviceKeyProof == .claimed)

    let events = try [
      Self.signedEvent(seq: 1, raw: Source.rawPacket(1), key: Self.deviceKey, usigSeq: 20),
      Self.signedEvent(seq: 2, raw: Source.rawPacket(2), key: Self.deviceKey, usigSeq: 21, corrupt: true),
      Self.signedEvent(seq: 3, raw: Source.rawPacket(3), key: Self.otherKey, usigSeq: 22),
      // Replays usig_seq 20 under a fresh signature: fails the freshness rule.
      Self.signedEvent(seq: 4, raw: Source.rawPacket(4), key: Self.deviceKey, usigSeq: 20),
      Self.signedEvent(seq: 5, raw: Source.rawPacket(5), key: nil, usigSeq: 0),
      Self.signedEvent(seq: 6, raw: Source.rawPacket(6), key: Self.deviceKey, usigSeq: 25),
      // An earlier boot is stale too, whatever its counter.
      Self.signedEvent(seq: 7, raw: Source.rawPacket(7), key: Self.deviceKey, usigSeq: 99, boot: 3),
      // A later boot restarts the counter.
      Self.signedEvent(seq: 1, raw: Source.rawPacket(8), key: Self.deviceKey, usigSeq: 1, boot: 5),
      // A usig member that is not the last one: never searched for, so the claimed signature fails.
      Data(
        String(decoding: Self.signedEvent(seq: 2, raw: Source.rawPacket(9), key: nil, usigSeq: 0), as: UTF8.self)
          .replacingOccurrences(of: #"{"data""#, with: #"{"usig":"AAAA","data""#).utf8
      )
    ]
    for (index, event) in events.enumerated() {
      try await Self.sendMessage(event, xid: UInt8(3 + index), to: rig.transport)
    }
    let got = try await records(rig, count: events.count)
    #expect(got.map(\.deviceKey) == [.proven, .refused, .refused, .refused, .claimed, .proven, .refused, .proven, .refused])
    #expect(got.map(\.rawBytes) == (1...9).map { Source.rawPacket(UInt8($0)) }, "a failed proof never stops capture")
    #expect(await rig.service.currentStatus().signatureFailureCount == 5)
    await finish(rig)
  }

  @Test
  func `a valid event under a refused hello stays refused`() async throws {
    let rig = try await makeRig()
    let body = try Self.hello(signedBy: Self.otherKey, nodeKey: Self.deviceKey.publicKey.rawRepresentation)
    try await subscribe(rig, hello: body)
    let event = try Self.signedEvent(seq: 1, raw: Source.rawPacket(1), key: Self.deviceKey, usigSeq: 5)
    try await Self.sendMessage(event, xid: 3, to: rig.transport)
    #expect(try await records(rig, count: 1).map(\.deviceKey) == [.refused])
    await finish(rig)
  }

  @Test
  func `turning capture off and on starts the proof again`() async throws {
    let rig = try await makeRig()
    let selfKey = Self.deviceKey.publicKey.rawRepresentation
    try await subscribe(rig, hello: Self.hello(signedBy: Self.deviceKey, nodeKey: selfKey))
    #expect(await rig.service.currentStatus().deviceKeyProof == .proven)
    await rig.service.setEnabled(false)
    _ = try await Source.request(3, from: rig.transport)
    await rig.service.setEnabled(true)
    #expect(await rig.service.currentStatus().deviceKeyProof == .claimed)
    let hello = try await Source.request(4, from: rig.transport)
    #expect(hello["op"] as? String == "hello")
    #expect((hello["args"] as? [String: Any])?["nonce"] as? String == Self.testNonce)
    await finish(rig)
  }

  // MARK: - Stored format

  @Test
  func `records stored before the proof read as claimed, even with the old flag set`() throws {
    let old = try JSONDecoder().decode(CapturedReception.self, from: Data(Source.slice2Line.utf8))
    #expect(old.deviceKey == .claimed)
    #expect(!old.deviceKeyAuthenticated)
    let flagged = Source.slice2Line.replacingOccurrences(of: #""device_key_authenticated":false"#, with: #""device_key_authenticated":true"#)
    let decoded = try JSONDecoder().decode(CapturedReception.self, from: Data(flagged.utf8))
    #expect(decoded.deviceKey == .claimed)
    #expect(!decoded.deviceKeyAuthenticated)
  }

  @Test
  func `each proof round trips under device_key`() throws {
    for proof in [DeviceKeyProof.proven, .claimed, .refused] {
      let record = CapturedReception(
        sequence: 1, sessionEpoch: UUID(), deviceKeyHex: "ab", deviceKey: proof, receivedAtMs: 5, rawBytes: Data([1]),
        snrDb: nil, rssiDbm: nil, parsed: false, payloadType: nil, routeType: nil
      )
      let data = try JSONEncoder().encode(record)
      let decoded = try JSONDecoder().decode(CapturedReception.self, from: data)
      #expect(decoded == record)
      #expect(decoded.deviceKeyAuthenticated == (proof == .proven))
      let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
      #expect(object["device_key"] as? String == proof.rawValue)
    }
  }
}

private func proofWaitUntil(
  timeout: Duration = .seconds(10),
  _ message: String,
  condition: @escaping @Sendable () async -> Bool
) async throws {
  let deadline = ContinuousClock.now + timeout
  while ContinuousClock.now < deadline {
    if await condition() { return }
    try await Task.sleep(for: .milliseconds(10))
  }
  if await condition() { return }
  throw ProofWaitTimeout(message: message)
}

private struct ProofWaitTimeout: Error, CustomStringConvertible {
  let message: String
  var description: String {
    message
  }
}
