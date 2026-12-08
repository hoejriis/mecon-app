// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MECONReaderAPI",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "MECONReaderAPI", targets: ["MECONReaderAPI"])
    ],
    targets: [
        .target(
            name: "MECONReaderAPI",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MECONReaderAPITests",
            dependencies: ["MECONReaderAPI"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
