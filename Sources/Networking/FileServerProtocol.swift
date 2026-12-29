import Foundation
import Synchronization

/// Loads one file or directory from an FTP or SFTP server. As a URL protocol it shares response collection,
/// downloads, cancellation and the network log with HTTP. The login is part of the request's address.
final class FileServerProtocol: URLProtocol, @unchecked Sendable {
    private static let poolHeader = "File-Server-Pool"
    static let forceDownloadHeader = "File-Server-Force-Download"
    // URLSession turns Swift errors into NSError. Keep the typed question with just this request.
    private struct Attachment: Sendable {
        let pool: FileServerPool
        var challenge: FileServerTrustRequired?
    }
    private static let pools = Mutex<[String: Attachment]>([:])

    private let loading = Mutex<Task<Void, Never>?>(nil)

    /// Associates `request` with the calling session's pool without embedding the pool object in the URL.
    /// Remove the key with `removePool(_:)` once the load completes.
    static func attach(_ pool: FileServerPool, to request: inout URLRequest) -> String {
        let name = UUID().uuidString
        pools.withLock { $0[name] = Attachment(pool: pool) }
        request.setValue(name, forHTTPHeaderField: poolHeader)
        return name
    }

    @discardableResult
    static func removePool(_ name: String) -> FileServerTrustRequired? {
        pools.withLock { $0.removeValue(forKey: name)?.challenge }
    }

    private static func attachedPool(to request: URLRequest) -> FileServerPool? {
        guard let name = request.value(forHTTPHeaderField: poolHeader) else { return nil }
        return pools.withLock { $0[name]?.pool }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.isFileServerAddress ?? false
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        loading.withLock { loading in
            loading = Task {
                do {
                    try await self.load()
                    if !Task.isCancelled { self.client?.urlProtocolDidFinishLoading(self) }
                } catch {
                    if let challenge = error as? FileServerTrustRequired,
                        let name = self.request.value(forHTTPHeaderField: Self.poolHeader)
                    {
                        Self.pools.withLock { $0[name]?.challenge = challenge }
                    }
                    if !Task.isCancelled { self.client?.urlProtocol(self, didFailWithError: error) }
                }
            }
        }
    }

    override func stopLoading() {
        loading.withLock { $0?.cancel() }
    }

    private func load() async throws {
        guard let address = request.url.flatMap(FileServerAddress.init), let user = address.user
        else { throw URLError(.badURL) }
        let login = ServerLogin(user: user, password: address.password ?? "")
        if let pool = Self.attachedPool(to: request) {
            let isDirectoryHint = address.path.isEmpty || address.path.last == UInt8(ascii: "/")
            let delivered = Mutex(false)
            let canRetry: @Sendable () -> Bool = { !delivered.withLock { $0 } }
            let serve: @Sendable (any FileServerClient) async throws -> Void = { client in
                try await self.serve(
                    address: address,
                    login: login,
                    using: client,
                    markDelivered: {
                        delivered.withLock { $0 = true }
                    }
                )
            }
            if isDirectoryHint {
                try await pool.withRead(for: address, login: login, canRetry: canRetry, serve)
            } else {
                try await pool.withTransfer(
                    for: address,
                    login: login,
                    kind: .read,
                    canRetry: canRetry,
                    serve
                )
            }
            return
        }
        let connect = FileServerPool.defaultConnect
        let client: any FileServerClient =
            address.service == .sftp
            ? try await SFTPClient.logIn(to: address, as: login, expected: nil, over: connect)
            : try await FTPClient.logIn(to: address, as: login, expected: nil, over: connect)
        defer { client.close() }
        try await serve(address: address, login: login, using: client, markDelivered: {})
    }

    private func serve(
        address: FileServerAddress,
        login: ServerLogin,
        using client: any FileServerClient,
        markDelivered: () -> Void
    ) async throws {
        switch try await client.open(address.path) {
        case .directory(let path, let listing):
            let place = FilePlace.server(
                address,
                account: login.user,
                offers: client.capabilities.fileActions,
                isEncrypted: address.service != .ftp
            )
            let freeSpace: Int64?
            if client.capabilities.supportsAvailableSpace, client.isUsable {
                freeSpace = (try? await client.availableSpace(at: path)) ?? nil
            } else {
                freeSpace = nil
            }
            let enriched = listing.enriched(
                place: place,
                path: path,
                freeSpace: freeSpace,
                readAt: Date()
            )
            var fields = ["Content-Type": FileListing.mediaType]
            fields["Content-Location"] = address.url(of: path)?.absoluteString
            markDelivered()
            respond(fields)
            send(enriched.body)
        case .file(let size):
            var responded = false
            func describe(_ head: Data) {
                var fields = FileType.fields(for: address.path, startingWith: head)
                if request.value(forHTTPHeaderField: Self.forceDownloadHeader) == "1" {
                    let name = LineReply.filename(in: address.path)
                    fields["Content-Disposition"] = LineReply.attachment(named: name)
                }
                fields["Content-Length"] = size.map(String.init)
                markDelivered()
                respond(fields)
                responded = true
            }
            try await client.read { data in
                if !responded { describe(data) }
                send(data)
            }
            if !responded { describe(Data()) }
        }
    }

    private func respond(_ fields: [String: String]) {
        guard !Task.isCancelled, let url = request.url,
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: fields)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    private func send(_ data: Data) {
        if !Task.isCancelled { client?.urlProtocol(self, didLoad: data) }
    }
}

/// What a tab does with a file. File servers send no media type.
package enum FileType {
    /// Show images, HTML, XML/SVG and anything that reads as text. Save the rest.
    package static func fields(for path: Data, startingWith head: Data) -> [String: String] {
        let name = LineReply.filename(in: path)
        if let type = GopherAddress.imageType(head) { return ["Content-Type": type] }
        if isText(head) {
            return switch name.split(separator: ".").last?.lowercased() {
            case "html", "htm": ["Content-Type": "text/html"]
            case "svg": ["Content-Type": "image/svg+xml"]
            case "xhtml", "xht": ["Content-Type": "application/xhtml+xml"]
            case "xml": ["Content-Type": "application/xml"]
            case "css": ["Content-Type": "text/css"]
            case "js", "mjs", "cjs": ["Content-Type": "text/javascript"]
            case "json": ["Content-Type": "application/json"]
            case "vtt": ["Content-Type": "text/vtt"]
            default: ["Content-Type": "text/plain"]
            }
        }
        return [
            "Content-Type": "application/octet-stream",
            "Content-Disposition": LineReply.attachment(named: name),
        ]
    }

    /// MIME Sniffing §7.2: a byte order mark makes a text, and else the lack of bytes that no text has.
    private static func isText(_ head: Data) -> Bool {
        if head.starts(with: [0xFE, 0xFF]) || head.starts(with: [0xFF, 0xFE]) { return true }
        // Its first lines are text.
        if head.starts(with: "%PDF-".utf8) { return false }
        return !head.contains {
            switch $0 {
            case 0x00...0x08, 0x0B, 0x0E...0x1A, 0x1C...0x1F: true
            default: false
            }
        }
    }
}
