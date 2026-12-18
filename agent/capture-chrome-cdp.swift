import Foundation

/// Development-only Chrome DevTools Protocol capture. It is not linked into Browser.
@main
struct ChromeCDPCapture {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }

    private static func run() async throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        var scale = 1.0
        if let index = arguments.firstIndex(of: "--scale") {
            guard index + 1 < arguments.count, let value = Double(arguments[index + 1]),
                value.isFinite, value > 0
            else { throw CaptureError.usage }
            scale = value
            arguments.removeSubrange(index...index + 1)
        }
        let classic = arguments.last == "--classic-scrollbars"
        if classic { arguments.removeLast() }
        guard arguments.count == 3 || arguments.count == 5,
            let width = Int(arguments.count == 5 ? arguments[3] : "1280"),
            let height = Int(arguments.count == 5 ? arguments[4] : "900"),
            width > 0, height > 0, width <= Int.max / 4 / height
        else {
            throw CaptureError.usage
        }

        let fixtureURL = URL(fileURLWithPath: arguments[0]).standardizedFileURL
        guard FileManager.default.isReadableFile(atPath: fixtureURL.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let screenshotURL = URL(fileURLWithPath: arguments[1]).standardizedFileURL
        let frameDumpURL = URL(fileURLWithPath: arguments[2]).standardizedFileURL
        let flags = [
            // Cross-origin frames can bypass CDP. Block network resolution for the whole profile too.
            "--no-proxy-server", "--host-resolver-rules=MAP * ~NOTFOUND",
            "--disable-gpu", "--hide-scrollbars", "--num-raster-threads=1",
            classic ? "--disable-features=OverlayScrollbar" : "--enable-features=OverlayScrollbar",
            "--force-prefers-reduced-motion", "--window-size=1280,900",
        ]
        try await ChromeDevToolsClient.withBrowser(arguments: flags, deviceScaleFactor: scale) { client in
            let sessionID = try await client.attachPage(width: width, height: height)
            try await capture(
                fixtureURL,
                screenshotURL,
                frameDumpURL,
                width,
                height,
                classic: classic,
                client: client,
                sessionID: sessionID
            )
        }
    }

    private static func capture(
        _ fixtureURL: URL,
        _ screenshotURL: URL,
        _ frameDumpURL: URL,
        _ width: Int,
        _ height: Int,
        classic: Bool,
        client: ChromeDevToolsClient,
        sessionID: String
    ) async throws {
        let browserVersion = try await client.call("Browser.getVersion")
        _ = try await client.call(
            "Emulation.setEmulatedMedia",
            parameters: [
                "media": "screen",
                "features": [
                    ["name": "prefers-color-scheme", "value": "light"],
                    ["name": "prefers-reduced-motion", "value": "reduce"],
                ],
            ],
            sessionID: sessionID
        )
        _ = try await client.call("Network.enable", sessionID: sessionID)
        // Match the request scheme, including nondefault ports. The older
        // wildcard filter also matches URLs embedded in data: payloads.
        _ = try await client.call(
            "Network.setBlockedURLs",
            parameters: [
                "urlPatterns": [
                    ["urlPattern": "http://*:*/*", "block": true],
                    ["urlPattern": "https://*:*/*", "block": true],
                ]
            ],
            sessionID: sessionID
        )
        try await client.navigate(to: fixtureURL, sessionID: sessionID)
        let ready = try await client.call(
            "Runtime.evaluate",
            parameters: [
                "expression": """
                (async () => {
                    const images = [...document.images].filter(image => image.complete || image.loading !== 'lazy');
                    await Promise.all([document.fonts.ready, ...images.map(image => image.decode().catch(() => {}))]);
                    for (const animation of document.getAnimations()) {
                        animation.pause();
                        animation.currentTime = 1000;
                    }
                    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                })()
                """,
                "awaitPromise": true,
            ],
            sessionID: sessionID
        )
        if ready["exceptionDetails"] != nil { throw DevToolsError.protocolError("Page preparation failed") }

        let metrics = try await client.call("Page.getLayoutMetrics", sessionID: sessionID)
        let snapshot = try await client.call(
            "DOMSnapshot.captureSnapshot",
            parameters: [
                "computedStyles": [
                    "display", "position", "font-family", "font-size", "color", "background-color",
                ]
            ],
            sessionID: sessionID
        )
        let capture = try await client.call(
            "Page.captureScreenshot",
            parameters: [
                "format": "png", "fromSurface": true, "captureBeyondViewport": false,
            ],
            sessionID: sessionID
        )

        guard let png = Data(base64Encoded: try capture.string("data")) else {
            throw CaptureError.invalidScreenshot
        }
        try FileManager.default.createDirectory(
            at: screenshotURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: frameDumpURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try png.write(to: screenshotURL, options: .atomic)
        let dump: [String: Any] = [
            "fixture": fixtureURL.lastPathComponent,
            "browserVersion": browserVersion,
            "viewport": [
                "width": width, "height": height, "deviceScaleFactor": client.deviceScaleFactor,
                "classicScrollbars": classic, "colorScheme": "light", "reducedMotion": "reduce",
                "colorProfile": "sRGB",
            ],
            "metrics": metrics,
            "snapshot": snapshot,
        ]
        let dumpData = try JSONSerialization.data(
            withJSONObject: dump,
            options: [.prettyPrinted, .sortedKeys]
        )
        try dumpData.write(to: frameDumpURL, options: .atomic)
    }

    private enum CaptureError: LocalizedError {
        case usage, invalidScreenshot

        var errorDescription: String? {
            switch self {
            case .usage:
                "usage: chrome-cdp fixture.html screenshot.png frame.json [width height] [--scale factor] [--classic-scrollbars]"
            case .invalidScreenshot: "Chrome returned an invalid PNG payload"
            }
        }
    }
}
