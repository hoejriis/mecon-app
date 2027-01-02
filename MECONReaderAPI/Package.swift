// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "MECONReaderAPI",
  platforms: [.iOS(.v18), .macOS(.v15)],
  products: [
    .library(name: "MECONReaderAPI", targets: ["MECONReaderAPI"])
  ],
  dependencies: [
    // swift-crypto stands in for CryptoKit on Linux, where the reader journeys run. Apple builds use CryptoKit and do not link it.
    // The same version as MeshCore's.
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.0.0"),
    // The generated client, and the runtime it was generated for.
    .package(path: "../MECONReaderClient"),
    .package(url: "https://github.com/apple/swift-openapi-runtime", exact: "1.13.4")
  ],
  targets: [
    .target(
      name: "MECONReaderAPI",
      dependencies: [
        .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
        "MECONReaderClient",
        .product(name: "MECONCoverageClient", package: "MECONReaderClient"),
        .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")
      ],
      swiftSettings: [.swiftLanguageMode(.v6)]
    ),
    .testTarget(
      name: "MECONReaderAPITests",
      dependencies: ["MECONReaderAPI"],
      swiftSettings: [.swiftLanguageMode(.v6)]
    ),
  ]
)
