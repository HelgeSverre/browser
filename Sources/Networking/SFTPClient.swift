import Foundation
import Synchronization

/// Version 3 of the SSH File Transfer Protocol, the one every server speaks. It is described by
/// draft-ietf-secsh-filexfer-02.
final class SFTPClient: FileServerClient, @unchecked Sendable {
    private enum Packet: UInt8 {
        case initialize = 1
        case version = 2
        case open = 3
        case close = 4
        case read = 5
        case write = 6
        case lstat = 7
        case setStat = 9
        case openDirectory = 11
        case readDirectory = 12
        case remove = 13
        case makeDirectory = 14
        case removeDirectory = 15
        case realPath = 16
        case stat = 17
        case rename = 18
        case readLink = 19
        case status = 101
        case handle = 102
        case data = 103
        case name = 104
        case attributes = 105
        case extended = 200
        case extendedReply = 201
    }

    private enum Status {
        static let ok: UInt32 = 0
        static let end: UInt32 = 1
        static let noSuchFile: UInt32 = 2
        static let permissionDenied: UInt32 = 3
        static let failure: UInt32 = 4
        static let opUnsupported: UInt32 = 8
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
    private static let writeSize: Int = 32 << 10
    private static let readsAhead = 32
    private static let writesAhead = 16

    private let connection: SSHConnection
    private let usable = Mutex(true)
    private let closed = Mutex(false)
    private let openTransfer = Mutex(false)
    private var lastRequest: UInt32 = 0
    /// Replies that arrived before the one awaited.
    private var replies: [UInt32: (kind: Packet, body: SSHReader)] = [:]
    private var file: Data?
    private var fileReadOffset: UInt64 = 0
    private(set) var capabilities = FileServerCapabilities(sftpVersion: 3, extensions: [:])

    var isUsable: Bool { usable.withLock { $0 } && !closed.withLock { $0 } }
    var hasOpenTransfer: Bool { openTransfer.withLock { $0 } }

    private init(_ connection: SSHConnection) { self.connection = connection }

    deinit { close() }

    static func logIn(
        to address: FileServerAddress,
        as login: ServerLogin,
        expected: String?,
        over connect: StreamConnector
    ) async throws -> SFTPClient {
        let trust = try FileServerTrust(address, expected: expected)
        let connection = try await SSHConnection.open(
            connect(address.host, address.port, .none),
            trust: trust
        )
        do {
            try await connection.logIn(login)
            try await connection.startSubsystem("sftp")
            let client = SFTPClient(connection)
            var hello = SSHWriter()
            hello.byte(Packet.initialize.rawValue)
            hello.uint32(3)
            try await client.send(hello)
            var (kind, body) = try await client.receive()
            guard kind == .version else { throw URLError(.badServerResponse) }
            let version = try body.uint32()
            var extensions: [String: String] = [:]
            while body.hasRemaining {
                let name = try body.text()
                let value = try body.text()
                extensions[name] = value
            }
            client.capabilities = FileServerCapabilities(sftpVersion: version, extensions: extensions)
            return client
        } catch {
            connection.close()
            throw error
        }
    }

    func close() {
        usable.withLock { $0 = false }
        openTransfer.withLock { $0 = false }
        let shouldClose = closed.withLock { state -> Bool in
            if state { return false }
            state = true
            return true
        }
        if shouldClose { connection.close() }
    }

    private func markUnusable() {
        usable.withLock { $0 = false }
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
        fileReadOffset = 0
        openTransfer.withLock { $0 = true }
        return .file(size: attributes.size)
    }

    func openForRead(at path: Data, offset: UInt64) async throws -> Int64? {
        var resolved = path
        if resolved.isEmpty {
            var names = try await reply(to: request(.realPath) { $0.string(".") }, as: .name)
            _ = try names.uint32()
            resolved = try names.string()
        }
        var stat = try await reply(to: request(.stat) { $0.string(resolved) }, as: .attributes)
        let attributes = try Self.attributes(&stat)
        guard attributes.kind != .directory else {
            throw URLError(.fileIsDirectory)
        }
        var opened = try await reply(
            to: request(.open) {
                $0.string(resolved)
                $0.uint32(1)  // SSH_FXF_READ
                $0.uint32(0)
            },
            as: .handle
        )
        file = try opened.string()
        fileReadOffset = offset
        openTransfer.withLock { $0 = true }
        return attributes.size
    }

    func read(_ deliver: (Data) throws -> Void) async throws {
        guard let handle = file else {
            openTransfer.withLock { $0 = false }
            return
        }
        let startOffset = fileReadOffset
        file = nil
        fileReadOffset = 0
        defer { openTransfer.withLock { $0 = false } }
        func ask(_ offset: UInt64, _ size: UInt32) async throws -> UInt32 {
            try await request(.read) {
                $0.string(handle)
                $0.uint64(offset)
                $0.uint32(size)
            }
        }
        var offset: UInt64 = startOffset
        var waiting: [(request: UInt32, offset: UInt64, size: UInt32)] = []
        var failure: (any Error)?
        do {
            while true {
                try Task.checkCancellation()
                while waiting.count < Self.readsAhead {
                    waiting.append((try await ask(offset, Self.readSize), offset, Self.readSize))
                    offset += UInt64(Self.readSize)
                }
                let next = waiting.removeFirst()
                var (kind, body) = try await reply(to: next.request)
                if kind == .status, try Self.status(&body).code == Status.end { break }
                guard kind == .data else { throw try Self.error(kind, body) }
                let data = try body.string()
                guard !data.isEmpty else { break }
                try deliver(data)
                let missing = next.size - min(next.size, UInt32(data.count))
                if missing > 0 {
                    // A server may send less than asked for before the end. The rest comes before what follows.
                    let start = next.offset + UInt64(data.count)
                    waiting.insert((try await ask(start, missing), start, missing), at: 0)
                }
            }
        } catch {
            failure = error
        }
        if Task.isCancelled {
            markUnusable()
        } else {
            await closeHandle(handle)
            // Drain replies for any pipelined reads that were already on the wire so the next command
            // starts with an empty reply buffer.
            await drainReplies(for: waiting.map(\.request))
        }
        if let failure { throw failure }
    }

    func writeFile(
        at path: Data,
        offset: UInt64,
        source: @Sendable () async throws -> Data?
    ) async throws {
        // SSH_FXF_WRITE (0x2) | SSH_FXF_CREAT (0x8), adding SSH_FXF_TRUNC (0x10) only when starting at 0.
        let flags: UInt32 = offset == 0 ? (0x2 | 0x8 | 0x10) : (0x2 | 0x8)
        var opened = try await reply(
            to: request(.open) {
                $0.string(path)
                $0.uint32(flags)
                $0.uint32(0)
            },
            as: .handle
        )
        let handle = try opened.string()
        openTransfer.withLock { $0 = true }
        defer { openTransfer.withLock { $0 = false } }

        var writeOffset = offset
        var pending: [UInt32] = []
        var failure: (any Error)?
        do {
            while let chunk = try await source() {
                try Task.checkCancellation()
                var cursor = chunk.startIndex
                while cursor < chunk.endIndex {
                    try Task.checkCancellation()
                    let end =
                        chunk.index(cursor, offsetBy: Self.writeSize, limitedBy: chunk.endIndex)
                        ?? chunk.endIndex
                    let slice = Data(chunk[cursor..<end])
                    let reqID = try await request(.write) {
                        $0.string(handle)
                        $0.uint64(writeOffset)
                        $0.string(slice)
                    }
                    pending.append(reqID)
                    writeOffset += UInt64(slice.count)
                    cursor = end
                    if pending.count >= Self.writesAhead {
                        try await expectOK(to: pending.removeFirst())
                    }
                }
            }
            while !pending.isEmpty {
                try await expectOK(to: pending.removeFirst())
            }
        } catch {
            failure = error
        }
        if Task.isCancelled {
            markUnusable()
        } else {
            await drainReplies(for: pending)
            await closeHandle(handle)
        }
        if let failure { throw failure }
    }

    func setModifiedTime(_ date: Date, at path: Data) async throws {
        let epoch = UInt32(clamping: Int64(date.timeIntervalSince1970))
        let id = try await request(.setStat) {
            $0.string(path)
            $0.uint32(0x8)  // SSH_FILEXFER_ATTR_ACMODTIME
            $0.uint32(epoch)  // atime
            $0.uint32(epoch)  // mtime
        }
        try await expectOK(to: id)
    }

    func availableSpace(at path: Data?) async throws -> Int64? {
        guard capabilities.supportsAvailableSpace else { return nil }
        let target = path.flatMap { $0.isEmpty ? nil : $0 } ?? Data(".".utf8)
        let id = try await request(.extended) {
            $0.string("statvfs@openssh.com")
            $0.string(target)
        }
        var (kind, body) = try await reply(to: id)
        if kind == .status { return nil }
        guard kind == .extendedReply else { throw URLError(.badServerResponse) }
        // OpenSSH statvfs reply: bsize, frsize, blocks, bfree, bavail, ...
        _ = try body.uint64()
        let fragmentSize = try body.uint64()
        _ = try body.uint64()
        _ = try body.uint64()
        let availableBlocks = try body.uint64()
        let (product, overflow) = fragmentSize.multipliedReportingOverflow(by: availableBlocks)
        return overflow ? Int64.max : Int64(exactly: product)
    }

    func readLink(at path: Data) async throws -> Data? {
        let id = try await request(.readLink) { $0.string(path) }
        var (kind, body) = try await reply(to: id)
        if kind == .status { return nil }
        guard kind == .name else { throw URLError(.badServerResponse) }
        let count = try body.uint32()
        guard count > 0 else { return nil }
        return try body.string()
    }

    func listDirectory(at path: Data) async throws -> (path: Data, listing: FileListing) {
        var resolved = path
        if resolved.isEmpty {
            var names = try await reply(to: request(.realPath) { $0.string(".") }, as: .name)
            _ = try names.uint32()
            resolved = try names.string()
        }
        return (resolved.asDirectory, try await list(resolved))
    }

    func entryInfo(at path: Data, followLinks: Bool) async throws -> FileListing.Entry? {
        let target = path.isEmpty ? Data(".".utf8) : path
        let packet: Packet = followLinks ? .stat : .lstat
        let id = try await request(packet) { $0.string(target) }
        var (kind, body) = try await reply(to: id)
        if kind == .status {
            var statusCopy = body
            if try Self.status(&statusCopy).code == Status.noSuchFile { return nil }
            throw try Self.error(kind, body)
        }
        guard kind == .attributes else { throw URLError(.badServerResponse) }
        let attributes = try Self.attributes(&body)
        let slash = UInt8(ascii: "/")
        let trimmed = target.last == slash && target.count > 1 ? Data(target.dropLast()) : target
        let baseName =
            trimmed.lastIndex(of: slash).map { Data(trimmed[trimmed.index(after: $0)...]) } ?? trimmed
        return FileListing.Entry(
            name: baseName,
            kind: attributes.kind,
            size: attributes.kind == .file ? attributes.size : nil,
            modified: attributes.modified.map(FileTime.instant),
            mode: attributes.permissions.map { UInt16($0 & 0o7777) },
            owner: attributes.user.map(String.init),
            group: attributes.group.map(String.init)
        )
    }

    func makeDirectory(at path: Data) async throws {
        let id = try await request(.makeDirectory) {
            $0.string(path)
            $0.uint32(0)  // Default server attributes.
        }
        try await expectOK(to: id)
    }

    func rename(from source: Data, to destination: Data, replaceExisting: Bool) async throws {
        let id: UInt32
        if replaceExisting && capabilities.supportsPosixRename {
            id = try await request(.extended) {
                $0.string("posix-rename@openssh.com")
                $0.string(source)
                $0.string(destination)
            }
        } else {
            id = try await request(.rename) {
                $0.string(source)
                $0.string(destination)
            }
        }
        try await expectOK(to: id)
    }

    func removeFile(at path: Data) async throws {
        let id = try await request(.remove) { $0.string(path) }
        try await expectOK(to: id)
    }

    func removeDirectory(at path: Data) async throws {
        let id = try await request(.removeDirectory) { $0.string(path) }
        try await expectOK(to: id)
    }

    func setMode(_ mode: UInt16, at path: Data) async throws {
        let id = try await request(.setStat) {
            $0.string(path)
            $0.uint32(0x4)  // SSH_FILEXFER_ATTR_PERMISSIONS
            $0.uint32(UInt32(mode & 0o7777))
        }
        try await expectOK(to: id)
    }

    func copyData(from source: Data, to destination: Data, replaceExisting: Bool) async throws {
        guard capabilities.supportsCopyData else {
            throw URLError(.unsupportedURL, saying: "This server does not offer copy-data.")
        }
        var readOpened = try await reply(
            to: request(.open) {
                $0.string(source)
                $0.uint32(0x1)  // SSH_FXF_READ
                $0.uint32(0)
            },
            as: .handle
        )
        let readHandle = try readOpened.string()
        let writeFlags: UInt32 = replaceExisting ? (0x2 | 0x8 | 0x10) : (0x2 | 0x8 | 0x20)
        var writeHandle: Data?
        do {
            var writeOpened = try await reply(
                to: request(.open) {
                    $0.string(destination)
                    $0.uint32(writeFlags)
                    $0.uint32(0)
                },
                as: .handle
            )
            let handle = try writeOpened.string()
            writeHandle = handle
            let copyID = try await request(.extended) {
                $0.string("copy-data")
                $0.string(readHandle)
                $0.uint64(0)  // read-offset
                $0.uint64(0)  // data-length: 0 copies until EOF
                $0.string(handle)
                $0.uint64(0)  // write-offset
            }
            try await expectOK(to: copyID)
            await closeHandle(handle)
            writeHandle = nil
            await closeHandle(readHandle)
        } catch {
            if let writeHandle { await closeHandle(writeHandle) }
            await closeHandle(readHandle)
            throw error
        }
    }

    private func expectOK(to requestID: UInt32) async throws {
        var (kind, body) = try await reply(to: requestID)
        guard kind == .status else { throw URLError(.badServerResponse) }
        let (code, message) = try Self.status(&body)
        guard code == Status.ok else {
            throw Self.statusError(code: code, message: message)
        }
    }

    private func closeHandle(_ handle: Data) async {
        guard isUsable else { return }
        do {
            let id = try await request(.close) { $0.string(handle) }
            _ = try await reply(to: id)
        } catch {
            markUnusable()
        }
    }

    private func drainReplies(for requests: [UInt32]) async {
        for id in requests {
            guard isUsable else { return }
            do {
                _ = try await reply(to: id)
            } catch {
                markUnusable()
                return
            }
        }
    }

    private func list(_ path: Data) async throws -> FileListing {
        var opened = try await reply(to: request(.openDirectory) { $0.string(path) }, as: .handle)
        let handle = try opened.string()
        var entries: [FileListing.Entry] = []
        var failure: (any Error)?
        do {
            while true {
                try Task.checkCancellation()
                var (kind, body) = try await reply(to: request(.readDirectory) { $0.string(handle) })
                if kind == .status, try Self.status(&body).code == Status.end { break }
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
        } catch {
            failure = error
        }
        if Task.isCancelled {
            markUnusable()
        } else {
            await closeHandle(handle)
        }
        if let failure { throw failure }
        return FileListing(entries)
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
        do {
            try await connection.write(packet.data)
        } catch {
            markUnusable()
            throw error
        }
    }

    private func receive() async throws -> (kind: Packet, body: SSHReader) {
        do {
            var length = SSHReader(try await connection.read(4))
            let packet = try await connection.read(Int(try length.uint32()))
            guard let kind = packet.first.flatMap(Packet.init(rawValue:)) else {
                markUnusable()
                throw URLError(.badServerResponse)
            }
            return (kind, SSHReader(packet.dropFirst()))
        } catch {
            markUnusable()
            throw error
        }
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
        return statusError(code: code, message: message)
    }

    private static func statusError(code: UInt32, message: String) -> URLError {
        let reason: URLError.Code =
            switch code {
            case Status.noSuchFile: .fileDoesNotExist
            case Status.permissionDenied: .noPermissionsToReadFile
            case Status.opUnsupported: .unsupportedURL
            default: .badServerResponse
            }
        return URLError(reason, saying: message)
    }
}
