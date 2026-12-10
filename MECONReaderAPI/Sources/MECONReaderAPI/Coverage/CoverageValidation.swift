import Foundation

/// Why a client refuses to queue or send an observation. The raw values are the contract's item reasons
/// (`ItemResult.reason`), so a local refusal and a Backend rejection read the same.
public enum CoverageRejection: String, Sendable, Equatable, CaseIterable {
  case badKind = "bad_kind"
  case unknownField = "unknown_field"
  case badObservationID = "bad_observation_id"
  case badPosition = "bad_position"
  case badTime = "bad_time"
  case timeInFuture = "time_in_future"
  case badRadioPreset = "bad_radio_preset"
  case badNoiseFloor = "bad_noise_floor"
  case badPower = "bad_power"
  case badAltitude = "bad_altitude"
  case badHeardRepeats = "bad_heard_repeats"
  case badNode = "bad_node"
  case badHeld = "bad_held"
  case badScopes = "bad_scopes"
  case badContactPrefix = "bad_contact_prefix"
  case badZoneCode = "bad_zone_code"
}

/// The contract's native item rules (README section 4 and the `NativeObservation` schema), applied before an
/// observation is queued, so the outbox only holds records the Backend can accept. The Backend judges again.
public enum CoverageValidator {
  /// `n_` and 32 lower-case hex digits.
  public static func isValidObservationID(_ id: String) -> Bool {
    let bytes = Array(id.utf8)
    return bytes.count == 34 && bytes[0] == UInt8(ascii: "n") && bytes[1] == UInt8(ascii: "_") && bytes[2...].allSatisfy(isLowerHex)
  }

  /// - Parameter now: the device clock in Unix seconds; a record may be at most 300 s ahead of it.
  public static func validate(_ o: CoverageObservation, now: Int) -> CoverageRejection? {
    if !isValidObservationID(o.observationID) { return .badObservationID }
    let p = o.position
    if !p.lat.isFinite || !p.lon.isFinite || p.lat < -90 || p.lat > 90 || p.lon < -180 || p.lon > 180 || (p.lat == 0 && p.lon == 0) { return .badPosition }
    if o.capturedAt < CoverageBounds.minCapturedAt { return .badTime }
    if o.capturedAt > now + CoverageBounds.maxFutureSkewSeconds { return .timeInFuture }
    if let r = o.radio, !radioOK(r) { return .badRadioPreset }
    if let a = o.altitude, a.meters < -1000 || a.meters > 20000 || (a.accuracyM ?? 0) < 0 { return .badAltitude }
    if let n = o.noiseFloorDbm, n > 0 || n < -200 { return .badNoiseFloor }
    if let w = o.txPowerW, !w.isFinite || w < 0 || w > 1000 { return .badPower }
    if let c = o.contactPrefix, !(c.utf8.count == 8 && c.utf8.allSatisfy(isUpperHex)) { return .badContactPrefix }
    if let z = o.zoneCode, !(2...8).contains(z.utf8.count) || !z.utf8.allSatisfy({ isUpperHex($0) || isUpperLetterOrDigit($0) }) { return .badZoneCode }
    return validateKind(o)
  }

  private static func validateKind(_ o: CoverageObservation) -> CoverageRejection? {
    // Fields that belong to another kind are unknown fields for this one (`native-strict`).
    let measured = o.altitude != nil || o.externalAntenna != nil || o.noiseFloorDbm != nil || o.txPowerW != nil
    switch o.kind {
    case .tx, .rx:
      if o.node != nil || o.noneHeard != nil || o.held != nil || o.scopes != nil { return .unknownField }
      guard let heard = o.heard, heard.count <= CoverageBounds.maxHeard, heard.allSatisfy(heardOK) else { return .badHeardRepeats }
      if o.kind == .rx, heard.count != 1 { return .badHeardRepeats }
    case .disc:
      if o.heard != nil || o.held != nil || o.scopes != nil { return .unknownField }
      if o.noneHeard == true {
        if o.node != nil { return .badNode }
      } else {
        guard o.noneHeard == nil, let n = o.node, nodeOK(n), let key = n.publicKey, key.hasPrefix(n.repeaterID) else { return .badNode }
      }
    case .trace:
      if o.heard != nil || o.noneHeard != nil || o.held != nil || o.scopes != nil { return .unknownField }
      guard let n = o.node, nodeOK(n) else { return .badNode }
    case .defer_:
      if o.heard != nil || o.node != nil || o.noneHeard != nil || o.scopes != nil || measured { return .unknownField }
      if o.held == nil { return .badHeld }
    case .scopes:
      if o.heard != nil || o.node != nil || o.noneHeard != nil || o.held != nil || measured { return .unknownField }
      guard let s = o.scopes, isPublicKey(s.publicKey), s.names.count <= CoverageBounds.maxScopeNames, s.names.allSatisfy(scopeNameOK) else { return .badScopes }
    }
    return nil
  }

  private static func radioOK(_ r: CoverageRadio) -> Bool {
    r.frequencyMHz.isFinite && r.frequencyMHz >= 100 && r.frequencyMHz <= 2500 && r.bandwidthKHz.isFinite && r.bandwidthKHz > 0
      && (5...12).contains(r.spreadingFactor) && (5...8).contains(r.codingRate)
  }

  private static func repeaterIDOK(_ id: String, bytes: Int) -> Bool {
    let u = Array(id.utf8)
    return (1...4).contains(bytes) && u.count == bytes * 2 && u.allSatisfy(isUpperHex)
  }

  private static func snrOK(_ v: Double?) -> Bool {
    guard let v else { return true }
    return v.isFinite && v >= -60 && v <= 60
  }

  private static func heardOK(_ h: CoverageHeard) -> Bool {
    repeaterIDOK(h.repeaterID, bytes: h.idBytes) && snrOK(h.snrDb)
  }

  private static func nodeOK(_ n: CoverageNode) -> Bool {
    guard repeaterIDOK(n.repeaterID, bytes: n.idBytes), snrOK(n.localSnrDb), snrOK(n.remoteSnrDb) else { return false }
    if let rssi = n.localRssiDbm, rssi > 0 || rssi < -200 { return false }
    if let key = n.publicKey, !isPublicKey(key) { return false }
    return true
  }

  private static func isPublicKey(_ s: String) -> Bool {
    s.utf8.count == 64 && s.utf8.allSatisfy(isUpperHex)
  }

  private static func scopeNameOK(_ n: String) -> Bool {
    n == "*" || ((1...CoverageBounds.maxScopeNameBytes).contains(n.utf8.count) && !n.hasPrefix("#"))
  }

  private static func isLowerHex(_ b: UInt8) -> Bool {
    (48...57).contains(b) || (97...102).contains(b)
  }

  private static func isUpperHex(_ b: UInt8) -> Bool {
    (48...57).contains(b) || (65...70).contains(b)
  }

  private static func isUpperLetterOrDigit(_ b: UInt8) -> Bool {
    (48...57).contains(b) || (65...90).contains(b)
  }
}
