import Foundation

/// Development-only Chrome DevTools Protocol capture. It is not linked into Browser.
@main
struct ChromeCDPCapture {
    private static let scaleOption = Option<Double>(
        "scale",
        valueName: "factor",
        help: "Positive device scale factor. Defaults to 1."
    ) { Double($0).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
    private static let classicOption = Flag(
        "classic-scrollbars",
        help: "Disable overlay scrollbars."
    )
    private static let showScrollbarsOption = Flag(
        "show-scrollbars",
        help: "Keep scrollbars visible for fixtures that measure their layout and paint."
    )
    private static let clientRectsOption = Flag(
        "client-rects",
        help: "Include DOM client rectangles for rendered elements with a class."
    )
    private static let fixtureArgument = Argument<String>(
        "fixture",
        help: "Input HTML file to capture."
    )
    private static let screenshotArgument = Argument<String>(
        "screenshot",
        help: "Output PNG screenshot path."
    )
    private static let framesArgument = Argument<String>(
        "frames",
        help: "Output JSON frame dump path."
    )
    private static let widthArgument = Argument<Int>(
        "width",
        required: false,
        help: "Viewport width in CSS pixels. Defaults to 1280."
    ) { Int($0).flatMap { $0 > 0 ? $0 : nil } }
    private static let heightArgument = Argument<Int>(
        "height",
        required: false,
        help: "Viewport height in CSS pixels. Defaults to 900."
    ) { Int($0).flatMap { $0 > 0 ? $0 : nil } }
    private static let command = Command(
        "capture-chrome-cdp",
        summary: "Capture a fixture screenshot and frame dump using Chrome DevTools Protocol.",
        parameters: [
            scaleOption,
            classicOption,
            showScrollbarsOption,
            clientRectsOption,
            fixtureArgument,
            screenshotArgument,
            framesArgument,
            widthArgument,
            heightArgument,
        ]
    )

    static func main() async {
        do {
            try await run()
        } catch let error as CommandError {
            FileHandle.standardError.write(Data(error.diagnostic.utf8))
            Foundation.exit(2)
        } catch {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }

    private static func run() async throws {
        let parsed = try command.parse(Array(CommandLine.arguments.dropFirst()))
        if parsed.helpRequested {
            print(command.help)
            return
        }
        let scale = parsed[scaleOption] ?? 1.0
        let classic = parsed[classicOption]
        let clientRects = parsed[clientRectsOption]
        guard let fixturePath = parsed[fixtureArgument],
            let screenshotPath = parsed[screenshotArgument],
            let frameDumpPath = parsed[framesArgument]
        else {
            throw parsed.error("Missing required arguments.")
        }
        let rawWidth = parsed[widthArgument]
        let rawHeight = parsed[heightArgument]
        guard (rawWidth == nil) == (rawHeight == nil) else {
            throw parsed.error("Specify both <width> and <height>, or omit both.")
        }
        let width = rawWidth ?? 1280
        let height = rawHeight ?? 900
        guard width <= Int.max / 4 / height else {
            throw parsed.error("Viewport \(width) × \(height) exceeds the size limit.")
        }

        let fixtureURL = URL(fileURLWithPath: fixturePath).standardizedFileURL
        guard FileManager.default.isReadableFile(atPath: fixtureURL.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let screenshotURL = URL(fileURLWithPath: screenshotPath).standardizedFileURL
        let frameDumpURL = URL(fileURLWithPath: frameDumpPath).standardizedFileURL
        var flags = [
            // Cross-origin frames can bypass CDP. Block network resolution for the whole profile too.
            "--no-proxy-server", "--host-resolver-rules=MAP * ~NOTFOUND",
            "--disable-gpu", "--num-raster-threads=1",
            classic ? "--disable-features=OverlayScrollbar" : "--enable-features=OverlayScrollbar",
            "--force-prefers-reduced-motion", "--window-size=1280,900",
        ]
        if !parsed[showScrollbarsOption] { flags.append("--hide-scrollbars") }
        try await ChromeDevToolsClient.withBrowser(arguments: flags, deviceScaleFactor: scale) { client in
            let sessionID = try await client.attachPage(width: width, height: height)
            try await capture(
                fixtureURL,
                screenshotURL,
                frameDumpURL,
                width,
                height,
                classic: classic,
                clientRects: clientRects,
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
        clientRects: Bool,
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
                    if (\(clientRects)) {
                        return [...document.querySelectorAll('[class]')]
                            .filter(node => node.getClientRects().length)
                            .map(node => {
                                const {x, y, width, height} = node.getBoundingClientRect();
                                return {key: node.getAttribute('class'), bounds: [x, y, width, height]};
                            });
                    }
                })()
                """,
                "awaitPromise": true,
                "returnByValue": clientRects,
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
        var dump: [String: Any] = [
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
        if clientRects {
            guard let result = ready["result"] as? [String: Any],
                let frames = result["value"] as? [[String: Any]]
            else { throw DevToolsError.malformedProtocolResponse }
            dump["clientRects"] = frames
        }
        let dumpData = try JSONSerialization.data(
            withJSONObject: dump,
            options: [.prettyPrinted, .sortedKeys]
        )
        try dumpData.write(to: frameDumpURL, options: .atomic)
    }

    private enum CaptureError: LocalizedError {
        case invalidScreenshot

        var errorDescription: String? {
            switch self {
            case .invalidScreenshot: "Chrome returned an invalid PNG payload"
            }
        }
    }
}
