import Foundation
import Network

/// A single WebSocket client connection passed from `AutomationServer` to a protocol handler.
public protocol WebSocketClient: Sendable {
    var id: UUID { get }
    var path: String { get }
    func send(text: String) async throws
    func close(code: UInt16, reason: String) async
}

/// Pluggable protocol router attached to `AutomationServer` (e.g. CDP or WebDriver BiDi).
public protocol AutomationProtocolRouter: Sendable {
    /// Whether this router owns a WebSocket connection for `path`.
    func accepts(webSocketPath path: String) -> Bool
    /// Called once a WebSocket upgrade succeeds.
    func clientConnected(_ client: any WebSocketClient) async
    /// Called for each incoming UTF-8 text frame from `client`.
    func client(_ client: any WebSocketClient, didReceiveText text: String) async
    /// Called when `client` disconnects or closes.
    func clientDisconnected(_ clientID: UUID) async
}

/// Minimal HTTP request/response types handled by `AutomationServer` for CDP discovery
/// (`/json/version`, `/json/list`, `/json/new`, etc.) and status checks.
public struct AutomationHTTPRequest: Sendable, Equatable {
    public let method: String
    public let path: String
    public let query: String?
    public let headers: [String: String]
    public let body: Data

    public init(
        method: String,
        path: String,
        query: String? = nil,
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.key.lowercased() == lower }?.value
    }

    /// Whether a page in a browser made this request. Browsers name the page in `Origin` or
    /// `Sec-Fetch-Site`. A page whose own host name resolves to this Mac shows that name in `Host`.
    var comesFromAWebPage: Bool {
        if header("Origin") != nil { return true }
        if let site = header("Sec-Fetch-Site"), site.lowercased() != "none" { return true }
        guard let host = header("Host")?.lowercased() else { return false }
        if host.hasPrefix("[") { return false }
        let name = host.prefix { $0 != ":" }
        return name != "localhost" && IPv4Address(String(name)) == nil
    }
}

public struct AutomationHTTPResponse: Sendable, Equatable {
    public let status: Int
    public let reason: String
    public let contentType: String
    public let body: Data

    public init(
        status: Int = 200,
        reason: String = "OK",
        contentType: String = "application/json; charset=UTF-8",
        body: Data
    ) {
        self.status = status
        self.reason = reason
        self.contentType = contentType
        self.body = body
    }

    public static func json(_ value: JSONValue, status: Int = 200, reason: String = "OK")
        -> AutomationHTTPResponse
    {
        let data = (try? value.encodeData()) ?? Data("{}".utf8)
        return AutomationHTTPResponse(status: status, reason: reason, body: data)
    }

    public static func text(_ value: String, status: Int = 200, reason: String = "OK")
        -> AutomationHTTPResponse
    {
        AutomationHTTPResponse(
            status: status,
            reason: reason,
            contentType: "text/plain; charset=UTF-8",
            body: Data(value.utf8)
        )
    }

    public static func notFound(_ message: String = "Not Found") -> AutomationHTTPResponse {
        text(message, status: 404, reason: "Not Found")
    }
}
