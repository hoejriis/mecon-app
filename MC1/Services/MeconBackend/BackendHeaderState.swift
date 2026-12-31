import MC1Services
import MECONReaderAPI

/// The MECON Backend as the header shows it, beside the radio's own indicator.
enum BackendHeaderState: Hashable, CaseIterable {
  /// Signed in, and the account is being read for the first time.
  case connecting
  /// The event stream is open.
  case connected
  /// The stream was lost and is being opened again; what was read is kept.
  case reconnecting
  /// No trusted Backend endpoint answers (`MeconBackendModel.isOffline`).
  case offline
  /// The Backend answered with an error that trying again does not help.
  case stopped
  /// An endpoint is set and nobody is signed in.
  case signedOut

  /// Nil without a Backend: the app is then used with a radio only, and the header names no Backend.
  /// - Parameter isJoined: a Deployment is joined, so there is a Backend even while no endpoint is chosen.
  init?(state: ReaderAccount.State, syncStatus: SyncStatus?, isOffline: Bool, isJoined: Bool = false) {
    if isOffline {
      self = .offline
      return
    }
    switch state {
    case .noEndpoint:
      guard isJoined else { return nil }
      self = .connecting
    case .signedOut, .awaitingApproval, .awaitingCode, .ended:
      self = .signedOut
    case .signedIn:
      switch syncStatus {
      case nil, .connecting, .loading: self = .connecting
      case .live: self = .connected
      case .reconnecting, .reloading: self = .reconnecting
      case .ended(.failed): self = .stopped
      case .ended: self = .signedOut
      }
    }
  }

  var text: String {
    switch self {
    case .connecting: L10n.Settings.BleStatus.Status.connecting
    case .connected: L10n.Settings.BleStatus.Status.connected
    case .reconnecting: L10n.Settings.BleStatus.Status.reconnecting
    case .offline: L10n.Settings.MeconBackend.Header.offline
    case .stopped: L10n.Settings.MeconBackend.Header.stopped
    case .signedOut: L10n.Settings.MeconBackend.Header.signedOut
    }
  }

  /// With a Backend connected, a radio that is only being looked for reads as not connected: the
  /// app is usable without it. Without a Backend the search is the app's state, and is shown as one.
  /// A first connection the user started stays "connecting" either way.
  static func hidesRadioSearch(phase: ConnectionActivity.Phase?, backend: BackendHeaderState?) -> Bool {
    backend == .connected && (phase == .reconnecting || phase == .waitingToReconnect)
  }
}

/// What a status pill is about. A pill always names it.
enum StatusPillSource {
  case radio
  case backend

  func title(_ state: StatusPillState) -> String {
    guard state != .hidden else { return "" }
    return switch self {
    case .radio: L10n.Settings.MeconBackend.Header.Pill.radio(state.displayText)
    case .backend: L10n.Settings.MeconBackend.Header.Pill.backend(state.displayText)
    }
  }
}

extension MeconBackendModel {
  var headerState: BackendHeaderState? {
    BackendHeaderState(state: state, syncStatus: syncStatus, isOffline: isOffline, isJoined: discovery != nil)
  }
}

extension AppState {
  /// The radio is being looked for while the Backend is connected (`BackendHeaderState.hidesRadioSearch`).
  var headerHidesRadioSearch: Bool {
    BackendHeaderState.hidesRadioSearch(
      phase: connectionManager.connectionActivity?.phase, backend: MeconBackendModel.shared.headerState
    )
  }

  /// The radio's pill as the header shows it.
  var headerPillState: StatusPillState {
    let pill = statusPillState
    return headerHidesRadioSearch && (pill == .reconnecting || pill == .waitingToReconnect) ? .disconnected : pill
  }

  /// The radio's connection as the header's indicator shows it.
  var headerConnectionState: DeviceConnectionState {
    headerHidesRadioSearch ? .disconnected : connectionState
  }
}
