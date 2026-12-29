import Foundation
import MECONReaderAPI

/// Makes the one `CoverageUploadController` on first use, so an app that never turns coverage on never creates the
/// outbox file or the sealing key. Every call goes to that controller.
actor CoverageUploadHub {
  private let makeController: @Sendable () async throws -> CoverageUploadController
  private var controllerTask: Task<CoverageUploadController, Error>?

  init(makeController: @escaping @Sendable () async throws -> CoverageUploadController) {
    self.makeController = makeController
  }

  /// The production controller: a sealed outbox in Application Support, the sealing key in the Keychain, the
  /// Backend the user signed in to as the only endpoint, and the signed-in account's credential (none when signed out).
  static func live(
    defaults: UserDefaults, consentStore: any CoverageConsentStore,
    credentials: any CoverageCredentialProvider = UnavailableCoverageCredentialProvider()
  ) -> CoverageUploadHub {
    // Read now; `refresh` on the page keeps the controller's endpoints current afterwards.
    let endpoints = backendEndpoints(defaults: defaults)
    return CoverageUploadHub {
      let keyStore = CoverageItemKeyStore(item: KeychainCoverageSecretItem())
      guard let sealer = try AESGCMCoverageSealer(keyData: keyStore.loadOrCreateKey()) else {
        throw CoverageKeyStoreError.storeFailed(operation: "key", status: 0)
      }
      let directory = try FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
      ).appendingPathComponent("Coverage", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let outbox = try await CoverageOutbox(
        storage: FileCoverageOutboxStorage(url: directory.appendingPathComponent("outbox.sealed")), sealer: sealer, keyStore: keyStore
      )
      return CoverageUploadController(
        outbox: outbox, transport: LoggingCoverageTransport(inner: URLSessionCoverageTransport()), credentials: credentials, consentStore: consentStore,
        configuration: CoverageUploaderConfiguration(endpoints: endpoints)
      )
    }
  }

  /// The Backend endpoint the user configured, if any.
  static func backendEndpoints(defaults: UserDefaults) -> [URL] {
    guard let url = (try? UserDefaultsEndpointStore(defaults: defaults).load()) ?? nil else { return [] }
    return [url]
  }

  func record(_ observation: CoverageObservation) async throws -> CoverageRecordResult {
    try await controller().record(observation)
  }

  func grantConsent() async throws {
    try await controller().grantConsent()
  }

  func withdrawConsent() async throws {
    try await controller().withdrawConsent()
  }

  func updateEndpoints(_ endpoints: [URL]) async {
    guard let controller = try? await controller() else { return }
    await controller.updateEndpoints(endpoints)
  }

  func flushNow() async {
    guard let controller = try? await controller() else { return }
    MeconLog.coverage.info("coverage flush requested")
    do {
      let result = try await controller.flushNow()
      MeconLog.coverage.info("coverage flush result=\(LoggingCoverageTransport.describe(result))")
    } catch {
      MeconLog.coverage.error("coverage flush failed \(MeconLog.describe(error))")
    }
  }

  /// Nil when the controller cannot be made (the outbox or its key could not be opened).
  func status() async -> CoverageUploadStatus? {
    guard let controller = try? await controller() else { return nil }
    return await controller.status()
  }

  private func controller() async throws -> CoverageUploadController {
    if let controllerTask { return try await controllerTask.value }
    let task = Task { try await makeController() }
    controllerTask = task
    do {
      return try await task.value
    } catch {
      // A failed start is tried again on the next call.
      controllerTask = nil
      throw error
    }
  }
}
