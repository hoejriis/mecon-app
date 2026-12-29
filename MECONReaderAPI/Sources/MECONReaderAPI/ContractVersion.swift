/// The Reader API contract this package is built against: `info.version` of the vendored
/// `Contract/reader-api-v1/openapi.yaml`, which is not part of the built library.
/// `ContractVersionTests` fails when the two differ, so a contract sync updates this too.
public enum ReaderContract {
  public static let version = "1.0.0-draft.28"
}
