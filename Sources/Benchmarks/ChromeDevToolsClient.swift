import Foundation

/// A single outstanding command at a time. Shared by the offline layout capture and the page benchmark.
final class ChromeDevToolsClient {
    // Emulating a different scale from the browser process can rescale
    // already rounded layout metrics, including text baselines.
    let deviceScaleFactor: Double

    static func withBrowser<Result>(
        arguments: [String] = [],
        deviceScaleFactor: Double = 1,
        perform: (ChromeDevToolsClient) async throws -> Result
    ) async throws -> Result {
        let chromeURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        guard FileManager.default.isExecutableFile(atPath: chromeURL.path) else {
            throw DevToolsError.chromeNotFound(chromeURL.path)
        }

        let profileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("browser-cdp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: profileURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: profileURL) }
        let chrome = Process()
        chrome.executableURL = chromeURL
        chrome.arguments =
            [
                "--headless=new", "--remote-debugging-port=0", "--disable-background-networking",
                "--no-first-run", "--no-default-browser-check", "--use-mock-keychain",
                "--disable-sync", "--disable-extensions", "--user-data-dir=\(profileURL.path)",
                "--force-color-profile=srgb", "--force-device-scale-factor=\(deviceScaleFactor)",
            ] + arguments + ["about:blank"]
        chrome.standardOutput = FileHandle.nullDevice
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()

        defer {
            if chrome.isRunning { chrome.terminate() }
            chrome.waitUntilExit()
        }

        let endpoint = try await devToolsEndpoint(for: chrome, profileURL: profileURL)
        let client = ChromeDevToolsClient(webSocketURL: endpoint, deviceScaleFactor: deviceScaleFactor)
        defer { client.close() }
        return try await perform(client)
    }

    func attachPage(width: Int, height: Int, context: String? = nil) async throws -> String {
        var targetOptions = ["url": "about:blank"]
        targetOptions["browserContextId"] = context
        let target = try await call("Target.createTarget", parameters: targetOptions)
        let targetID = try target.string("targetId")
        let attachment = try await call(
            "Target.attachToTarget",
            parameters: ["targetId": targetID, "flatten": true]
        )
        let sessionID = try attachment.string("sessionId")

        _ = try await call("Page.enable", sessionID: sessionID)
        _ = try await call(
            "Emulation.setDeviceMetricsOverride",
            parameters: [
                "width": width, "height": height, "deviceScaleFactor": deviceScaleFactor, "mobile": false,
            ],
            sessionID: sessionID
        )
        return sessionID
    }

    func navigate(to url: URL, sessionID: String) async throws {
        let result = try await call(
            "Page.navigate",
            parameters: ["url": url.absoluteString],
            sessionID: sessionID
        )
        if let error = result["errorText"] as? String { throw DevToolsError.protocolError(error) }
        try await waitForEvent("Page.loadEventFired", sessionID: sessionID)
    }

    private static func devToolsEndpoint(for chrome: Process, profileURL: URL) async throws -> URL {
        // Chrome writes the port and browser socket path to its temporary profile.
        let activePortURL = profileURL.appendingPathComponent("DevToolsActivePort")
        while chrome.isRunning {
            if let text = try? String(contentsOf: activePortURL, encoding: .utf8) {
                let lines = text.split(separator: "\n")
                if lines.count >= 2, let port = UInt16(lines[0]), lines[1].hasPrefix("/devtools/browser/"),
                    let endpoint = URL(string: "ws://127.0.0.1:\(port)\(lines[1])")
                {
                    return endpoint
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DevToolsError.devToolsDidNotStart
    }

    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private var nextIdentifier = 0
    private var loadedSessions = Set<String>()

    private init(webSocketURL: URL, deviceScaleFactor: Double) {
        self.deviceScaleFactor = deviceScaleFactor
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration)
        socket = session.webSocketTask(with: webSocketURL)
        socket.maximumMessageSize = .max
        socket.resume()
    }

    private func close() {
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
                throw DevToolsError.protocolError(String(describing: error))
            }
            guard let result = response["result"] as? [String: Any] else {
                throw DevToolsError.malformedProtocolResponse
            }
            return result
        }
    }

    private func waitForEvent(_ method: String, sessionID: String) async throws {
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
        @unknown default: throw DevToolsError.malformedProtocolResponse
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DevToolsError.malformedProtocolResponse
        }
        return object
    }
}

enum DevToolsError: LocalizedError {
    case chromeNotFound(String)
    case devToolsDidNotStart
    case malformedProtocolResponse
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .chromeNotFound(let path): "Google Chrome was not found at \(path)"
        case .devToolsDidNotStart: "Chrome DevTools did not start"
        case .malformedProtocolResponse: "Chrome returned an invalid DevTools Protocol response"
        case .protocolError(let message): "Chrome DevTools Protocol error: \(message)"
        }
    }
}
extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) throws -> String {
        guard let value = self[key] as? String else { throw DevToolsError.malformedProtocolResponse }
        return value
    }
}
