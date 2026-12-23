import Foundation

/// The address of a file or directory on an FTP or SFTP server.
package struct FileServerAddress: Equatable, Sendable {
    package enum Service: String, CaseIterable, Sendable {
        case ftp
        /// Explicit FTPS: the connection starts as FTP and changes to TLS before the login.
        case ftpes
        /// Implicit FTPS: TLS from the start.
        case ftps
        /// A protocol of its own that runs over SSH.
        case sftp

        var defaultPort: Int {
            switch self {
            case .ftp, .ftpes: 21
            case .ftps: 990
            case .sftp: 22
            }
        }
    }

    package let service: Service
    package let host: String
    package let port: Int
    package let user: String?
    package let password: String?
    /// As the server spells it, in bytes. For FTP it starts in the login directory (RFC 1738 §3.2.2),
    /// unless it has a slash of its own. For SFTP it is absolute, and empty for the login directory.
    let path: Data

    /// Nil for an address that names no server, or whose parts would end a command line early.
    package init?(_ url: URL) {
        guard let service = url.scheme.flatMap({ Service(rawValue: $0.lowercased()) }),
            let host = url.serverName, !host.isEmpty, url.port.map({ UInt16(exactly: $0) != nil }) ?? true
        else { return nil }
        // Neither protocol has queries, so a `?` belongs to the name.
        let address = url.absoluteString.utf8.prefix { $0 != UInt8(ascii: "#") }
        let slash = UInt8(ascii: "/")
        let spelled = address.dropFirst(service.rawValue.utf8.count + 3)
            .drop { $0 != slash && $0 != UInt8(ascii: "?") }
        guard var path = PercentEncoding.decode(spelled) else { return nil }
        if service != .sftp {
            if path.first == slash { path.removeFirst() }
            // RFC 1738 §3.2.2 ends a path with its transfer type. Every transfer here is binary.
            if path.suffix(7).starts(with: ";type=".utf8) { path.removeLast(7) }
        }
        let user = url.user(percentEncoded: false)
        let password = url.password(percentEncoded: false)
        guard Self.isLine(path), Self.isLine((user ?? "").utf8), Self.isLine((password ?? "").utf8)
        else { return nil }
        self.service = service
        self.host = host.lowercased()
        port = url.port ?? service.defaultPort
        self.user = user?.isEmpty == false ? user : nil
        self.password = password
        self.path = Data(path)
    }

    /// Names the server among saved logins.
    package var server: String {
        let name = host.contains(":") ? "[\(host)]" : host
        return "\(service.rawValue)://\(name)" + (port == service.defaultPort ? "" : ":\(port)")
    }

    var isDefaultPort: Bool { port == service.defaultPort }

    /// The address without the login.
    package var url: URL? { url(of: path) }

    /// The address of another path on this server, without the login.
    func url(of path: Data) -> URL? {
        URL(string: server + Self.encode(path, service))
    }

    /// The path as a person reads it. An FTP path starts in the login directory.
    package var directory: Data { path.first == UInt8(ascii: "/") ? path : Data("/".utf8) + path }

    /// The directory above this one. Nil at the root, and in the login directory of an FTP server, which
    /// does not say where that is.
    package var parent: URL? {
        let slash = UInt8(ascii: "/")
        let name = path.last == slash ? path.dropLast() : path
        guard !name.isEmpty else { return nil }
        return url(of: Data(name.lastIndex(of: slash).map { name[...$0] } ?? Data()))
    }

    /// The address of an entry of this directory.
    package func url(of entry: FileListing.Entry) -> URL? {
        let path = path.isEmpty ? path : path.asDirectory
        return url(of: path + (entry.kind == .directory ? entry.name.asDirectory : entry.name))
    }

    func url(with login: ServerLogin) -> URL? {
        let (user, password) = (Self.encode(login.user), Self.encode(login.password))
        let address = server.replacingOccurrences(of: "://", with: "://\(user):\(password)@")
        return URL(string: address + Self.encode(path, service))
    }

    private static func encode(_ text: String) -> String {
        PercentEncoding.encode(text.utf8, keeping: "-._~")
    }

    private static func encode(_ path: Data, _ service: Service) -> String {
        let encoded = PercentEncoding.encode(path, keeping: "-._~!$'()*,=:@/")
        guard service != .sftp else { return encoded }
        return encoded.hasPrefix("/") ? "/%2F" + encoded.dropFirst() : "/" + encoded
    }

    private static func isLine(_ bytes: some Sequence<UInt8>) -> Bool {
        bytes.allSatisfy { $0 != 0x00 && $0 != 0x0A && $0 != 0x0D }
    }
}

extension URL {
    /// Whether the address names an FTP or SFTP server. `FileServerAddress` checks the rest.
    public var isFileServerAddress: Bool {
        scheme.flatMap { FileServerAddress.Service(rawValue: $0.lowercased()) } != nil
            && host?.isEmpty == false
    }
}
