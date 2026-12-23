// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiskPulse",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "DiskPulseCore", targets: ["DiskPulseCore"]),
        .executable(name: "DiskPulse", targets: ["DiskPulse"])
    ],
    targets: [
        .systemLibrary(name: "CleanupPlatform"),
        .systemLibrary(name: "DiskPulseBloodC"),
        .target(
            name: "DiskPulseCore",
            dependencies: ["CleanupPlatform", "DiskPulseBloodC"],
            path: "Sources/DiskPulseCore",
            linkerSettings: [
                .unsafeFlags([
                    "BloodCore/build/libdiskpulse_blood.a"
                ]),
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
