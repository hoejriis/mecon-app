// swift-tools-version: 6.0
import PackageDescription

/// The tools that write ../Sources/MECONReaderClient/Generated and ../../MECONReaderAPI/REFERENCE.md. A package of its own, so nothing that uses the client builds the generator.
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
    .executableTarget(name: "WriteReference", dependencies: ["Reference"]),
    .target(name: "Reference", dependencies: ["Yams"]),
    .testTarget(name: "AdaptationTests", dependencies: ["Adaptation"]),
    .testTarget(name: "ReferenceTests", dependencies: ["Reference"])
  ]
)
