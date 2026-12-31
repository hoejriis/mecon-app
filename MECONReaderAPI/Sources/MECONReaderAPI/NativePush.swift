import Foundation
import MECONReaderClient

// Native push tokens (Reader API draft 28, capability `push_native`): `PUT /push/native`
// registers the app install's APNs device token for the signed-in session and `DELETE
// /push/native` removes it. Both are writes (session cookie, `X-CSRF-Token`, `Origin`). The
// token is write-only: it is in no answer, and this package never logs or prints it.
//
// A 404 means the Backend does not serve the routes; the client checks `push_native` first
// and makes no request when it is not `available`.

/// The push environment the platform issued the token for.
public enum NativePushEnvironment: String, Codable, Sendable, Equatable {
  case production, sandbox
}

/// `NativePushRequest`: the body of both operations. An installation is `platform`, `app_id` and
/// `environment`; a session holds one token per installation.
public struct NativePushRequest: Sendable, Equatable {
  /// The only platform the contract serves.
  public static let apns = "apns"

  public var platform: String
  /// The device token as lowercase hexadecimal (`NativePushToken.hex(_:)`).
  public var token: String
  /// The app's bundle identifier.
  public var appID: String
  public var environment: NativePushEnvironment

  public init(platform: String = NativePushRequest.apns, token: String, appID: String,
              environment: NativePushEnvironment) {
    self.platform = platform
    self.token = token
    self.appID = appID
    self.environment = environment
  }

  func body() throws -> Components.Schemas.NativePushRequest {
    try .init(platform: platform, token: token, appId: appID, environment: same(environment))
  }
}

/// `NativePushRegistration`: what a registration answers. It never carries the token.
public struct NativePushRegistration: ReaderAPIAnswer, Sendable, Equatable {
  public var platform: String
  public var appID: String
  public var environment: NativePushEnvironment
  public var registeredAt: Timestamp

  public init(_ answer: Components.Schemas.NativePushRegistration) throws {
    platform = answer.platform.rawValue
    appID = answer.appId
    environment = try same(answer.environment)
    registeredAt = answer.registeredAt
  }
}

/// The answer to `PUT /push/native`.
public struct NativePushRegistrationResult: Sendable, Equatable {
  public var registration: NativePushRegistration
  /// 201: a first registration for this installation. False for 200 (a repeat, a replacement
  /// of the session's earlier token, or a token moved from the same user's other session).
  public var created: Bool
}

/// The closed list of refusals of the push token routes (contract error table).
public enum NativePushRefusal: String, Sendable, Equatable {
  /// 422 `invalid`: the body breaks its schema.
  case invalid
  /// 422 `unsupported_platform`: the platform is not `apns`.
  case unsupportedPlatform = "unsupported_platform"
  /// 422 `invalid_token_shape`: not 64 to 200 lowercase hexadecimal digits.
  case invalidTokenShape = "invalid_token_shape"
}

public extension ReaderAPIError {
  /// For a 422 of the push token routes, which refusal it is; nil for any other error.
  var nativePushRefusal: NativePushRefusal? {
    guard case let .invalidRequest(body) = self, let code = body?.code else { return nil }
    return NativePushRefusal(rawValue: code)
  }
}

/// Conversions the app needs around the push token and the push it receives.
public enum NativePush {
  /// The APNs device token as the contract wants it: lowercase hexadecimal, two digits a byte.
  public static func hex(_ deviceToken: Data) -> String {
    let digits = Array("0123456789abcdef")
    var out = [Character]()
    out.reserveCapacity(deviceToken.count * 2)
    for byte in deviceToken {
      out.append(digits[Int(byte >> 4)])
      out.append(digits[Int(byte & 0x0F)])
    }
    return String(out)
  }

  /// The conversation a received push names. A push is content-free: its payload carries
  /// only a top-level `conversation_id` beside `aps`, and the app fetches the content over
  /// the Reader API. Anything missing, not a string, empty or longer than the 128
  /// characters of an opaque id is nil; nested copies (under `data` or elsewhere) are not
  /// read.
  public static func conversationID(fromPushPayload payload: [AnyHashable: Any]) -> String? {
    guard let id = payload["conversation_id"] as? String, (1...128).contains(id.count) else { return nil }
    return id
  }
}

public extension ReaderAPIClient {
  /// `PUT /push/native`. Needs `capabilities.push_native` `available`; otherwise
  /// `.unsupportedOperation` and no request. 201 or 200 answers the registration; 409
  /// `.conflict` (another user holds the token); 422 `.invalidRequest` with
  /// `nativePushRefusal` naming which refusal.
  func registerNativePush(_ request: NativePushRequest) async throws -> NativePushRegistrationResult {
    try await require(.pushNative, "registerNativePush")
    let body = try request.body()
    return try await write({ $0 }, { client, token -> NativePushRegistrationResult in
      switch try await client.registerNativePush(headers: .init(xCSRFToken: token), body: .json(body)) {
      case let .created(answer): return try NativePushRegistrationResult(registration: .init(answer.body.json), created: true)
      case let .undocumented(status, _): throw ReaderAPIError.unexpectedStatus(status, nil)
      case let other: return try NativePushRegistrationResult(registration: .init(other.ok.body.json), created: false)
      }
    })
  }

  /// `DELETE /push/native` with the body of the registration. 204 whether the token was
  /// removed or not held (unknown, already removed or another user's), so it is idempotent.
  /// The app calls it on sign-out, before `logout()`.
  func deregisterNativePush(_ request: NativePushRequest) async throws {
    try await require(.pushNative, "deregisterNativePush")
    let body = try request.body()
    try await write({ _ in }, { client, token in
      switch try await client.deregisterNativePush(headers: .init(xCSRFToken: token), body: .json(body)) {
      case let .undocumented(status, _): throw ReaderAPIError.unexpectedStatus(status, nil)
      case let other: _ = try other.noContent
      }
    })
  }
}
