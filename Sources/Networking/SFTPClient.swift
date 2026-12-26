import Foundation

/// Version 3 of the SSH File Transfer Protocol, the one every server speaks. It is described by
/// draft-ietf-secsh-filexfer-02.
final class SFTPClient: FileServerClient {
    private enum Packet: UInt8 {
        case initialize = 1
        case version = 2
        case open = 3
        case read = 5
        case openDirectory = 11
        case readDirectory = 12
        case realPath = 16
        case stat = 17
        case status = 101
        case handle = 102
        case data = 103
        case name = 104
        case attributes = 105
    }

    private enum Status {
        static let end: UInt32 = 1
        static let noSuchFile: UInt32 = 2
        static let permissionDenied: UInt32 = 3
    }

    private struct Attributes {
        var size: Int64?
        var user: UInt32?
        var group: UInt32?
        var permissions: UInt32?
        var modified: Date?

        var kind: FileListing.Entry.Kind {
            switch (permissions ?? 0) & 0o170000 {
            // A server may leave the kind out.
            case 0, 0o100000: .file
            case 0o040000: .directory
            case 0o120000: .link
            default: .other
            }
        }
    }

    /// Every server answers a request of this size. Asking for several at once keeps a distant one busy.
    private static let readSize: UInt32 = 32 << 10
    private static let readsAhead = 32

    private let connection: SSHConnection
    private var lastRequest: UInt32 = 0
    /// Replies that arrived before the one awaited.
    private var replies: [UInt32: (kind: Packet, body: SSHReader)] = [:]
    private var file: Data?

    private init(_ connection: SSHConnection) { self.connection = connection }

    static func logIn(
        to address: FileServerAddress,
        as login: ServerLogin,
        over connect: StreamConnector
    ) async throws -> SFTPClient {
        let connection = try await SSHConnection.open(connect(address.host, address.port, .none))
        try await connection.logIn(login)
        try await connection.startSubsystem("sftp")
        let client = SFTPClient(connection)
        var hello = SSHWriter()
        hello.byte(Packet.initialize.rawValue)
        hello.uint32(3)
        try await client.send(hello)
        guard try await client.receive().kind == .version else { throw URLError(.badServerResponse) }
        return client
    }

    // MARK: Files

    func open(_ path: Data) async throws -> FileServerItem {
        var path = path
        if path.isEmpty {
            var names = try await reply(to: request(.realPath) { $0.string(".") }, as: .name)
            _ = try names.uint32()
            path = try names.string()
        }
        var stat = try await reply(to: request(.stat) { $0.string(path) }, as: .attributes)
        let attributes = try Self.attributes(&stat)
        if attributes.kind == .directory {
            return .directory(path: path.asDirectory, try await list(path))
        }
        var opened = try await reply(
            to: request(.open) {
                $0.string(path)
                $0.uint32(1)  // Read.
                $0.uint32(0)  // No attributes.
            },
            as: .handle
        )
        file = try opened.string()
        return .file(size: attributes.size)
    }

    func read(_ deliver: (Data) throws -> Void) async throws {
        guard let file else { return }
        func ask(_ offset: UInt64, _ size: UInt32) async throws -> UInt32 {
            try await request(.read) {
                $0.string(file)
                $0.uint64(offset)
                $0.uint32(size)
            }
        }
        var offset: UInt64 = 0
        var waiting: [(request: UInt32, offset: UInt64, size: UInt32)] = []
        while true {
            while waiting.count < Self.readsAhead {
                waiting.append((try await ask(offset, Self.readSize), offset, Self.readSize))
                offset += UInt64(Self.readSize)
            }
            let next = waiting.removeFirst()
            var (kind, body) = try await reply(to: next.request)
            if kind == .status, try Self.status(&body).code == Status.end { return }
            guard kind == .data else { throw try Self.error(kind, body) }
            let data = try body.string()
            guard !data.isEmpty else { return }
            try deliver(data)
            let missing = next.size - min(next.size, UInt32(data.count))
            if missing > 0 {
                // A server may send less than asked for before the end. The rest comes before what follows.
                let start = next.offset + UInt64(data.count)
                waiting.insert((try await ask(start, missing), start, missing), at: 0)
            }
        }
    }

    private func list(_ path: Data) async throws -> FileListing {
        var opened = try await reply(to: request(.openDirectory) { $0.string(path) }, as: .handle)
        let handle = try opened.string()
        var entries: [FileListing.Entry] = []
        while true {
            var (kind, body) = try await reply(to: request(.readDirectory) { $0.string(handle) })
            if kind == .status, try Self.status(&body).code == Status.end { return FileListing(entries) }
            guard kind == .name else { throw try Self.error(kind, body) }
            for _ in 0..<(try body.uint32()) {
                let name = try body.string()
                // The same entry as `ls -l` writes it, the only place with names for the owner and group.
                let line = FileListing.entry(unix: try body.string())
                let attributes = try Self.attributes(&body)
                entries.append(
                    FileListing.Entry(
                        name: name,
                        kind: attributes.kind,
                        size: attributes.kind == .file ? attributes.size : nil,
                        modified: attributes.modified.map(FileTime.instant),
                        mode: attributes.permissions.map { UInt16($0 & 0o7777) },
                        owner: line?.owner ?? attributes.user.map(String.init),
                        group: line?.group ?? attributes.group.map(String.init)
                    )
                )
            }
        }
    }

    private static func attributes(_ body: inout SSHReader) throws -> Attributes {
        var result = Attributes()
        let flags = try body.uint32()
        if flags & 0x1 != 0 { result.size = Int64(exactly: try body.uint64()) }
        if flags & 0x2 != 0 {
            result.user = try body.uint32()
            result.group = try body.uint32()
        }
        if flags & 0x4 != 0 { result.permissions = try body.uint32() }
        if flags & 0x8 != 0 {
            _ = try body.uint32()
            result.modified = Date(timeIntervalSince1970: Double(try body.uint32()))
        }
        if flags & 0x8000_0000 != 0 {
            for _ in 0..<(try body.uint32()) {
                _ = try body.string()
                _ = try body.string()
            }
        }
        return result
    }

    // MARK: Requests

    private func request(_ kind: Packet, _ details: (inout SSHWriter) -> Void) async throws -> UInt32 {
        lastRequest &+= 1
        var message = SSHWriter()
        message.byte(kind.rawValue)
        message.uint32(lastRequest)
        details(&message)
        try await send(message)
        return lastRequest
    }

    private func send(_ message: SSHWriter) async throws {
        var packet = SSHWriter()
        packet.string(message.data)
        try await connection.write(packet.data)
    }

    private func receive() async throws -> (kind: Packet, body: SSHReader) {
        var length = SSHReader(try await connection.read(4))
        let packet = try await connection.read(Int(try length.uint32()))
        guard let kind = packet.first.flatMap(Packet.init(rawValue:)) else {
            throw URLError(.badServerResponse)
        }
        return (kind, SSHReader(packet.dropFirst()))
    }

    private func reply(to request: UInt32) async throws -> (kind: Packet, body: SSHReader) {
        while true {
            if let reply = replies.removeValue(forKey: request) { return reply }
            var (kind, body) = try await receive()
            let answered = try body.uint32()
            replies[answered] = (kind, body)
        }
    }

    private func reply(to request: UInt32, as expected: Packet) async throws -> SSHReader {
        let (kind, body) = try await reply(to: request)
        guard kind == expected else { throw try Self.error(kind, body) }
        return body
    }

    private static func status(_ body: inout SSHReader) throws -> (code: UInt32, message: String) {
        (try body.uint32(), (try? body.text()) ?? "")
    }

    private static func error(_ kind: Packet, _ body: SSHReader) throws -> URLError {
        var body = body
        guard kind == .status else { return URLError(.badServerResponse) }
        let (code, message) = try status(&body)
        let reason: URLError.Code =
            switch code {
            case Status.noSuchFile: .fileDoesNotExist
            case Status.permissionDenied: .noPermissionsToReadFile
            default: .badServerResponse
            }
        return URLError(reason, saying: message)
    }
}
