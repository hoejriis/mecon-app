/// The numbers of the endpoint discovery profile (seconds unless named otherwise). `reference` holds the profile's values.
public struct DiscoveryParameters: Sendable, Equatable {
  public var probeInterval = 15
  public var probeBackoffMax = 60
  public var downAfter = 3
  public var upAfter = 3
  public var window = 20
  public var windowMin = 10
  /// An endpoint is degraded when fewer than this share of the window was answered (4 of 5, compared in integers).
  public var degradedBelowNumerator = 4
  public var degradedBelowDenominator = 5
  public var holdDown = 60
  public var holdDownMax = 900
  public var earlyFailure = 300
  public var stableReset = 600
  public var exchangedSessionMax = 43200
  public var sessionRefreshBefore = 3600
  public var catalogueMaxValidity = 2_592_000
  public var catalogueGrace = 7_776_000
  public var maxEndpoints = 8
  public var sendTimeout = 20
  public var throttleDownAfter = 45
  public var exchangeRetry = 60
  public var repostDelays = [2, 4]

  public init() {}

  public static let reference = DiscoveryParameters()
}

/// The kinds of endpoint, in the order of preference.
public enum EndpointKind: String, Sendable, CaseIterable {
  case local, cloud, proxy

  public var rank: Int {
    switch self {
    case .local: 0
    case .cloud: 1
    case .proxy: 2
    }
  }

  /// A browser page reaches a Local Backend only through the Proxy.
  public var webCanUse: Bool {
    self != .local
  }
}

/// The statuses of a send that are definite refusals: the attempt was not created and ends. 401 and 429 are not among them.
public let definiteSendRefusals: [Int] = [400, 403, 404, 409, 422]

public enum ClientKind: String, Sendable { case native, web }

public enum ClientState: String, Sendable {
  case notEnrolled = "not_enrolled"
  case probing
  case connected
  case needsSignin = "needs_signin"
  case noEndpoint = "no_endpoint"
  case catalogueDead = "catalogue_dead"
}

public enum EndpointStatus: String, Sendable { case unknown, up, down, refused, unsupported }
public enum CatalogueState: String, Sendable { case none, valid, stale, dead }
