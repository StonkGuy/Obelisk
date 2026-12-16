// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ObeliskHost",
    platforms: [
        .macOS("26.4"),
    ],
    products: [
        .library(
            name: "CObeliskHost",
            targets: ["CObeliskHost"]
        ),
        .library(
            name: "ObeliskHost",
            targets: ["ObeliskHost"]
        ),
    ],
    targets: [
        .target(
            name: "CObeliskHost",
            path: "Sources/CObeliskHost",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-fobjc-arc", "-Wall", "-Wextra"]),
            ],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("MetalFX"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AppKit"),
                .linkedFramework("IOSurface"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreAudio"),
            ]
        ),
        .target(
            name: "ObeliskHost",
            dependencies: ["CObeliskHost"],
            path: "Sources/ObeliskHost"
        ),
        .executableTarget(
            name: "ObeliskHostSelfTest",
            dependencies: ["ObeliskHost", "CObeliskHost"],
            path: "Tests/ObeliskHostSelfTest"
        ),
    ]
)
