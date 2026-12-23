// swift-tools-version: 6.2
import PackageDescription

// `agent/linux/test` links this file, the shims and the repository's sources into agent/output/linux.
let package = Package(
    name: "BrowserLinux",
    targets: [
        .target(name: "CDarwin", path: "shims/CDarwin"),
        .target(name: "Darwin", dependencies: ["CDarwin"], path: "shims/Darwin"),
        .target(name: "CoreGraphics", path: "shims/CoreGraphics"),
        .target(name: "simd", path: "shims/simd"),
        .target(name: "Platform", dependencies: ["Darwin"]),
        .target(name: "DOM", dependencies: ["Platform"]),
        .target(name: "HTML", dependencies: ["DOM", "Platform"]),
        .target(name: "CSS", dependencies: ["DOM", "Platform", "CoreGraphics", "simd"]),
        .testTarget(name: "CSSTests", dependencies: ["CSS", "DOM", "CoreGraphics", "simd"]),
        .testTarget(
            name: "HTMLTests",
            dependencies: ["HTML", "DOM"],
            exclude: ["TextGranularityTests.swift"]
        ),
    ]
)
