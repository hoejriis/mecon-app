/// An endpoint as the catalogue names it.
public struct EndpointRef: Sendable, Hashable {
  public var id: String
  public var origin: String
  public init(id: String, origin: String) {
    self.id = id
    self.origin = origin
  }
}

public enum TransportFailure: Sendable, Equatable {
  /// No answer in time.
  case timeout
  /// The connection was refused or closed.
  case refused
  /// A 429 on an unauthenticated route, with the seconds to wait.
  case throttled(retryAfter: Int)
  /// An answer that is not a document of the expected shape.
  case malformed

  public var label: String {
    switch self {
    case .timeout: "timeout"
    case .refused: "refused"
    case .throttled: "throttled"
    case .malformed: "malformed"
    }
  }
}

/// What an endpoint answered: a status and, for a refusal, its code; or a failure when there was no usable answer.
public struct EndpointReply<Body: Sendable>: Sendable {
  public var status: Int
  public var code: String?
  public var failure: TransportFailure?
  public var body: Body?

  public init(status: Int, code: String? = nil, failure: TransportFailure? = nil, body: Body? = nil) {
    self.status = status
    self.code = code
    self.failure = failure
    self.body = body
  }

  public static func ok(_ body: Body? = nil) -> Self {
    .init(status: 200, body: body)
  }

  public static func failed(_ failure: TransportFailure) -> Self {
    .init(status: 0, failure: failure)
  }

  /// The text a refusal is recorded under: its code, or the name of the failure.
  public var reason: String {
    code ?? failure?.label ?? "status_\(status)"
  }
}

/// What a catalogue request carries: nothing, a session of the instance, or the invitation that enrolled the client (with its invite
/// token, if it has one: only a token entitles the fetch to the full form). The descriptions redact the session and the token.
public enum CatalogueEntitlement: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  case none
  case session(String)
  case invitation(token: String?)

  public var description: String {
    switch self {
    case .none: "none"
    case .session: "session(<redacted>)"
    case let .invitation(token): token == nil ? "invitation(no token)" : "invitation(<redacted>)"
    }
  }

  public var debugDescription: String {
    description
  }

  public var customMirror: Mirror {
    Mirror(self, children: ["entitlement": description])
  }
}

/// An identity answer with the key the endpoint's TLS layer presented (for a native client that pins).
public struct IdentityResponse: Sendable {
  public var answer: IdentityAnswer
  public var presentedPin: String?
  public init(answer: IdentityAnswer, presentedPin: String?) {
    self.answer = answer
    self.presentedPin = presentedPin
  }
}

public struct ExchangedSession: Sendable, Equatable {
  public var sid: String
  public var expires: Int
  public init(sid: String, expires: Int) {
    self.sid = sid
    self.expires = expires
  }
}

/// One page of the event stream. A snapshot has no events and names the latest one.
public struct EventPage: Sendable, Equatable {
  public var snapshot: Bool
  public var events: [String]
  public var latest: String?
  public init(snapshot: Bool, events: [String], latest: String?) {
    self.snapshot = snapshot
    self.events = events
    self.latest = latest
  }
}

public struct DiscoverySendRequest: Sendable, Equatable {
  public var attemptId: String
  public var draftId: String
  public var sessionId: String?
  public init(attemptId: String, draftId: String, sessionId: String?) {
    self.attemptId = attemptId
    self.draftId = draftId
    self.sessionId = sessionId
  }
}

public enum DiscoverySendReply: Sendable, Equatable {
  /// The endpoint answered with a status; `retryAfter` accompanies a 429.
  case answered(status: Int, code: String?, retryAfter: Int?)
  /// Nothing usable came back: the request or its answer may have been lost.
  case noAnswer
  /// The request is still out; the transport reports the end later through `completeInFlight` or the client's timeout.
  case inFlight
}

/// The network behind the discovery client. A real implementation talks HTTPS to the endpoint's origin (and pins its key where the
/// catalogue says); the conformance tests use a fake world. Every call is to one endpoint; none is retried by the transport.
public protocol EndpointTransport: Sendable {
  func catalogue(from endpoint: EndpointRef, entitlement: CatalogueEntitlement) async -> EndpointReply<EndpointCatalogue>
  func identity(from endpoint: EndpointRef, nonce: String) async -> EndpointReply<IdentityResponse>
  func checkSession(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void>
  func requestGrant(at endpoint: EndpointRef, sessionId: String, audienceInstance: String) async -> EndpointReply<GrantDocument>
  func exchange(at endpoint: EndpointRef, grant: GrantDocument) async -> EndpointReply<ExchangedSession>
  func signOut(at endpoint: EndpointRef, sessionId: String) async -> EndpointReply<Void>
  func send(to endpoint: EndpointRef, request: DiscoverySendRequest) async -> DiscoverySendReply
  func events(at endpoint: EndpointRef, sessionId: String, cursor: String?) async -> EndpointReply<EventPage>
  /// Whether a connection to the endpoint is refused or closed right now (seen at once, unlike a path that just stops answering).
  func connectionRefused(at endpoint: EndpointRef) async -> Bool
}
