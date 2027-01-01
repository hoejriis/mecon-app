import Foundation

// Leaving a Deployment signs out of every endpoint that holds a session and then erases the discovery store. A session at an endpoint
// that did not answer stays valid at the Backend until it is revoked, so its revocation outlives the store: it is kept here, with
// what is needed to send it and nothing else of the Deployment, until the endpoint says that the session is gone.

/// The revocation of one session at an endpoint of a Deployment that was left.
public struct LeftRevocation: Sendable, Equatable, Codable {
  /// The catalogue's id of the endpoint.
  public var endpoint: String
  /// `https://host[:port]`, as the catalogue listed it.
  public var origin: String
  /// The pins the catalogue listed for it; empty for a `public_ca` endpoint.
  public var pins: [String]
  /// The session to revoke. A secret.
  public var sid: String

  public init(endpoint: String, origin: String, pins: [String], sid: String) {
    self.endpoint = endpoint
    self.origin = origin
    self.pins = pins
    self.sid = sid
  }
}

/// The revocations still to send for Deployments that were left, in one secret item (a session id is a secret, and one item is
/// replaced whole). The caller says when to try them; nothing here runs by itself.
public actor LeftRevocationQueue {
  /// The pins of the kept revocations by origin, read by the transport's TLS check from any thread.
  private final class Pins: @unchecked Sendable {
    private let lock = NSLock()
    private var table: [String: [String]] = [:]

    func list(_ origin: String) -> [String] {
      lock.lock(); defer { lock.unlock() }
      return table[origin] ?? []
    }

    func replace(with table: [String: [String]]) {
      lock.lock(); defer { lock.unlock() }
      self.table = table
    }
  }

  private let secrets: any DiscoverySecretItem
  private let transport: any EndpointTransport
  private let pins = Pins()
  private var entries: [LeftRevocation] = []
  /// Whether what a previous run kept has been read. Until it has, nothing is written: that would replace it.
  private var isLoaded = false
  /// Whether `entries` differs from what is stored.
  private var isUnsaved = false
  private var isRetrying = false

  /// - Parameters:
  ///   - secrets: an item of its own, not the discovery store's (which a leave erases).
  ///   - makeTransport: makes the transport, given the pins to hold an origin to (empty: the system trust store decides).
  public init(secrets: any DiscoverySecretItem, makeTransport: @Sendable (_ pinsFor: @escaping @Sendable (String) -> [String]) -> any EndpointTransport) {
    self.secrets = secrets
    let pins = pins
    transport = makeTransport { pins.list($0) }
  }

  /// What is still to be sent.
  public var waiting: [LeftRevocation] {
    load()
    return entries
  }

  /// Keeps revocations. One that cannot be stored now is kept in memory and stored at the next `add` or `retry`.
  public func add(_ revocations: [LeftRevocation]) {
    load()
    let new = revocations.filter { !entries.contains($0) }
    guard !new.isEmpty else { return }
    entries.append(contentsOf: new)
    isUnsaved = true
    save()
  }

  /// Sends each revocation once. One whose endpoint says the session is gone is forgotten; any other answer, or none, keeps it. A
  /// call while another is running does nothing.
  /// - Returns: how many were delivered.
  @discardableResult
  public func retry() async -> Int {
    guard !isRetrying else { return 0 }
    isRetrying = true
    defer { isRetrying = false }
    load()
    var delivered = 0
    for entry in entries {
      pins.replace(with: pinsByOrigin())
      let reply = await transport.signOut(at: EndpointRef(id: entry.endpoint, origin: entry.origin), sessionId: entry.sid)
      guard reply.saysSessionIsGone else { continue }
      entries.removeAll { $0 == entry }
      delivered += 1
      isUnsaved = true
      save()
    }
    save()
    return delivered
  }

  private func pinsByOrigin() -> [String: [String]] {
    entries.reduce(into: [:]) { $0[$1.origin, default: []].append(contentsOf: $1.pins) }
  }

  private func load() {
    // A store that refuses to be read (a locked Keychain) is tried again at the next call. Damaged bytes name no session to revoke.
    guard !isLoaded else { return }
    let data: Data?
    do { data = try secrets.read() } catch { return }
    isLoaded = true
    let kept = data.flatMap { try? JSONDecoder().decode([LeftRevocation].self, from: $0) } ?? []
    entries = kept + entries.filter { !kept.contains($0) }
  }

  private func save() {
    guard isLoaded, isUnsaved else { return }
    do {
      if entries.isEmpty {
        try secrets.remove()
      } else {
        try secrets.write(JSONEncoder().encode(entries))
      }
      isUnsaved = false
    } catch {
      // Still unsaved: written at the next call.
    }
  }
}

extension EndpointReply where Body == Void {
  /// Whether the answer to a sign-out means that the session is revoked: 204 (which `URLSessionEndpointTransport` reports as 200), or
  /// 401 for one that was already gone.
  var saysSessionIsGone: Bool {
    status == 204 || status == 200 || status == 401
  }
}

extension EndpointDiscoveryClient {
  /// The queued sign-outs with what is needed to send them without the catalogue. One at an endpoint the catalogue no longer lists
  /// has no address to go to.
  func revocationsToKeep() -> [LeftRevocation] {
    store.pendingRevocations.compactMap { pending in
      endpoints[pending.endpoint].map {
        LeftRevocation(endpoint: pending.endpoint, origin: $0.origin, pins: $0.tls.isPinned ? $0.tls.pins : [], sid: pending.sid)
      }
    }
  }
}
