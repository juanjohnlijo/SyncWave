// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Unison",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Unison", targets: ["Unison"]),
        .executable(name: "unison-cli", targets: ["unison-cli"]),
    ],
    targets: [
        // Real-time render path (C, no Swift runtime on audio threads)
        .target(name: "SyncCore", cSettings: [.unsafeFlags(["-O3", "-ffast-math"])]),
        // Device management, decoding, calibration, sync control (no UI)
        .target(name: "UnisonEngine", dependencies: ["SyncCore"]),
        // SwiftUI desktop app
        .executableTarget(name: "Unison", dependencies: ["UnisonEngine"]),
        // Command-line tool for diagnostics and headless testing
        .executableTarget(name: "unison-cli", dependencies: ["UnisonEngine"]),
        .testTarget(name: "SyncCoreTests", dependencies: ["SyncCore", "UnisonEngine"]),
    ]
)
