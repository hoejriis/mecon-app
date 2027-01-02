# Development Documentation

This guide provides information for developers who want to contribute to this project. It is inherited from MeshCore One and adjusted where this repository differs: the app identity, bundle identifiers and project names (`MC1`) are still upstream's in the code, so they appear unchanged in commands below.

## Getting Started

### Prerequisites

- **Xcode 27** (`xcodeVersion` in `project.yml`; CI uses it on the forge's own `xcode-27` Mac runner), selected as the active developer directory, and [Homebrew](https://brew.sh).
- **Swift 6.2** language mode (`SWIFT_VERSION` in `project.yml`).
- **GNU Make 3.82 or newer** (`make`): the system make on macOS is older and the `Makefile` refuses it.
- **XcodeGen** (project generation) and **SwiftGen** (localization code).
- **SwiftLint** and **SwiftFormat**: needed by `make lint` and `make check`. CI uses the SwiftFormat version that `ci.yml` pins, so another version can format differently.
- **xcsift**: required by `make test-app` (and so by `make test` and `make check`), which pipes `xcodebuild` through it.

### Project Setup

```bash
git clone https://git.deimos.dk/hoejriis/mecon-app.git
cd mecon-app
brew install make xcodegen swiftgen swiftlint swiftformat xcsift
# Homebrew installs GNU Make as gmake. This also makes plain `make` mean it, in this shell.
export PATH="$(brew --prefix make)/libexec/gnubin:$PATH"
gmake generate        # writes MC1.xcodeproj, and a gitignored dev.yml for your Apple team ID
gmake test-packages   # MeshCore and MC1Services package tests on the macOS host
```

The app suite defaults to the simulator `iPhone 17e` with `OS=27.2`. If you have another one, name it:

```bash
gmake test-app SIM="platform=iOS Simulator,name=<device>,OS=<version>"
```

> **Note:** Do not edit `MC1.xcodeproj` directly: it is generated from `project.yml` and will be overwritten. Make project configuration changes in `project.yml` and regenerate. Then open `MC1.xcodeproj`.

## Building the Project

The project uses a modular structure with Swift Packages, the app target and a widget extension:

- [`MeshCore`](../MeshCore/README.md): The protocol framework.
- `MC1Services`: The business logic framework.
- `MC1`: The main iOS application (`MC1/`; display name MeshContinuum).
- `MC1Widgets`: The widget extension: a Live Activity for the mesh status (`MeshStatusLiveActivity`) and a Control Center or Action button control that opens the app (`MC1RadioControl`). `Shared/` holds the code it shares with the app.
- [`MECONReaderAPI`](../MECONReaderAPI/README.md): The client package for the Backend Reader API.
- [`MECONReaderClient`](../MECONReaderClient/README.md): The clients generated from the vendored Backend contracts. `MECONReaderClient/generate.sh` writes them (and `MECONReaderAPI/REFERENCE.md`), and `generate.sh --check` verifies the committed files; never edit them by hand.

### Command Line Build

```bash
xcodebuild -project MC1.xcodeproj \
  -scheme MC1 \
  -destination "platform=iOS Simulator,name=iPhone 17e,OS=27.2" \
  build
```

### Using xcsift

xcsift transforms verbose Xcode output into concise, structured JSON:

```bash
# Basic build with JSON output
xcodebuild build 2>&1 | xcsift

# Show detailed warnings
xcodebuild build 2>&1 | xcsift --warnings

# Quiet mode (suppress output on success)
xcodebuild build 2>&1 | xcsift --quiet

# Treat warnings as errors
xcodebuild build 2>&1 | xcsift --Werror

# Code coverage summary
xcodebuild test -enableCodeCoverage YES 2>&1 | xcsift --coverage
```

## Testing Strategy

MeshCore One emphasizes comprehensive testing at all layers.

### Unit Tests

- **MeshCoreTests**: Tests packet building, parsing, LPP decoding, and session state.
- **MC1ServicesTests**: Tests business logic services, actor isolation, and persistence.
- **MC1Tests**: Tests app state and view models.

### Running Tests

Prefer the `make` targets: they regenerate the project, pin the simulator, and take a per-simulator lock so concurrent sessions serialize instead of hanging.

```bash
# Package suites on the macOS host
make test-meshcore
make test-services

# Full app suite on an iOS 27 simulator (iPhone 17e)
make test-app

# Everything above
make test
```

The `Makefile` default for the app suite is `iPhone 17e, OS=27.2`; override `SIM` for a simulator you have installed. `scripts/test-app-ci.py`, which CI uses, pins `iPhone 17e, OS=27.0`. To invoke `xcodebuild` directly (for a single suite, bypassing the make lock):

```bash
# Run the app suite on an iOS 27 simulator
xcodebuild test -project MC1.xcodeproj \
  -scheme MC1 \
  -destination "platform=iOS Simulator,name=iPhone 17e,OS=27.2"

# With xcsift for concise output
xcodebuild test 2>&1 | xcsift

# With code coverage
xcodebuild test -enableCodeCoverage YES 2>&1 | xcsift --coverage
```

The full app suite runs in CI as part of `ci / gate` on an approved pull request head, or on every head of a pull request labelled `full-ci` (see [Testing](Testing.md)). The standalone `MECONReaderAPI` package has its own tests (`swift test --package-path MECONReaderAPI`), run by the `reader-*` jobs of `.github/workflows/ci.yml`; see its README. `make check` runs the host-capable CI jobs (lint, script tests, package tests and the app suite) in CI's order.

### Test Infrastructure

#### MockTransport

For testing without physical hardware:

```swift
let mock = MockTransport()
let session = MeshCoreSession(transport: mock)

// Simulate device response
await mock.simulateReceive(testPacket)

// Helper methods for common responses
await mock.simulateOK()
await mock.simulateError(code: 0x01)

// Verify sent data (sentData is an array)
let sent = await mock.sentData
#expect(sent.count > 0)
#expect(sent.last == expectedPacket)

// Clear sent data history
await mock.clearSentData()
```

#### MockPersistenceStore

For testing services without SwiftData:

```swift
let mockStore = MockPersistenceStore()
let service = MessageService(session: session, dataStore: mockStore, contactService: nil)

// Verify persistence calls
#expect(mockStore.savedMessages.count == 1)
```

### Swift Testing Framework

We use the modern **Swift Testing** framework (`@Test`, `@Suite`, `#expect`) for all new tests:

```swift
@Suite("MessageService Tests")
struct MessageServiceTests {
    @Test("Send message creates pending message")
    func sendMessageCreatesAck() async throws {
        let service = MessageService(...)
        let message = try await service.sendDirectMessage(text: "Hello", to: contact)

        #expect(message.status == .pending)
    }
}
```

## Coding Standards & Conventions

### Swift 6 Concurrency

- **Strict Concurrency**: The project is compiled with `SWIFT_STRICT_CONCURRENCY: complete`.
- **Actor Isolation**: Use actors for shared state and services.
- **MainActor**: All UI-related code must be isolated to the `@MainActor`.
- **Sendable**: Ensure all data types passed between actors conform to `Sendable`.

### Naming Conventions

- **Services**: Suffix with `Service` (e.g., `MessageService`).
- **Data Objects**: Suffix with `DTO` when used for cross-boundary data transfer (e.g., `MessageDTO`).
- **Persistence**: Use `PersistenceStore` (alias: `DataStore`) for data access.
- **ViewModels**: Suffix with `ViewModel` (e.g., `ChatViewModel`).

### SwiftUI Conventions

- Use `@Observable` classes, not `ObservableObject`.
- Use `foregroundStyle()` not `foregroundColor()`.
- Use `NavigationStack` not `NavigationView`.
- Use `Tab` API not `tabItem()`.
- Prefer `Button` over `onTapGesture()`.

### Persistence

- **SwiftData**: All persistence should use SwiftData models defined in `MC1Services`.
- **No Direct Store Access**: Services should interact with data via the `PersistenceStore` actor.

### Service Concurrency Shape

Services are `actor`s by default. Use a `@MainActor class` only when wrapping a framework that requires the main thread, and add `@Observable` only when views observe the type directly.

### Error Types

A service's error enum is declared either inline at the top of the owning service file (`ChannelServiceError`, `ContactServiceError`) or in its own file under `Errors/` (`SettingsServiceError`, `RemoteNodeError`). The `Errors/` directory also holds retroactive conformances (e.g. `MeshCoreError+LocalizedError`) and error types shared across layers (`ConnectionError`, `BLEError`).

### Dependency Injection

Pass dependencies through the initializer. Use setter injection (a mutable property assigned after construction) only to break a reference cycle between two services.

## Linting and Formatting

### SwiftLint

The project uses [SwiftLint](https://github.com/realm/SwiftLint) for style enforcement, configured via `.swiftlint.yml` at the repo root.

```bash
# Check for violations
swiftlint lint

# Auto-fix trivial violations (trailing whitespace, etc.)
swiftlint --fix
```

The configuration sets thresholds slightly above current codebase maximums. These will be tightened incrementally. Rules that overlap with planned refactoring work (e.g., `file_length`, `type_body_length`) are disabled until that work lands.

If SwiftLint is not installed: `brew install swiftlint`

Lint also runs on Linux: CI runs SwiftLint and SwiftFormat there, and `swiftlint lint --strict` and `swiftformat --lint --strict .` work the same on a Linux machine with both tools installed.

### Pre-Commit Workflow

Before committing:

```bash
git add -A   # make lint fails on any unstaged change (its generated-code check)
make lint    # SwiftLint --strict, SwiftFormat and the generated-code check
make check   # lint, script tests, package tests and the app suite, as CI orders them
```

## Documentation (DocC)

The project uses DocC for inline documentation. All public APIs should be documented using standard Swift documentation comments.

To generate the documentation site:

```bash
xcodebuild docbuild -scheme MeshCore
```

## Project Dependencies

### Emojibase

The project integrates [Emojibase](https://github.com/matrix-org/emojibase-bindings) for emoji picker data. This dependency is configured in `project.yml`:

```yaml
packages:
  Emojibase:
    url: https://github.com/matrix-org/emojibase-bindings
    from: "1.5.0"
```

### AccessorySetupKit

For iOS 18+ device pairing, the project uses AccessorySetupKit. The `AccessorySetupKitService` in MC1Services handles the pairing flow.

The Info.plist keys it needs (`NSAccessorySetupKitSupports`, `NSAccessorySetupBluetoothServices`) are set in `project.yml`.

### iOS 18+ Features

The inherited MeshCore One code leverages several modern iOS 18+ APIs and frameworks:

**AccessorySetupKit**:
- Native device discovery and pairing interface
- User-friendly pairing experience (no manual Bluetooth device selection)
- Automatic permission handling during pairing flow

**Advanced SwiftUI APIs**:
- `@Observable` macro for modern observation pattern
- `NavigationStack` for programmatic navigation
- `Tab` API for tab bar configuration
- Modern layout APIs (`containerRelativeFrame`, `visualEffect`)

**Swift 6 Concurrency**:
- Strict concurrency model for thread safety
- Actor-based services for data isolation
- Sendable protocol for cross-boundary data transfer

**SwiftData**:
- Declarative persistence layer
- Automatic migration support
- Type-safe data models

### Bluetooth Requirements

The app requires Bluetooth and location permissions and background modes. The permission texts and `UIBackgroundModes` are in `project.yml`, under the `MC1` target's settings, with the plists `MC1/Info.plist` and `MC1/Info-Debug.plist`.

## BLE Transport Architecture

- **MeshCore/Sources/MeshCore/Transport/MeshTransport.swift**: Transport protocol the BLE stack plugs into
- **MC1Services/Sources/MC1Services/Transport/iOSBLETransport.swift**: iOS BLE transport with CoreBluetooth integration
- **MC1Services/Sources/MC1Services/Transport/BLEStateMachine.swift**: Connection state management
- **MC1Services/Sources/MC1Services/Services/AccessorySetupKitService.swift**: iOS 18+ pairing flow

### WiFi Transport

MeshCore One also supports WiFi transport for MeshCore firmware devices:

- **MeshCore/Sources/MeshCore/Transport/WiFiTransport.swift**: TCP transport (Network.framework) that conforms to `MeshTransport`
- **Connection Type**: Automatic detection based on device capability

**Testing WiFi Transport**:

```bash
# WiFi transport testing requires a MeshCore device with WiFi capability
# Connect to device's WiFi hotspot
# Use same connection flow as BLE - ConnectionManager handles both transports

# Debug WiFi connection
# Add debug logging to track connection lifecycle:
logger.info("Connecting to WiFi transport", metadata: ["ip": deviceIP])
```

**WiFi vs BLE**:

| Aspect | BLE | WiFi |
|---------|------|-------|
| Range | Short (~10-50m) | Long (~100-300m) |
| Power Consumption | Low | Medium |
| Setup | AccessorySetupKit (iOS 18+) | Manual hotspot connection |
| Throughput | Lower (~250 bytes/sec) | Higher (~1KB/sec) |
| Use Case | Mobile devices, battery-powered | Fixed installations, repeaters |

---

## iPad Testing

When developing or testing on iPad, consider the following:

### Split-View Testing

The iPad interface uses split-view navigation:

- **Test Both Panels**: Ensure list and detail panels work independently
- **Test Navigation**: Verify both panels maintain their own navigation stacks
- **Test State Changes**: Ensure updates in one panel don't disrupt the other
- **Test Orientation**: Verify layout adjusts correctly between portrait/landscape

### Testing Workflow

```bash
# Build for iPad Simulator
xcodebuild test \
  -project MC1.xcodeproj \
  -scheme MC1 \
  -destination "platform=iOS Simulator,name=iPad Pro (13-inch)"

# Test on physical iPad (requires development team)
xcodebuild test \
  -destination 'platform=iOS,name=My iPad'
```

### iPad-Specific Considerations

- **Larger Screens**: Test with various iPad screen sizes (11", 12.9", 13")
- **Keyboard Support**: Test keyboard shortcuts and hardware keyboard interaction
- **Window Management**: Test Stage Manager and multiple windows (if applicable)
- **Accessibility**: Test with iPad accessibility features (Dynamic Type, VoiceOver)

### Responsive Design Testing

```swift
// Test different size classes with the #Preview macro
#Preview("iPhone Portrait") {
    MyView()
        .previewInterfaceOrientation(.portrait)
}

#Preview("iPad Portrait", traits: .fixedLayout(width: 1024, height: 1366)) {
    MyView()
        .previewInterfaceOrientation(.portrait)
}

#Preview("iPad Landscape", traits: .fixedLayout(width: 1366, height: 1024)) {
    MyView()
        .previewInterfaceOrientation(.landscapeLeft)
}
```

## Testing Diagnostic Tools

When working on diagnostic features (Line of Sight, Trace Path, RX Log), keep these considerations in mind:

### Line of Sight Tool

**Testing without internet**:
- Elevation service uses Open-Meteo API (requires internet for first fetch)
- Mock elevation data for offline testing
- Test with cached elevation data after initial fetch

**Testing terrain analysis**:
- Test with known obstructed paths (verify red clearance status)
- Test with clear paths (verify green clearance status)
- Verify Fresnel zone calculations with different frequencies
- Test edge cases (very short paths, very long paths)

### Trace Path Tool

**Testing path discovery**:
- Mock network topology for repeatable tests
- Test with single-hop and multi-hop paths
- Test with no available paths (verify error handling)
- Test saved path persistence and retrieval

### RX Log Viewer

**Testing packet capture**:
- Test with MockTransport to simulate various packet types
- Verify real-time updates in SwiftUI
- Test filtering by packet type, source, destination
- Test log export functionality

### Debug Logging Infrastructure

**Testing PersistentLogger**:
- Verify SwiftData persistence
- Test automatic cleanup of old logs
- Verify log redaction (sensitive data masking)
- Test log export with time range filtering

**Testing DebugLogBuffer**:
- Test circular buffer behavior (overflow handling)
- Verify thread safety of concurrent log writes
- Test memory usage with high log volume

---

## Further Reading

- [Architecture Overview](ARCHITECTURE.md)

The upstream project's separate API and guide pages (MeshCore and MC1Services API references, BLE, WiFi, diagnostics and iPad layout guides) are not part of this repository; the MeshCore library's DocC articles are under `MeshCore/Sources/MeshCore/MeshCore.docc/`.
