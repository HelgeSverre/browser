import Foundation

/// Result of incrementally parsing an HTTP/1.1 request from a TCP byte stream.
public enum HTTPParseResult: Sendable, Equatable {
    case incomplete
    case complete(request: AutomationHTTPRequest, bytesConsumed: Int)
    case invalid(String)
}

/// Minimal HTTP/1.1 request parser and response serializer for localhost automation discovery
/// and WebSocket upgrade handshakes.
public enum HTTPWireCodec {
    private static let headerTerminator = Data("\r\n\r\n".utf8)
    /// The largest request head, and the largest body. No endpoint needs either to be large.
    static let maximumPartBytes = 64 << 10

    /// Attempts to parse a single HTTP/1.1 request from `buffer`.
    public static func parseRequest(_ buffer: Data) -> HTTPParseResult {
        guard let headerEndRange = buffer.range(of: headerTerminator) else {
            return buffer.count > maximumPartBytes ? .invalid("Request head is too large") : .incomplete
        }

        let headData = buffer[buffer.startIndex..<headerEndRange.lowerBound]
        guard let headString = String(data: headData, encoding: .utf8) else {
            return .invalid("Request headers are not valid UTF-8")
        }

        let lines = headString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .invalid("Missing request line")
        }

        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard requestParts.count >= 3 else {
            return .invalid("Malformed request line")
        }

        let method = String(requestParts[0]).uppercased()
        let rawTarget = String(requestParts[1])
        let version = String(requestParts[2])
        guard version.hasPrefix("HTTP/1.") else {
            return .invalid("Unsupported HTTP version: \(version)")
        }

        let (path, query) = splitTarget(rawTarget)

        var headers: [String: String] = [:]
        var lowerToCanonical: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colonIndex = line.firstIndex(of: ":") else {
                return .invalid("Malformed header line")
            }
            let name = line[..<colonIndex].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                return .invalid("Empty header name")
            }
            let lower = name.lowercased()
            if let existingKey = lowerToCanonical[lower], let existingValue = headers[existingKey] {
                headers[existingKey] = "\(existingValue), \(value)"
            } else {
                lowerToCanonical[lower] = name
                headers[name] = value
            }
        }

        let bodyStart = headerEndRange.upperBound
        let contentLength: Int
        if let rawLength = lowerToCanonical["content-length"].flatMap({ headers[$0] }) {
            guard let parsed = Int(rawLength.trimmingCharacters(in: .whitespaces)), parsed >= 0 else {
                return .invalid("Invalid Content-Length header")
            }
            guard parsed <= maximumPartBytes else {
                return .invalid("Request body is too large")
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        let availableBody = buffer.distance(from: bodyStart, to: buffer.endIndex)
        guard availableBody >= contentLength else {
            return .incomplete
        }

        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        let body = Data(buffer[bodyStart..<bodyEnd])
        let bytesConsumed = buffer.distance(from: buffer.startIndex, to: bodyEnd)

        return .complete(
            request: AutomationHTTPRequest(
                method: method,
                path: path,
                query: query,
                headers: headers,
                body: body
            ),
            bytesConsumed: bytesConsumed
        )
    }

    /// Serializes an `AutomationHTTPResponse` as an HTTP/1.1 response with `Connection: close`.
    public static func serializeResponse(_ response: AutomationHTTPResponse) -> Data {
        var head = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
        head += "Content-Type: \(response.contentType)\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Connection: close\r\n"
        head += "\r\n"

        var output = Data(head.utf8)
        output.append(response.body)
        return output
    }

    private static func splitTarget(_ target: String) -> (path: String, query: String?) {
        let relative: Substring
        if target.hasPrefix("/") {
            relative = target[...]
        } else if let components = URLComponents(string: target), !components.path.isEmpty {
            return (components.path, components.percentEncodedQuery)
        } else {
            relative = target[...]
        }

        if let queryIndex = relative.firstIndex(of: "?") {
            let path = String(relative[..<queryIndex])
            let query = String(relative[relative.index(after: queryIndex)...])
            return (path, query)
        }
        return (String(relative), nil)
    }
}

/// CDP HTTP discovery endpoints (`/json/*`) and WebDriver readiness endpoint (`/status`).
public struct HTTPDiscovery: Sendable {
    public let backend: any AutomationBackend
    public let browserId: String
    public let host: String
    public let port: UInt16

    public init(
        backend: any AutomationBackend,
        browserId: String,
        host: String = "127.0.0.1",
        port: UInt16
    ) {
        self.backend = backend
        self.browserId = browserId
        self.host = host
        self.port = port
    }

    private var webSocketAuthority: String {
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        return "\(formattedHost):\(port)"
    }

    public func handle(_ request: AutomationHTTPRequest) async -> AutomationHTTPResponse {
        let path =
            request.path.count > 1 && request.path.hasSuffix("/")
            ? String(request.path.dropLast())
            : request.path
        switch (request.method, path) {
        case ("GET", "/json/version"):
            return handleVersion()
        case ("GET", "/json"), ("GET", "/json/list"):
            return await handleList()
        case ("PUT", "/json/new"):
            return await handleNew(query: request.query)
        case ("GET", "/json/protocol"):
            return handleProtocol()
        case ("GET", "/status"):
            return handleStatus()
        default:
            if request.method == "GET", path.hasPrefix("/json/activate/") {
                let rawID = String(path.dropFirst("/json/activate/".count))
                return await handleActivate(id: rawID.removingPercentEncoding ?? rawID)
            }
            if request.method == "GET", path.hasPrefix("/json/close/") {
                let rawID = String(path.dropFirst("/json/close/".count))
                return await handleClose(id: rawID.removingPercentEncoding ?? rawID)
            }
            return .notFound()
        }
    }

    private func handleVersion() -> AutomationHTTPResponse {
        let payload: JSONValue = [
            "Browser": .string("\(backend.browserName)/\(backend.browserVersion)"),
            "Protocol-Version": "1.3",
            "User-Agent": .string(backend.userAgent),
            "V8-Version": "0.0.0",
            "WebKit-Version": "0.0.0",
            "webSocketDebuggerUrl": .string("ws://\(webSocketAuthority)/devtools/browser/\(browserId)"),
        ]
        return .json(payload)
    }

    private func handleList() async -> AutomationHTTPResponse {
        let targets = await backend.listTargets()
        return .json(.array(targets.map(targetJSON)))
    }

    private func handleNew(query: String?) async -> AutomationHTTPResponse {
        let rawURL = query.flatMap { $0.isEmpty ? nil : $0 } ?? "about:blank"
        let decodedURL = rawURL.removingPercentEncoding ?? rawURL
        do {
            let target = try await backend.createTarget(
                url: decodedURL,
                width: nil,
                height: nil,
                userContextId: nil
            )
            return .json(targetJSON(target))
        } catch {
            return .text(errorMessage(error), status: 500, reason: "Internal Server Error")
        }
    }

    private func handleActivate(id: String) async -> AutomationHTTPResponse {
        guard !id.isEmpty else {
            return .notFound("Missing target id")
        }
        do {
            try await backend.activateTarget(id)
            return .text("Target activated")
        } catch AutomationError.targetNotFound {
            return .notFound("No such target id: \(id)")
        } catch {
            return .text(errorMessage(error), status: 500, reason: "Internal Server Error")
        }
    }

    private func handleClose(id: String) async -> AutomationHTTPResponse {
        guard !id.isEmpty else {
            return .notFound("Missing target id")
        }
        do {
            try await backend.closeTarget(id)
            return .text("Target is closing")
        } catch AutomationError.targetNotFound {
            return .notFound("No such target id: \(id)")
        } catch {
            return .text(errorMessage(error), status: 500, reason: "Internal Server Error")
        }
    }

    private func handleProtocol() -> AutomationHTTPResponse {
        .json([
            "version": ["major": "1", "minor": "3"],
            "domains": [],
        ])
    }

    private func handleStatus() -> AutomationHTTPResponse {
        .json([
            "value": [
                "ready": true,
                "message": "",
            ]
        ])
    }

    private func targetJSON(_ target: AutomationTargetInfo) -> JSONValue {
        let authority = webSocketAuthority
        return [
            "id": .string(target.id),
            "type": .string(target.type),
            "title": .string(target.title),
            "url": .string(target.url),
            "description": "",
            "devtoolsFrontendUrl": .string(
                "/devtools/inspector.html?ws=\(authority)/devtools/page/\(target.id)"
            ),
            "webSocketDebuggerUrl": .string("ws://\(authority)/devtools/page/\(target.id)"),
        ]
    }

    private func errorMessage(_ error: Error) -> String {
        if let automationError = error as? AutomationError {
            return automationError.message
        }
        return String(describing: error)
    }
}
