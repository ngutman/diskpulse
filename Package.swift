// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiskPulse",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "DiskPulseCore", targets: ["DiskPulseCore"]),
        .library(name: "DiskPulseBlood", targets: ["DiskPulseBlood"]),
        .executable(name: "DiskPulse", targets: ["DiskPulse"])
    ],
    targets: [
        .systemLibrary(name: "CleanupPlatform"),
        .systemLibrary(name: "DiskPulseBloodC"),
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
        .target(
            name: "DiskPulseBlood",
            dependencies: ["DiskPulseCore", "DiskPulseBloodC"],
            path: "Sources/DiskPulseBlood",
            linkerSettings: [
                .unsafeFlags([
                    "Experimental/BloodCore/build/libdiskpulse_blood.a"
                ])
            ]
        ),
        .executableTarget(
            name: "DiskPulse",
            dependencies: ["DiskPulseCore", "DiskPulseBlood"],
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
            dependencies: ["DiskPulseCore", "DiskPulseBlood", "DiskPulse"],
            path: "Tests/DiskPulseTests"
        )
    ]
)
