import Foundation

/// A named capability of `Session.capabilities`.
public enum Capability: String, Sendable, CaseIterable {
  case devices, messaging, send, events, observations
  case sendExtensions = "send_extensions"
  case contactChannelWrites = "contact_channel_writes"
  case webPush = "web_push"
  case fleet, admin
  case assignmentOffers = "assignment_offers"
  case coverageSources = "coverage_sources"
  case pushNative = "push_native"
}

/// What the Backend says this session may use. It is read from `GET /session`:
/// the contract offers no capability discovery before sign-in (`GET /health`
/// carries only a status and a commit).
public struct ReaderCapabilities: Sendable, Equatable {
  public var contractVersion: String
  public var states: [String: CapabilityState]

  public init(session: Session) {
    contractVersion = session.contractVersion
    states = session.capabilities.states
  }

  public init(contractVersion: String, states: [String: CapabilityState]) {
    self.contractVersion = contractVersion
    self.states = states
  }

  /// Contract minor version (`1.<minor>`).
  public var minorVersion: Int {
    Int(contractVersion.split(separator: ".").last ?? "") ?? 0
  }

  /// An absent member reads as `unavailable`, as the contract says.
  public func state(_ capability: Capability) -> CapabilityState {
    states[capability.rawValue] ?? .unavailable
  }

  public func isAvailable(_ capability: Capability) -> Bool {
    state(capability) == .available
  }
}
