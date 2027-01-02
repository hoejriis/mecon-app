import Foundation

/// The endpoint the discovery client is on, in the form the app's Reader API client needs: where to send requests, which instance
/// answers there and the session held there. The client chooses it; the app follows it and never picks one itself.
public struct DiscoveredEndpoint: Sendable, Equatable {
  public var deploymentId: String
  /// The catalogue's id of the endpoint.
  public var endpointId: String
  /// The instance behind the endpoint. A send is bound to the instance it was first posted to.
  public var instanceId: String
  /// `https://host[:port]`, as the catalogue lists it.
  public var origin: String
  public var kind: EndpointKind?
  /// `deployment` when the instance's resource ids are the Deployment's own (comparable with another instance's), `instance` when
  /// they are not.
  public var idScope: String
  /// The SHA-256 pins of a `pinned_spki` endpoint; empty for `public_ca`.
  public var pins: [String]
  /// The session id held at this endpoint, while it is live.
  public var sessionId: String?
  public var sessionExpires: Int?

  public init(
    deploymentId: String, endpointId: String, instanceId: String, origin: String, kind: EndpointKind?, idScope: String,
    pins: [String] = [], sessionId: String? = nil, sessionExpires: Int? = nil
  ) {
    self.deploymentId = deploymentId
    self.endpointId = endpointId
    self.instanceId = instanceId
    self.origin = origin
    self.kind = kind
    self.idScope = idScope
    self.pins = pins
    self.sessionId = sessionId
    self.sessionExpires = sessionExpires
  }

  /// The Reader API base of this endpoint's origin; nil for an origin that is not `https`.
  public var readerBaseURL: URL? {
    Self.readerBaseURL(origin: origin)
  }

  static func readerBaseURL(origin: String) -> URL? {
    guard origin.hasPrefix("https://") else { return nil }
    return URL(string: origin + "/api/reader/v1")
  }

  /// Whether ids read through this endpoint can be matched by id with those read through `other`: the same instance, or two
  /// instances that both say their ids are the Deployment's.
  public func sharesIDs(with other: DiscoveredEndpoint) -> Bool {
    guard deploymentId == other.deploymentId else { return false }
    return instanceId == other.instanceId || (idScope == "deployment" && other.idScope == "deployment")
  }
}

public extension EndpointDiscoveryClient {
  /// The endpoint the client is on, with its session if one is live there; nil while none is chosen.
  func activeEndpoint() -> DiscoveredEndpoint? {
    guard let a = active, let e = endpoints[a], let deployment = store.pinned?.deploymentId else { return nil }
    let live = hasSession(e) ? store.sessions[a] : nil
    return DiscoveredEndpoint(
      deploymentId: deployment, endpointId: e.id, instanceId: e.instance, origin: e.origin, kind: e.endpointKind, idScope: e.idScope,
      pins: e.tls.isPinned ? e.tls.pins : [], sessionId: live?.sid, sessionExpires: live?.expires
    )
  }
}

/// Runs one `EndpointDiscoveryClient` for the app: the store saved after each input, and the chosen endpoint read back. Time is whole
/// seconds given by the caller.
///
/// The client is driven by one task at a time: it lives in a task of its own, and every input is a message to that task, handled in
/// the order it arrived. An input that arrives while another waits on the network runs after it, never in between.
public final class EndpointDiscoveryRunner: Sendable {
  /// What the client's task last saw; read without waiting for the task.
  public struct State: Sendable, Equatable {
    public var isEnrolled: Bool
    public var deploymentId: String?
    /// The last save failed (the type of its error); nil after a good one.
    public var saveError: String?
    /// The pins of every `pinned_spki` endpoint of the catalogue held, by origin: what a transport needs to probe an endpoint
    /// before it is chosen.
    public var pinsByOrigin: [String: [String]] = [:]
    /// A probe found a session revoked; the account's offline store is to be purged, then `clearRevocationSeen` called.
    public var revocationSeen = false
  }

  private enum Input: Sendable {
    case enrol(Invitation, CheckedContinuation<EnrolmentResult, Never>)
    case step(Int, CheckedContinuation<DiscoveredEndpoint?, Never>)
    case recordSession(endpoint: String, sid: String, expires: Int, CheckedContinuation<DiscoveredEndpoint?, Never>)
    case signOut(CheckedContinuation<SignOutResult, Never>)
    case leave(LeftRevocationQueue, CheckedContinuation<SignOutResult, Never>)
    case networkChanged
    case clockJumped(Int)
    case clearRevocationSeen(CheckedContinuation<Void, Never>)
    case snapshot(CheckedContinuation<DiscoverySnapshot, Never>)
    case state(CheckedContinuation<State, Never>)
  }

  private let inputs: AsyncStream<Input>.Continuation
  private let task: Task<Void, Never>

  /// - Parameters:
  ///   - store: what a previous run left (from `DiscoveryStoreArchive.load`); an empty store is not enrolled.
  ///   - archive: where the store is saved after every input; nil keeps it in memory.
  public init(
    kind: ClientKind = .native, user: String, transport: any EndpointTransport, verifier: any DiscoveryVerifier,
    store: DiscoveryStore = DiscoveryStore(), archive: DiscoveryStoreArchive?, parameters: DiscoveryParameters = .reference, now: Int
  ) {
    let (stream, inputs) = AsyncStream.makeStream(of: Input.self)
    self.inputs = inputs
    task = Task {
      let client = EndpointDiscoveryClient(kind: kind, user: user, transport: transport, verifier: verifier, store: store, parameters: parameters, now: now)
      var saveError: String?
      func save() {
        guard let archive else { return }
        do {
          try archive.save(client.store)
          saveError = nil
        } catch {
          saveError = String(describing: type(of: error))
        }
      }
      for await input in stream {
        switch input {
        case let .enrol(invitation, done):
          let r = await client.enrol(invitation)
          save()
          done.resume(returning: r)
        case let .step(now, done):
          await client.tick(now: now)
          save()
          done.resume(returning: client.activeEndpoint())
        case let .recordSession(endpoint, sid, expires, done):
          client.recordSession(endpoint: endpoint, sid: sid, expires: expires)
          save()
          done.resume(returning: client.activeEndpoint())
        case let .signOut(done):
          let r = await client.signOut()
          save()
          done.resume(returning: r)
        case let .leave(queue, done):
          let r = await client.signOut()
          // Kept before the store that holds them is erased.
          await queue.add(client.revocationsToKeep())
          try? archive?.erase()
          done.resume(returning: r)
        case .networkChanged:
          client.networkChanged()
        case let .clockJumped(now):
          client.clockJumped(to: now)
        case let .clearRevocationSeen(done):
          client.clearRevocationSeen()
          save()
          done.resume()
        case let .snapshot(done):
          done.resume(returning: client.snapshot())
        case let .state(done):
          var pins: [String: [String]] = [:]
          for e in client.catalogue?.endpoints ?? [] where e.tls.isPinned {
            pins[e.origin, default: []].append(contentsOf: e.tls.pins)
          }
          done.resume(returning: State(
            isEnrolled: client.store.catalogue != nil, deploymentId: client.store.pinned?.deploymentId, saveError: saveError, pinsByOrigin: pins,
            revocationSeen: client.revocationSeen
          ))
        }
      }
    }
  }

  deinit {
    inputs.finish()
    task.cancel()
  }

  public func enrol(_ invitation: Invitation) async -> EnrolmentResult {
    await withCheckedContinuation { inputs.yield(.enrol(invitation, $0)) }
  }

  /// One step of time; returns the endpoint chosen after it.
  public func step(now: Int) async -> DiscoveredEndpoint? {
    await withCheckedContinuation { inputs.yield(.step(now, $0)) }
  }

  /// Records a session the user obtained by signing in at an endpoint; returns the endpoint chosen after it.
  @discardableResult
  public func recordSession(endpoint: String, sid: String, expires: Int) async -> DiscoveredEndpoint? {
    await withCheckedContinuation { inputs.yield(.recordSession(endpoint: endpoint, sid: sid, expires: expires, $0)) }
  }

  public func signOut() async -> SignOutResult {
    await withCheckedContinuation { inputs.yield(.signOut($0)) }
  }

  /// Leaves the Deployment: signs out of every endpoint that answers, hands the revocations of the others to `queue` and erases the
  /// archive. The runner is of no use after it.
  @discardableResult
  public func leave(keepingRevocationsIn queue: LeftRevocationQueue) async -> SignOutResult {
    await withCheckedContinuation { inputs.yield(.leave(queue, $0)) }
  }

  public func networkChanged() {
    inputs.yield(.networkChanged)
  }

  public func clockJumped(to now: Int) {
    inputs.yield(.clockJumped(now))
  }

  /// The revocation `State.revocationSeen` reports has been acted on.
  public func clearRevocationSeen() async {
    await withCheckedContinuation { inputs.yield(.clearRevocationSeen($0)) }
  }

  public func snapshot() async -> DiscoverySnapshot {
    await withCheckedContinuation { inputs.yield(.snapshot($0)) }
  }

  public func state() async -> State {
    await withCheckedContinuation { inputs.yield(.state($0)) }
  }
}
