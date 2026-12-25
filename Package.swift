// swift-tools-version: 6.2
import Foundation
import PackageDescription

#if arch(arm64)
    let webRTCArchitecture = "arm64"
#else
    let webRTCArchitecture = "x86_64"
#endif
let webRTCOpenSSL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appending(path: ".build/webrtc-openssl/4.1.1/\(webRTCArchitecture)").path

let package = Package(
    name: "Browser",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Browser", targets: ["Browser"]),
        .executable(name: "Benchmarks", targets: ["BenchmarkCLI"]),
        .executable(name: "js", targets: ["JavaScriptShell"]),
        .executable(name: "Snapshot", targets: ["Snapshot"]),
        .executable(name: "SpecGen", targets: ["SpecGen"]),
        .executable(name: "WebAPIInventory", targets: ["WebAPIInventory"]),
        .executable(name: "Gallery", targets: ["Gallery"]),
    ],
    targets: [
        .target(name: "Commands"),
        .target(name: "LineEditor"),
        .target(name: "Platform"),
        .target(name: "DOM", dependencies: ["Platform"]),
        .target(name: "HTML", dependencies: ["DOM", "Platform"]),
        .target(name: "CSS", dependencies: ["DOM", "Platform"]),
        .target(
            name: "JavaScript",
            dependencies: ["Platform"],
            // The interpreter reads fields of script objects on every operation, and a run-time
            // exclusivity check on each read costs a tenth of its time or more. Debug builds,
            // which the tests use, keep the checks.
            swiftSettings: [
                .unsafeFlags(["-enforce-exclusivity=unchecked"], .when(configuration: .release))
            ]
        ),
        .target(name: "WebAssembly"),
        .target(name: "WebAssemblyBindings", dependencies: ["JavaScript", "WebAssembly"]),
        .target(
            name: "JavaScriptTesting",
            dependencies: ["JavaScript"],
            resources: [.copy("harness.js")]
        ),
        .target(
            // Compiling a hundred thousand filter rules is too slow for a debug browser without this.
            name: "ContentBlocking",
            dependencies: ["Platform"],
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]
        ),
        .target(
            name: "Networking",
            dependencies: ["ContentBlocking", "Platform"],
            resources: [.embedInCode("../../VERSION")]
        ),
        .target(
            name: "CWebRTCDTLS",
            cSettings: [.unsafeFlags(["-I", webRTCOpenSSL + "/include"])],
            linkerSettings: [
                .unsafeFlags([
                    webRTCOpenSSL + "/lib/libssl.a",
                    webRTCOpenSSL + "/lib/libcrypto.a",
                ])
            ]
        ),
        .target(
            // Software VP8 decoding needs to meet the frame deadline even in a debug browser.
            name: "VP8",
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]
        ),
        .target(
            name: "WebRTC",
            dependencies: ["CWebRTCDTLS", "Platform", "VP8"],
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("VideoToolbox"),
            ]
        ),
        .target(
            name: "COpenGL",
            cSettings: [.define("GL_SILENCE_DEPRECATION")],
            linkerSettings: [.linkedFramework("OpenGL")]
        ),
        .target(name: "Graphics", dependencies: ["COpenGL"]),
        .target(
            name: "Layout",
            dependencies: ["CSS", "DOM", "Graphics", "Platform"],
            resources: [.embedInCode("Styles")]
        ),
        .target(name: "Rendering", dependencies: ["Graphics"]),
        .target(name: "PixelTest"),
        .target(
            name: "Web",
            dependencies: [
                "DOM", "HTML", "CSS", "JavaScript", "WebAssemblyBindings", "ContentBlocking", "Networking",
                "Layout", "Graphics", "Platform", "WebRTC",
            ],
            resources: [.embedInCode("Styles")]
        ),
        .target(
            name: "Automation",
            dependencies: [
                "DOM", "HTML", "CSS", "JavaScript", "Networking", "Layout", "Graphics", "Rendering",
                "PixelTest", "Web", "Platform",
            ]
        ),
        // Engine targets do not import shell libraries.
        .target(name: "Interface"),
        .target(name: "Workspace"),
        .target(name: "Profile", dependencies: ["Platform"]),
        .executableTarget(
            name: "Browser",
            dependencies: [
                "Commands", "Web", "Rendering", "Networking", "Layout", "DOM", "HTML", "Graphics",
                "Automation", "Interface", "Workspace", "Profile",
            ]
        ),
        .executableTarget(name: "Gallery", dependencies: ["Commands", "Interface"]),
        .executableTarget(
            name: "JavaScriptShell",
            dependencies: ["Commands", "JavaScript", "JavaScriptTesting", "LineEditor"],
            resources: [.copy("../../VERSION")]
        ),
        .executableTarget(
            name: "Snapshot",
            dependencies: ["Commands", "Web", "Layout", "Rendering", "PixelTest"]
        ),
        .executableTarget(name: "BenchmarkCLI", dependencies: ["Benchmarks", "Commands"]),
        .target(
            name: "Benchmarks",
            dependencies: [
                "Commands", "HTML", "DOM", "CSS", "Graphics", "Layout", "Rendering",
                "JavaScript", "WebAssembly", "Web", "Networking",
            ]
        ),
        .executableTarget(name: "SpecGen", dependencies: ["Commands"]),
        .executableTarget(
            name: "WebAPIInventory",
            dependencies: ["Commands", "DOM", "Networking", "Web"]
        ),
        .target(name: "ConformanceSupport", dependencies: ["Networking"], path: "Tests/ConformanceSupport"),
        .target(name: "WPTSupport", dependencies: ["Web", "Networking"], path: "Tests/WPTSupport"),
        .executableTarget(
            name: "WPTWorker",
            dependencies: ["WPTSupport", "Web", "Networking", "Rendering", "PixelTest"],
            path: "agent/qa/wpt/Swift"
        ),
        .testTarget(name: "BenchmarkTests", dependencies: ["Benchmarks"]),
        .testTarget(name: "CommandsTests", dependencies: ["Commands"]),
        .testTarget(name: "LineEditorTests", dependencies: ["LineEditor"]),
        .testTarget(name: "JavaScriptShellTests", dependencies: ["JavaScriptShell"]),
        .testTarget(name: "SnapshotTests", dependencies: ["Snapshot", "PixelTest"]),
        .testTarget(name: "SpecGenTests", dependencies: ["SpecGen"]),
        .testTarget(name: "WebAPIInventoryTests", dependencies: ["WebAPIInventory"]),
        .testTarget(name: "HTMLTests", dependencies: ["HTML", "DOM"]),
        .testTarget(name: "CSSTests", dependencies: ["CSS", "DOM"]),
        .testTarget(
            name: "JavaScriptTests",
            dependencies: ["JavaScript", "JavaScriptTesting"],
            exclude: ["Runtime"]
        ),
        .testTarget(name: "WebAssemblyTests", dependencies: ["WebAssembly"]),
        .testTarget(
            name: "WebAssemblyBindingsTests",
            dependencies: ["WebAssemblyBindings", "WebAssembly", "JavaScript"]
        ),
        .testTarget(name: "ContentBlockingTests", dependencies: ["ContentBlocking"]),
        .testTarget(
            name: "NetworkingTests",
            dependencies: ["Networking", "ContentBlocking", "ConformanceSupport"]
        ),
        .testTarget(name: "WebRTCTests", dependencies: ["WebRTC", "Platform", "VP8"]),
        .testTarget(name: "RenderingTests", dependencies: ["Rendering", "Graphics", "Layout", "HTML"]),
        .testTarget(name: "LayoutTests", dependencies: ["Layout", "Graphics", "CSS", "HTML", "DOM"]),
        .testTarget(
            name: "WebTests",
            dependencies: [
                "Web", "ContentBlocking", "Layout", "Graphics", "HTML", "DOM", "Networking",
                "ConformanceSupport",
            ]
        ),
        .testTarget(name: "PixelTestTests", dependencies: ["PixelTest"]),
        // Reads the sources as text. Without dependencies it runs before anything else is built.
        .testTarget(name: "SourceIndependenceTests"),
        .testTarget(
            name: "BrowserTests",
            dependencies: [
                "Browser", "DOM", "Layout", "Networking", "Automation", "Interface", "Workspace", "Profile",
                "ConformanceSupport",
            ]
        ),
        .testTarget(
            name: "AutomationTests",
            dependencies: [
                "Automation", "Web", "DOM", "HTML", "CSS", "Layout", "Networking", "Graphics", "Rendering",
            ]
        ),
        .testTarget(name: "InterfaceTests", dependencies: ["Interface"]),
        .testTarget(name: "WorkspaceTests", dependencies: ["Workspace"]),
        .testTarget(name: "ProfileTests", dependencies: ["Profile"]),
        .testTarget(
            name: "WebPlatformTests",
            dependencies: [
                "Web", "DOM", "Layout", "Networking", "PixelTest", "Rendering", "ConformanceSupport",
                "WPTSupport",
            ]
        ),
        .testTarget(
            name: "AcidTests",
            dependencies: [
                "Web", "DOM", "Graphics", "Layout", "Rendering", "PixelTest", "Networking",
                "ConformanceSupport", "JavaScript",
            ]
        ),
    ]
)
