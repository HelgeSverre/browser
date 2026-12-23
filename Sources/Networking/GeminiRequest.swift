import Foundation

/// A request for a `gemini:` address, by version 0.24.1 of the protocol.
struct GeminiRequest: LineExchange {
    static let defaultPort = 1965
    private static let longestAddress = 1024

    /// Where to connect: the server of the address, or the proxy.
    let host: String
    let port: Int
    let request: Data
    let security: LineSecurity
    /// Names the server connected to among those already visited.
    var server: String { "\(host):\(port)" }
    private let path: Data

    /// Nil for an address that a server must reject: one with a user name or over 1024 bytes.
    init?(_ url: URL, over connection: GeminiConnection = GeminiConnection()) {
        guard url.isGeminiAddress, url.user == nil, url.password == nil, let host = url.serverName,
            url.port.map({ UInt16(exactly: $0) != nil }) ?? true
        else { return nil }
        let rest = url.absoluteString.prefix { $0 != "#" }.dropFirst("gemini://".count)
        let authority = rest.prefix { $0 != "/" && $0 != "?" }
        let target = rest[authority.endIndex...]
        let address =
            "gemini://" + authority.lowercased() + (target.first == "/" ? target : "/" + target)
        guard !authority.contains("@"), address.utf8.count <= Self.longestAddress,
            address.utf8.allSatisfy({ (0x21...0x7E).contains($0) })
        else { return nil }
        self.host = connection.proxy?.host ?? host.lowercased()
        port = connection.proxy?.port ?? url.port ?? Self.defaultPort
        request = Data((address + "\r\n").utf8)
        security = .tls(connection)
        path = Data((url.path(percentEncoded: false)).utf8)
    }

    func ends(with tail: Data) -> Bool { false }

    func reply(startingWith head: Data, isComplete: Bool) throws(URLError) -> LineReply? {
        guard let end = head.firstIndex(of: UInt8(ascii: "\n")) else {
            if isComplete { throw URLError(.badServerResponse) }
            return nil
        }
        let line = String(decoding: head[..<end], as: UTF8.self)
        guard let header = GeminiReply(line: line.last == "\r" ? String(line.dropLast()) : line)
        else { throw URLError(.badServerResponse) }
        var fields = header.fields
        guard header.kind == .success else { return LineReply(fields: fields, body: Data()) }
        guard let type = MediaType.extract(from: [header.message])?.essence
        else { throw URLError(.badServerResponse) }
        fields["Content-Type"] = header.message
        if !Self.isDocument(type) {
            fields["Content-Disposition"] = LineReply.attachment(named: LineReply.filename(in: path))
        }
        return LineReply(fields: fields, body: Data(head[head.index(after: end)...]))
    }

    /// Whether a tab shows the type. Save every other one.
    private static func isDocument(_ type: String) -> Bool {
        type.hasPrefix("text/") || type.hasPrefix("image/")
            || ["/json", "+json", "/xml", "+xml"].contains(where: type.hasSuffix)
    }
}

/// The status line of a reply.
package struct GeminiReply: Equatable, Sendable {
    /// The first digit. A client treats an undefined status by it.
    package enum Kind: Int, Sendable {
        case input = 1
        case success, redirect, temporaryFailure, permanentFailure, certificateNeeded
    }

    package static let sensitiveInput = 11

    package let status: Int
    package let kind: Kind
    /// The prompt, media type, address or explanation, depending on the kind.
    package let message: String

    package init?(line: String) {
        let code = line.prefix(2)
        let message = line.dropFirst(2)
        guard code.utf8.count == 2, code.utf8.allSatisfy((0x30...0x39).contains), let status = Int(code),
            let kind = Kind(rawValue: status / 10), message.isEmpty || message.first == " "
        else { return nil }
        self.status = status
        self.kind = kind
        self.message = message.trimmingCharacters(in: .whitespaces)
    }

    private static let field = "Gemini-Reply"

    /// Header values are Latin-1, and a prompt may be any text.
    var fields: [String: String] {
        let line = "\(status) \(message)"
        return [Self.field: line.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""]
    }

    init?(_ response: HTTPURLResponse) {
        guard let line = response.value(forHTTPHeaderField: Self.field)?.removingPercentEncoding
        else { return nil }
        self.init(line: line)
    }
}

extension URL {
    /// Whether the address names a Gemini server. `GeminiRequest` checks the rest.
    public var isGeminiAddress: Bool {
        scheme?.lowercased() == "gemini" && host?.isEmpty == false
    }

    /// The same address with `text` as its query, which is how a client answers a prompt.
    package func answering(with text: String) -> URL? {
        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        let query = text.replacingOccurrences(of: "\r\n", with: "\n")
            .addingPercentEncoding(withAllowedCharacters: unreserved)
        return query.flatMap { URL(string: absoluteString.prefix { $0 != "?" && $0 != "#" } + "?" + $0) }
    }

    /// The host without the brackets of an IPv6 address.
    var serverName: String? {
        host(percentEncoded: false)?.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }
}
