import Foundation

/// Development-only Chrome DevTools Protocol capture. It is not linked into Browser.
@main
struct ChromeCDPCapture {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            Foundation.exit(EXIT_FAILURE)
        }
    }

    private static func run() async throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        let classic = arguments.last == "--classic-scrollbars"
        if classic { arguments.removeLast() }
        guard arguments.count == 3 || arguments.count == 5,
            let width = Int(arguments.count == 5 ? arguments[3] : "1280"),
            let height = Int(arguments.count == 5 ? arguments[4] : "900"),
            (1...8192).contains(width), (1...8192).contains(height),
            width * height <= 16_777_216
        else {
            throw CaptureError.usage
        }

        let fixtureURL = URL(fileURLWithPath: arguments[0]).standardizedFileURL
        guard FileManager.default.isReadableFile(atPath: fixtureURL.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let screenshotURL = URL(fileURLWithPath: arguments[1]).standardizedFileURL
        let frameDumpURL = URL(fileURLWithPath: arguments[2]).standardizedFileURL
        let chromeURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        guard FileManager.default.isExecutableFile(atPath: chromeURL.path) else {
            throw CaptureError.chromeNotFound(chromeURL.path)
        }

        let profileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("browser-cdp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: profileURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: profileURL) }
        let chrome = try launchChrome(at: chromeURL, profileURL: profileURL, classicScrollbars: classic)

        defer {
            chrome.terminate()
            chrome.waitUntilExit()
        }

        let port = try await devToolsPort(profileURL: profileURL)
        let endpoint = try await devToolsEndpoint(port: port)
        let client = ChromeDevToolsClient(webSocketURL: endpoint)
        defer { client.close() }

        let browserVersion = try await client.call("Browser.getVersion")
        let target = try await client.call("Target.createTarget", parameters: ["url": "about:blank"])
        let targetID = try target.string("targetId")
        let attachment = try await client.call(
            "Target.attachToTarget",
            parameters: ["targetId": targetID, "flatten": true]
        )
        let sessionID = try attachment.string("sessionId")

        _ = try await client.call("Page.enable", sessionID: sessionID)
        _ = try await client.call(
            "Emulation.setDeviceMetricsOverride",
            parameters: [
                "width": width, "height": height, "deviceScaleFactor": 1, "mobile": false,
            ],
            sessionID: sessionID
        )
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
        _ = try await client.call(
            "Network.setBlockedURLs",
            parameters: ["urls": ["http://*", "https://*"]],
            sessionID: sessionID
        )
        let navigation = try await client.call(
            "Page.navigate",
            parameters: ["url": fixtureURL.absoluteString],
            sessionID: sessionID
        )
        if let error = navigation["errorText"] as? String { throw CaptureError.protocolError(error) }
        try await client.waitForEvent("Page.loadEventFired", sessionID: sessionID)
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
        if ready["exceptionDetails"] != nil { throw CaptureError.protocolError("Page preparation failed") }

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
                "width": width, "height": height, "deviceScaleFactor": 1,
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

    private static func launchChrome(at chromeURL: URL, profileURL: URL, classicScrollbars: Bool) throws
        -> Process
    {
        let process = Process()
        process.executableURL = chromeURL
        process.arguments = [
            "--headless=new", "--remote-debugging-port=0", "--disable-background-networking",
            "--user-data-dir=\(profileURL.path)", "--disable-gpu", "--hide-scrollbars",
            classicScrollbars ? "--disable-features=OverlayScrollbar" : "--enable-features=OverlayScrollbar",
            "--num-raster-threads=1", "--run-all-compositor-stages-before-draw",
            "--force-color-profile=srgb", "--force-device-scale-factor=1",
            "--force-prefers-reduced-motion", "--window-size=1280,900", "about:blank",
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private static func devToolsPort(profileURL: URL) async throws -> Int {
        let activePortURL = profileURL.appendingPathComponent("DevToolsActivePort")
        for _ in 0..<50 {
            if let text = try? String(contentsOf: activePortURL, encoding: .utf8),
                let line = text.split(separator: "\n").first,
                let port = Int(line)
            {
                return port
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CaptureError.devToolsDidNotStart
    }

    private static func devToolsEndpoint(port: Int) async throws -> URL {
        let endpointURL = URL(string: "http://127.0.0.1:\(port)/json/version")!
        for _ in 0..<50 {
            if let (data, response) = try? await URLSession.shared.data(from: endpointURL),
                (response as? HTTPURLResponse)?.statusCode == 200,
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let value = object["webSocketDebuggerUrl"] as? String,
                let url = URL(string: value)
            {
                return url
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CaptureError.devToolsDidNotStart
    }
}

private final class ChromeDevToolsClient {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let timeout: Task<Void, Error>
    private var nextIdentifier = 0
    private var loadedSessions = Set<String>()

    init(webSocketURL: URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 10
        session = URLSession(configuration: configuration)
        socket = session.webSocketTask(with: webSocketURL)
        socket.maximumMessageSize = 64 * 1024 * 1024
        timeout = Task { [socket] in
            try await Task.sleep(for: .seconds(25))
            socket.cancel(with: .goingAway, reason: nil)
        }
        socket.resume()
    }

    func close() {
        timeout.cancel()
        socket.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    func call(_ method: String, parameters: [String: Any] = [:], sessionID: String? = nil) async throws
        -> [String: Any]
    {
        if method == "Page.navigate", let sessionID { loadedSessions.remove(sessionID) }
        nextIdentifier += 1
        let identifier = nextIdentifier
        var request: [String: Any] = ["id": identifier, "method": method, "params": parameters]
        if let sessionID { request["sessionId"] = sessionID }
        let data = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))

        while true {
            let response = try await receiveObject()
            if response["method"] as? String == "Page.loadEventFired",
                let session = response["sessionId"] as? String
            {
                loadedSessions.insert(session)
            }
            guard response["id"] as? Int == identifier else { continue }
            if let error = response["error"] {
                throw CaptureError.protocolError(String(describing: error))
            }
            guard let result = response["result"] as? [String: Any] else {
                throw CaptureError.malformedProtocolResponse
            }
            return result
        }
    }

    func waitForEvent(_ method: String, sessionID: String) async throws {
        if method == "Page.loadEventFired", loadedSessions.remove(sessionID) != nil { return }
        while true {
            let message = try await receiveObject()
            if message["method"] as? String == method, message["sessionId"] as? String == sessionID {
                return
            }
        }
    }

    private func receiveObject() async throws -> [String: Any] {
        let data: Data
        switch try await socket.receive() {
        case .data(let bytes): data = bytes
        case .string(let text): data = Data(text.utf8)
        @unknown default: throw CaptureError.malformedProtocolResponse
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CaptureError.malformedProtocolResponse
        }
        return object
    }
}

private enum CaptureError: LocalizedError {
    case usage
    case chromeNotFound(String)
    case devToolsDidNotStart
    case invalidScreenshot
    case malformedProtocolResponse
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .usage:
            "usage: chrome-cdp fixture.html screenshot.png frame.json [width height] [--classic-scrollbars]"
        case .chromeNotFound(let path): "Google Chrome was not found at \(path)"
        case .devToolsDidNotStart: "Chrome DevTools did not start"
        case .invalidScreenshot: "Chrome returned an invalid PNG payload"
        case .malformedProtocolResponse: "Chrome returned an invalid DevTools Protocol response"
        case .protocolError(let message): "Chrome DevTools Protocol error: \(message)"
        }
    }
}
extension Dictionary where Key == String, Value == Any {
    fileprivate func string(_ key: String) throws -> String {
        guard let value = self[key] as? String else { throw CaptureError.malformedProtocolResponse }
        return value
    }
}
