// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AirHUDCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "AirHUDCore", targets: ["AirHUDCore"])],
    targets: [
        .target(name: "AirHUDCore", path: "Sources/AirHUDCore"),
        .target(name: "G2Wire", path: "ios/Vendor/OpenEvenSDK",
                exclude: ["G2Connection.swift", "PROTOCOL.md", "UPSTREAM_README.md"],
                sources: ["CRC16.swift", "G2Protocol.swift", "EvenHub.swift", "G2Frame.swift"]),
        .testTarget(name: "AirHUDCoreTests", dependencies: ["AirHUDCore", "G2Wire"], path: "Tests/AirHUDCoreTests")
    ]
)
