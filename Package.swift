// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiskPulse",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "DiskPulseCore", targets: ["DiskPulseCore"]),
        .executable(name: "DiskPulse", targets: ["DiskPulse"])
    ],
    targets: [
        .systemLibrary(name: "CleanupPlatform"),
        .target(
            name: "DiskPulseCore",
            dependencies: ["CleanupPlatform"],
            path: "Sources/DiskPulseCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("CoreServices"),
                .linkedFramework("DiskArbitration"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "DiskPulse",
            dependencies: ["DiskPulseCore"],
            path: "Sources/DiskPulse",
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("Charts"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .testTarget(
            name: "DiskPulseTests",
            dependencies: ["DiskPulseCore", "DiskPulse"],
            path: "Tests/DiskPulseTests"
        )
    ]
)
