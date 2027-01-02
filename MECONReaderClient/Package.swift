// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "MECONReaderClient",
  platforms: [.iOS(.v18), .macOS(.v15)],
  products: [
    .library(name: "MECONReaderClient", targets: ["MECONReaderClient"]),
    .library(name: "MECONCoverageClient", targets: ["MECONCoverageClient"])
  ],
  dependencies: [
    .package(url: "https://github.com/apple/swift-openapi-runtime", exact: "1.13.4")
  ],
  targets: [
    .target(
      name: "MECONReaderClient",
      dependencies: [.product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")],
      swiftSettings: [.swiftLanguageMode(.v6)]
    ),
    // A module of its own: every generated client names its types `Client`, `Components` and `Operations`.
    .target(
      name: "MECONCoverageClient",
      dependencies: [.product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")],
      swiftSettings: [.swiftLanguageMode(.v6)]
    ),
    .testTarget(
      name: "MECONReaderClientTests",
      dependencies: ["MECONReaderClient", "MECONCoverageClient"],
      swiftSettings: [.swiftLanguageMode(.v6)]
    ),
  ]
)
