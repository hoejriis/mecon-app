import Foundation
@testable import MECONReaderClient
import Testing

/// Every example of the contract, through the generated type of the schema it is an example of: it decodes, and what is encoded again has
/// every member and value of the example. A member the generated type does not know would be missing here.
struct FixtureTests {
  private typealias Schemas = Components.Schemas

  private static let types: [String: any(Codable & SendableMetatype).Type] = [
    "assignment-offers": Schemas.AssignmentOfferList.self,
    "channel-catalogue": Schemas.ChannelCatalogue.self,
    "channel-invite": Schemas.ChannelInvite.self,
    "channels-list": Schemas.ChannelList.self,
    "channels-list-no-hash": Schemas.ChannelList.self,
    "contact-write-queued": Schemas.ContactWrite.self,
    "conversation-one": Schemas.Conversation.self,
    "conversations-merged-pair": Schemas.ConversationList.self,
    "coverage-consent": Schemas.CoverageConsent.self,
    "coverage-credential-issued": Schemas.IssuedCoverageCredential.self,
    "coverage-sources": Schemas.CoverageSourceList.self,
    "device-write-failed": Schemas.DeviceWrite.self,
    "devices-empty": Schemas.DeviceList.self,
    "devices-one": Schemas.DeviceList.self,
    "error-401": Schemas._Error.self,
    "error-403": Schemas._Error.self,
    "error-404-conversation": Schemas._Error.self,
    "error-410-events": Schemas._Error.self,
    "event-session-revoked": Schemas.EventEnvelope.self,
    "health": Schemas.Health.self,
    "lease-issued": Schemas.LeaseIssued.self,
    "lease-keys": Schemas.LeaseKeyList.self,
    "local-send-record": Schemas.LocalSendRecord.self,
    "login-approved": Schemas.LoginState.self,
    "login-delivered": Schemas.LoginState.self,
    "login-expired": Schemas.LoginState.self,
    "login-pending": Schemas.LoginState.self,
    "login-started": Schemas.LoginStarted.self,
    "messages-channel-null-identity": Schemas.MessageList.self,
    "native-push-registration": Schemas.NativePushRegistration.self,
    "push-key": Schemas.PushKey.self,
    "push-subscription": Schemas.PushSubscription.self,
    "send-attempt-device-unknown": Schemas.SendAttempt.self,
    "send-attempt-relayed": Schemas.SendAttempt.self,
    "send-attempt-unsupported-transmitted": Schemas.SendAttempt.self,
    "send-options": Schemas.SendOptions.self,
    "send-options-relay": Schemas.SendOptions.self,
    "send-refusal-over-budget": Schemas.SendRefusal.self,
    "session-agent-token": Schemas.Session.self,
    "session-device-user": Schemas.Session.self,
    "session-no-devices": Schemas.Session.self,
  ]

  private static let directory = URL(filePath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "MECONReaderAPI/Contract/reader-api-v1/fixtures")

  private static func names() throws -> [String] {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent }.sorted()
  }

  @Test func `every example has its schema here`() throws {
    #expect(try Self.names() == Self.types.keys.sorted())
  }

  @Test(arguments: types.keys.sorted()) func `an example decodes and encodes with nothing lost`(name: String) throws {
    let data = try Data(contentsOf: Self.directory.appending(path: name + ".json"))
    let type = try #require(Self.types[name])
    #expect(try Self.again(type, data) == Self.plain(data))
  }

  /// A null that is not written again was read as an absent member, so an answer without it would pass too.
  @Test func `only a member that may be absent loses its null`() throws {
    var lost: Set<String> = []
    for (name, type) in Self.types {
      let data = try Data(contentsOf: Self.directory.appending(path: name + ".json"))
      let again = try JSONEncoder().encode(Self.decoded(type, data))
      try lost.formUnion(Self.nulls(data).subtracting(Self.nulls(again)))
    }
    #expect(lost.sorted() == [
      "/contact/label", "/items/attempt_id", "/items/hash", "/items/sender_label", "/resource_id",
      "/status_evidence/acked_at", "/status_evidence/detail", "/status_evidence/first_transmitted_at"
    ])
  }

  private static func decoded(_ type: any (Codable & SendableMetatype).Type, _ data: Data) throws -> any Codable {
    try JSONDecoder().decode(type, from: data)
  }

  /// The null members, each by its path without the array indices.
  private static func nulls(_ data: Data) throws -> Set<String> {
    func walk(_ value: Any, _ path: String) -> [String] {
      switch value {
      case let object as [String: Any]: object.flatMap { walk($0.value, path + "/" + $0.key) }
      case let array as [Any]: array.flatMap { walk($0, path) }
      default: value is NSNull ? [path] : []
      }
    }
    return try Set(walk(JSONSerialization.jsonObject(with: data), ""))
  }

  private static func again(_ type: (some Codable).Type, _ data: Data) throws -> NSObject {
    let encoded = try JSONEncoder().encode(JSONDecoder().decode(type, from: data))
    // A time is written with fractional seconds; the examples have whole ones, without.
    return try plain(Data(String(decoding: encoded, as: UTF8.self).replacing(".000Z\"", with: "Z\"").utf8))
  }

  /// The JSON as Foundation objects, without its null members: a generated optional leaves a null out.
  private static func plain(_ data: Data) throws -> NSObject {
    func strip(_ value: Any) throws -> NSObject {
      switch value {
      case let object as [String: Any]: try object.filter { !($0.value is NSNull) }.mapValues(strip) as NSDictionary
      case let array as [Any]: try array.map(strip) as NSArray
      default: try #require(value as? NSObject)
      }
    }
    return try strip(JSONSerialization.jsonObject(with: data))
  }
}
