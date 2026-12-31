// swift-tools-version: 6.0
import PackageDescription

/// The tools that write ../Sources/MECONReaderClient/Generated. A package of its own, so nothing that uses the client builds the generator.
let package = Package(
  name: "MECONReaderClientGenerator",
  platforms: [.macOS(.v15)],
  dependencies: [
    .package(url: "https://github.com/apple/swift-openapi-generator", exact: "1.14.4"),
    .package(url: "https://github.com/jpsim/Yams", from: "6.0.0"),
  ],
  targets: [
    .executableTarget(name: "PrepareContract", dependencies: ["Adaptation"]),
    .target(name: "Adaptation", dependencies: ["Yams"]),
    .testTarget(name: "AdaptationTests", dependencies: ["Adaptation"]),
  ]
)
