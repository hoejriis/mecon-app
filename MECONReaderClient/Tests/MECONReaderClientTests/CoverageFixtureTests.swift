import Foundation
import MECONCoverageClient
import Testing

/// The coverage ingestion contract's examples of what the native upload sends and is answered, through their generated types.
struct CoverageFixtureTests {
  private typealias Schemas = Components.Schemas

  private static let types: [String: any(Codable & SendableMetatype).Type] = [
    "error-401": Schemas._Error.self,
    "error-403": Schemas._Error.self,
    "error-410-cursor-expired": Schemas._Error.self,
    "error-413": Schemas._Error.self,
    "error-429": Schemas._Error.self,
    "native-request": Schemas.NativeUploadRequest.self,
    "native-response": Schemas.UploadResult.self,
    "native-response-partial": Schemas.UploadResult.self,
  ]

  private static let directory = URL(filePath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "MECONReaderAPI/Contract/coverage-ingestion-v1/fixtures")

  @Test func `every example of the generated part has its schema here`() throws {
    let names = try FileManager.default.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent }
      .filter { !$0.hasPrefix("adapter-") && !$0.hasPrefix("federation-") }
    #expect(names.sorted() == Self.types.keys.sorted())
  }

  @Test(arguments: types.keys.sorted()) func `an example decodes and encodes with nothing lost`(name: String) throws {
    let data = try Data(contentsOf: Self.directory.appending(path: name + ".json"))
    let type = try #require(Self.types[name])
    let again = try Self.again(type, data)
    let wanted = try #require(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    #expect(try JSONSerialization.jsonObject(with: again) as? NSDictionary == wanted)
  }

  private static func again(_ type: (some Codable).Type, _ data: Data) throws -> Data {
    try JSONEncoder().encode(JSONDecoder().decode(type, from: data))
  }
}
