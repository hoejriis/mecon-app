#if os(macOS)
  import Foundation
  @testable import MC1Services
  import MeshCore
  import Testing

  /// The app's connection stack against `scripts/fake_companion.py`: a real TCP socket, pairing
  /// and sync, one direct message, its acknowledgement and an injected direct and channel reply.
  /// macOS only, because it starts the fake as a child process. It reads `DebugLogBuffer.shared`,
  /// which every `ServiceContainer` replaces, so CI runs it in a `swift test` of its own.
  @Suite("Fake companion end to end", .serialized)
  @MainActor
  struct FakeCompanionEndToEndTests {
    @Test(.timeLimit(.minutes(2)))
    func `a sent message is acknowledged and answered, and the debug log shows both`() async throws {
      let fake = try FakeCompanionProcess()
      defer { fake.stop() }

      let defaultsName = "test.fake-companion.\(UUID())"
      let defaults = try #require(UserDefaults(suiteName: defaultsName))
      let logKey = AppStorageKey.collectDebugLogs.rawValue
      let collected = UserDefaults.standard.object(forKey: logKey)
      let previousBuffer = DebugLogBuffer.shared
      DebugLogBuffer.enableCollection()
      defer {
        UserDefaults.standard.set(collected, forKey: logKey)
        DebugLogBuffer.shared = previousBuffer
        UserDefaults().removePersistentDomain(forName: defaultsName)
      }

      let manager = try ConnectionManager(
        modelContainer: PersistenceStore.createContainer(inMemory: true), defaults: defaults
      )
      // A thrown expectation must still disconnect, and `defer` cannot await.
      let outcome: Result<Void, any Error>
      do {
        try await exchangeMessages(manager, with: fake)
        outcome = .success(())
      } catch {
        outcome = .failure(error)
      }
      _ = await manager.disconnect(reason: .userInitiated)
      await manager.retirementTask?.value
      await manager.metadataCommitTask?.value
      try outcome.get()
    }

    private func exchangeMessages(_ manager: ConnectionManager, with fake: FakeCompanionProcess) async throws {
      _ = try await manager.connectViaWiFi(host: "127.0.0.1", port: fake.port, forceFullSync: true)
      let services = try #require(manager.services)
      let radioID = try #require(manager.connectedDevice?.radioID)
      let store = manager.persistenceStore

      let contacts = try await eventually { try await store.fetchContacts(radioID: radioID).count == 2 ? try await store.fetchContacts(radioID: radioID) : nil }
      let bob = try #require(contacts.first { $0.name == "Bob" })

      let sent = try await services.messageService.sendDirectMessage(text: "ping from the test", to: bob)
      try await eventually { try await store.fetchMessage(id: sent.id)?.status == .delivered ? true : nil }

      #expect(try fake.command(["cmd": "direct", "from": "Bob", "text": "pong from Bob"]))
      try await eventually {
        try await store.fetchMessages(contactID: bob.id).contains { $0.text == "pong from Bob" } ? true : nil
      }
      #expect(try fake.command(["cmd": "channel", "channel": 0, "from": "Alice", "text": "hello channel"]))
      try await eventually {
        try await store.fetchMessages(radioID: radioID, channelIndex: 0).contains { $0.text == "hello channel" } ? true : nil
      }

      let expected = [
        "Acknowledgement received from the radio",
        "Direct message received from the radio",
        "Channel message received from the radio"
      ]
      let log = try await eventually {
        await DebugLogBuffer.shared?.flush()
        let lines = try await store.fetchDebugLogEntries(since: .distantPast, limit: 5000).map(\.message)
        return expected.allSatisfy(lines.contains) ? lines : nil
      }
      #expect(!log.contains { $0.contains("pong from Bob") || $0.contains("hello channel") })
    }

    /// Polls until `probe` returns a value, for at most 20 s.
    @discardableResult
    private func eventually<T>(
      _ probe: () async throws -> T?, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> T {
      let deadline = ContinuousClock.now.advanced(by: .seconds(20))
      while ContinuousClock.now < deadline {
        if let value = try await probe() { return value }
        try await Task.sleep(for: .milliseconds(50))
      }
      return try #require(try await probe(), sourceLocation: sourceLocation)
    }
  }

  /// `scripts/fake_companion.py` on two free loopback ports.
  private final class FakeCompanionProcess {
    /// Bounds each wait for the fake; its alarm is only the backstop for a killed test process.
    private static let readTimeout: Duration = .seconds(5)

    let port: UInt16
    private let controlPort: UInt16
    private let process = Process()

    init() throws {
      var root = URL(filePath: #filePath)
      for _ in 0..<4 {
        root.deleteLastPathComponent()
      }
      let output = Pipe()
      process.executableURL = URL(filePath: "/usr/bin/env")
      // `alarm` ends the fake by itself if the test process is killed before `stop()`.
      process.arguments = [
        "perl", "-e", "alarm shift; exec @ARGV", "150",
        "python3", root.appending(path: "scripts/fake_companion.py").path(percentEncoded: false),
        "--port", "0"
      ]
      process.standardOutput = output
      process.standardError = FileHandle.nullDevice
      try process.run()
      do {
        (port, controlPort) = try Self.readPorts(from: output.fileHandleForReading.fileDescriptor)
      } catch {
        process.terminate()
        throw error
      }
    }

    /// The two ports on the fake's first line of output.
    private static func readPorts(from descriptor: Int32) throws -> (UInt16, UInt16) {
      let deadline = ContinuousClock.now.advanced(by: readTimeout)
      var line = Data()
      while !line.contains(UInt8(ascii: "\n")) {
        let data = try receive(from: descriptor, before: deadline)
        if data.isEmpty { break }
        line.append(data)
      }
      let words = String(decoding: line, as: UTF8.self).split(whereSeparator: \.isWhitespace)
      guard words.count == 3, let port = UInt16(words[1]), let controlPort = UInt16(words[2]) else {
        throw CocoaError(.executableLoad)
      }
      return (port, controlPort)
    }

    /// The next bytes of a pipe or socket, empty at its end. Throws when none arrive in time.
    private static func receive(from descriptor: Int32, before deadline: ContinuousClock.Instant) throws -> Data {
      let left = ContinuousClock.now.duration(to: deadline)
      let milliseconds = max(0, left.components.seconds * 1000 + left.components.attoseconds / 1_000_000_000_000_000)
      var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
      guard poll(&waiting, 1, Int32(milliseconds)) > 0 else { throw POSIXError(.ETIMEDOUT) }
      var bytes = [UInt8](repeating: 0, count: 4096)
      let count = read(descriptor, &bytes, bytes.count)
      guard count >= 0 else { throw POSIXError(.EIO) }
      return Data(bytes.prefix(count))
    }

    /// Sends one control command and returns whether the fake accepted it.
    func command(_ request: [String: Any]) throws -> Bool {
      let descriptor = socket(AF_INET, SOCK_STREAM, 0)
      guard descriptor >= 0 else { throw POSIXError(.ENOTSOCK) }
      let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
      defer { close(descriptor) }
      var address = sockaddr_in()
      address.sin_family = sa_family_t(AF_INET)
      address.sin_port = controlPort.bigEndian
      address.sin_addr.s_addr = inet_addr("127.0.0.1")
      let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
      try handle.write(contentsOf: JSONSerialization.data(withJSONObject: request) + Data("\n".utf8))
      shutdown(descriptor, SHUT_WR)
      let deadline = ContinuousClock.now.advanced(by: Self.readTimeout)
      var reply = Data()
      while case let data = try Self.receive(from: descriptor, before: deadline), !data.isEmpty {
        reply.append(data)
      }
      let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
      return object?["ok"] as? Bool == true
    }

    func stop() {
      process.terminate()
      process.waitUntilExit()
    }
  }
#endif
