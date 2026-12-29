import Foundation
import Synchronization

/// FTP by RFC 959, with the data connections of RFC 2428 and the TLS of RFC 4217. The client opens every data
/// connection (passive mode).
final class FTPClient: FileServerClient, @unchecked Sendable {
    private struct Streams {
        var control: (any ByteStream)?
        var data: (any ByteStream)?
        var closed = false
    }

    private let address: FileServerAddress
    private let connect: StreamConnector
    private let trust: FileServerTrust
    private let control: any ByteStream
    private let streams: Mutex<Streams>
    private let usable = Mutex(true)
    private let openTransfer = Mutex(false)
    private var received = Data()
    private(set) var capabilities = FileServerCapabilities.ftpDefault
    /// The directory returned by `PWD` right after login, or `nil` if the server refused `PWD`.
    private(set) var loginDirectory: Data?
    /// Tracks the server's current working directory when known. `nil` forces a reset to `loginDirectory`.
    private var currentDirectory: Data?

    var isUsable: Bool { usable.withLock { $0 } && !streams.withLock { $0.closed } }
    var hasOpenTransfer: Bool { openTransfer.withLock { $0 } }

    private init(_ address: FileServerAddress, expected: String?, _ connect: @escaping StreamConnector) throws
    {
        self.address = address
        self.connect = connect
        trust = try FileServerTrust(address, expected: expected)
        let security: StreamSecurity =
            switch address.service {
            case .ftps: .tls(trust)
            case .ftpes: .explicitTLS(trust)
            default: .none
            }
        let stream = try connect(address.host, address.port, security)
        control = stream
        streams = Mutex(Streams(control: stream))
    }

    deinit {
        close()
    }

    static func logIn(
        to address: FileServerAddress,
        as login: ServerLogin,
        expected: String?,
        over connect: @escaping StreamConnector
    ) async throws -> FTPClient {
        let client = try FTPClient(address, expected: expected, connect)
        do {
            try await client.logIn(login)
            return client
        } catch {
            client.close()
            throw error
        }
    }

    private func logIn(_ login: ServerLogin) async throws {
        if address.service != .ftpes {
            let greeting = try await finalReply()
            guard greeting.code == 220 else { throw greeting.error }
        }
        var reply = try await send("USER \(login.user)")
        if reply.code == 331 { reply = try await send("PASS \(login.password)") }
        guard reply.isPositive else {
            throw URLError(
                reply.code == 530 ? .userAuthenticationRequired : .badServerResponse,
                userInfo: [
                    NSLocalizedDescriptionKey: reply.text,
                    FTPReply.codeUserInfoKey: reply.code,
                ]
            )
        }
        if address.service != .ftp {
            // RFC 4217 §9: encrypt the data connections too.
            for command in ["PBSZ 0", "PROT P"] {
                let reply = try await send(command)
                guard reply.isPositive else { throw reply.error }
            }
        }
        let features = try await send("FEAT")
        capabilities =
            features.isPositive ? FileServerCapabilities(ftpFeaturesReply: features.text) : .ftpDefault
        let binary = try await send("TYPE I")
        guard binary.isPositive else { throw binary.error }
        let pwd = try await send("PWD")
        if let directory = pwd.directoryPath {
            loginDirectory = directory
            currentDirectory = directory
        }
    }

    // MARK: Files

    func open(_ path: Data) async throws -> FileServerItem {
        if path.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        if path.isEmpty || path.last == UInt8(ascii: "/") { return try await list(path) }
        let size = try await send("SIZE", path)
        try await openDataConnection()
        let reply: FTPReply
        do {
            reply = try await send("RETR", path)
        } catch {
            closeDataConnection()
            markUnusable()
            throw error
        }
        if (100..<200).contains(reply.code) {
            openTransfer.withLock { $0 = true }
            return .file(size: size.code == 213 ? Int64(size.text.trimmingCharacters(in: .whitespaces)) : nil)
        }
        closeDataConnection()
        // A link or a typed address may name a directory without the slash.
        guard try await send("CWD", path).isPositive else { throw reply.error }
        let changedRelative = path.first != UInt8(ascii: "/")
        currentDirectory = changedRelative ? nil : path
        let listing = try await listCurrentDirectory()
        if changedRelative, loginDirectory == nil { markUnusable() }
        return .directory(path: path.asDirectory, listing)
    }

    func openForRead(at path: Data, offset: UInt64) async throws -> Int64? {
        try Self.validateCommandPath(path)
        if path.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        let size = try await send("SIZE", path)
        try await openDataConnection()
        if offset > 0 {
            guard capabilities.supportsResume else {
                closeDataConnection()
                throw URLError(.unsupportedURL, saying: "This server does not support resuming transfers.")
            }
            let rest: FTPReply
            do {
                rest = try await send("REST \(offset)")
            } catch {
                closeDataConnection()
                markUnusable()
                throw error
            }
            guard (300..<400).contains(rest.code) else {
                closeDataConnection()
                throw rest.error
            }
        }
        let reply: FTPReply
        do {
            reply = try await send("RETR", path)
        } catch {
            closeDataConnection()
            markUnusable()
            throw error
        }
        if (100..<200).contains(reply.code) {
            openTransfer.withLock { $0 = true }
            return size.code == 213 ? Int64(size.text.trimmingCharacters(in: .whitespaces)) : nil
        }
        closeDataConnection()
        throw reply.error
    }

    func writeFile(
        at path: Data,
        offset: UInt64,
        source: @Sendable () async throws -> Data?
    ) async throws {
        try Self.validateCommandPath(path)
        if path.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        try await openDataConnection()
        if offset > 0 {
            guard capabilities.supportsResume else {
                closeDataConnection()
                throw URLError(.unsupportedURL, saying: "This server does not support resuming transfers.")
            }
            let rest: FTPReply
            do {
                rest = try await send("REST \(offset)")
            } catch {
                closeDataConnection()
                markUnusable()
                throw error
            }
            guard (300..<400).contains(rest.code) else {
                closeDataConnection()
                throw rest.error
            }
        }
        let reply: FTPReply
        do {
            reply = try await send("STOR", path)
        } catch {
            closeDataConnection()
            markUnusable()
            throw error
        }
        guard (100..<200).contains(reply.code) else {
            closeDataConnection()
            throw reply.error
        }
        openTransfer.withLock { $0 = true }
        defer {
            if openTransfer.withLock({ $0 }) {
                closeDataConnection()
                markUnusable()
                openTransfer.withLock { $0 = false }
            }
        }
        guard let data = currentDataStream() else {
            throw URLError(.networkConnectionLost)
        }
        while let chunk = try await source() {
            try Task.checkCancellation()
            if !chunk.isEmpty {
                try await data.write(chunk)
            }
        }
        closeDataConnection()
        let done = try await finalReply()
        openTransfer.withLock { $0 = false }
        guard done.isPositive else { throw done.error }
    }

    func setModifiedTime(_ date: Date, at path: Data) async throws {
        try Self.validateCommandPath(path)
        guard capabilities.supportsSetModifiedTime else {
            throw URLError(.unsupportedURL, saying: "This server does not offer MFMT.")
        }
        if path.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        let stamp = Self.mfmtTimestamp(for: date)
        let reply = try await send("MFMT \(stamp)", path)
        guard reply.isPositive else { throw reply.error }
    }

    private static let mfmtCalendar = Calendar(identifier: .gregorian)

    private static func mfmtTimestamp(for date: Date) -> String {
        var calendar = mfmtCalendar
        calendar.timeZone = .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d%02d%02d%02d",
            parts.year ?? 1970,
            parts.month ?? 1,
            parts.day ?? 1,
            parts.hour ?? 0,
            parts.minute ?? 0,
            parts.second ?? 0
        )
    }

    func read(_ deliver: (Data) throws -> Void) async throws {
        guard let data = currentDataStream() else {
            openTransfer.withLock { $0 = false }
            return
        }
        defer {
            if openTransfer.withLock({ $0 }) {
                // Exiting early leaves the control stream out of sync with the pending completion reply.
                closeDataConnection()
                markUnusable()
                openTransfer.withLock { $0 = false }
            }
        }
        do {
            while let part = try await data.read() {
                try Task.checkCancellation()
                try deliver(part)
            }
        } catch let error as URLError where error.code != .serverCertificateUntrusted {
            // Many servers drop a data connection without ending TLS. Their reply says whether all was sent.
            try Task.checkCancellation()
        }
        closeDataConnection()
        let reply = try await finalReply()
        openTransfer.withLock { $0 = false }
        guard reply.isPositive else { throw reply.error }
    }

    func availableSpace(at path: Data?) async throws -> Int64? {
        guard capabilities.supportsAvailableSpace else { return nil }
        if path?.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        let argument = path.flatMap { $0.isEmpty ? nil : $0 }
        let reply = try await send("AVBL", argument)
        if reply.code == 213 {
            return Int64(reply.text.trimmingCharacters(in: .whitespaces))
        }
        if [500, 502, 504].contains(reply.code) { return nil }
        throw reply.error
    }

    /// Moves the server's working directory back to the login directory learned from `PWD`.
    func returnToLoginDirectory() async throws {
        guard let loginDirectory else { return }
        guard currentDirectory != loginDirectory else { return }
        let reply = try await send("CWD", loginDirectory)
        guard reply.isPositive else {
            markUnusable()
            throw reply.error
        }
        currentDirectory = loginDirectory
    }

    /// Sends a command on the control connection and returns its reply.
    func sendCommand(_ command: String, _ path: Data? = nil) async throws -> FTPReply {
        try await send(command, path)
    }

    /// Rejects any path or filename containing CR, LF, or NUL before sending over FTP.
    static func validateCommandPath(_ path: Data) throws {
        guard path.allSatisfy({ $0 != 0x0D && $0 != 0x0A && $0 != 0x00 }) else {
            throw URLError(.badURL, saying: "FTP names cannot contain line breaks.")
        }
    }

    func listDirectory(at path: Data) async throws -> (path: Data, listing: FileListing) {
        try Self.validateCommandPath(path)
        if path.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        let target = path.isEmpty ? path : path.asDirectory
        guard case .directory(let resolved, let listing) = try await list(target) else {
            throw URLError(.badServerResponse)
        }
        return (resolved, listing)
    }

    func entryInfo(at path: Data, followLinks: Bool) async throws -> FileListing.Entry? {
        try Self.validateCommandPath(path)
        guard !path.isEmpty else {
            return FileListing.Entry(name: Data(), kind: .directory)
        }
        if path.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        if capabilities.listsFacts {
            let reply = try await send("MLST", path)
            if reply.isPositive {
                return FileListing.entry(mlstReply: reply.text, fallbackName: path)
            }
            if reply.isNotFound { return nil }
            if ![500, 501, 502, 504].contains(reply.code) {
                throw reply.error
            }
        }
        // Fallback for servers without MLST: list the parent folder and match the exact byte name.
        let slash = UInt8(ascii: "/")
        let trimmed = path.last == slash && path.count > 1 ? Data(path.dropLast()) : path
        let parent: Data
        let targetName: Data
        if let idx = trimmed.lastIndex(of: slash) {
            parent = idx == trimmed.startIndex ? Data([slash]) : Data(trimmed[...idx])
            targetName = Data(trimmed[trimmed.index(after: idx)...])
        } else {
            parent = Data()
            targetName = trimmed
        }
        let (_, listing) = try await listDirectory(at: parent)
        return listing.entries.first { $0.name == targetName }
    }

    func makeDirectory(at path: Data) async throws {
        try Self.validateCommandPath(path)
        if path.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        let reply = try await send("MKD", path)
        guard reply.isPositive else { throw reply.error }
    }

    func rename(from source: Data, to destination: Data, replaceExisting: Bool) async throws {
        try Self.validateCommandPath(source)
        try Self.validateCommandPath(destination)
        if source.first != UInt8(ascii: "/") || destination.first != UInt8(ascii: "/") {
            try await returnToLoginDirectory()
        }
        let fromReply = try await send("RNFR", source)
        guard (300..<400).contains(fromReply.code) else { throw fromReply.error }
        let toReply = try await send("RNTO", destination)
        guard toReply.isPositive else { throw toReply.error }
    }

    func removeFile(at path: Data) async throws {
        try Self.validateCommandPath(path)
        if path.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        let reply = try await send("DELE", path)
        guard reply.isPositive else { throw reply.error }
    }

    func removeDirectory(at path: Data) async throws {
        try Self.validateCommandPath(path)
        if path.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        let reply = try await send("RMD", path)
        guard reply.isPositive else { throw reply.error }
    }

    func setMode(_ mode: UInt16, at path: Data) async throws {
        try Self.validateCommandPath(path)
        guard capabilities.supportsChangePermissions else {
            throw URLError(.unsupportedURL, saying: "This server does not offer SITE CHMOD.")
        }
        if path.first != UInt8(ascii: "/") { try await returnToLoginDirectory() }
        let octal = String(format: "%04o", mode & 0o7777)
        let reply = try await send("SITE CHMOD \(octal)", path)
        guard reply.isPositive else { throw reply.error }
    }

    private func list(_ path: Data) async throws -> FileServerItem {
        let changedRelative = !path.isEmpty && path.first != UInt8(ascii: "/")
        if !path.isEmpty {
            let reply = try await send("CWD", path)
            guard reply.isPositive else { throw reply.error }
            currentDirectory = changedRelative ? nil : path
        }
        let listing = try await listCurrentDirectory()
        if changedRelative, loginDirectory == nil { markUnusable() }
        return .directory(path: path, listing)
    }

    private func listCurrentDirectory() async throws -> FileListing {
        try await openDataConnection()
        let reply: FTPReply
        do {
            reply = try await send(capabilities.listsFacts ? "MLSD" : "LIST")
        } catch {
            closeDataConnection()
            markUnusable()
            throw error
        }
        var listing = Data()
        if (100..<200).contains(reply.code) {
            openTransfer.withLock { $0 = true }
            try await read { listing.append($0) }
        } else {
            closeDataConnection()
            // Some servers refuse to list an empty directory.
            guard reply.isPositive || reply.code == 450 else { throw reply.error }
        }
        return capabilities.listsFacts ? FileListing(facts: listing) : FileListing(text: listing)
    }

    // MARK: Connections

    func close() {
        usable.withLock { $0 = false }
        openTransfer.withLock { $0 = false }
        let (control, data) = streams.withLock { state -> ((any ByteStream)?, (any ByteStream)?) in
            state.closed = true
            defer {
                state.control = nil
                state.data = nil
            }
            return (state.control, state.data)
        }
        data?.close()
        control?.close()
    }

    func quit() async {
        if isUsable {
            try? await control.write(Data("QUIT\r\n".utf8))
        }
        close()
    }

    private func markUnusable() {
        usable.withLock { $0 = false }
    }

    private func currentDataStream() -> (any ByteStream)? {
        streams.withLock { $0.data }
    }

    private func openDataConnection() async throws {
        var reply = try await send("EPSV")
        if reply.code != 229 { reply = try await send("PASV") }
        guard let port = reply.dataPort else { throw reply.error }
        let stream = try connect(
            address.host,
            port,
            address.service == .ftp ? .none : .tls(trust.dataConnection)
        )
        let shouldClose = streams.withLock { state -> Bool in
            if state.closed { return true }
            state.data = stream
            return false
        }
        if shouldClose {
            stream.close()
            throw CancellationError()
        }
    }

    private func closeDataConnection() {
        let data = streams.withLock { state -> (any ByteStream)? in
            defer { state.data = nil }
            return state.data
        }
        data?.close()
    }

    private func send(_ command: String, _ path: Data? = nil) async throws -> FTPReply {
        try Self.validateCommandPath(Data(command.utf8))
        if let path { try Self.validateCommandPath(path) }
        var line = Data(command.utf8)
        if let path { line += Data(" ".utf8) + path }
        do {
            try await control.write(line + Data("\r\n".utf8))
            return try await nextReply()
        } catch {
            markUnusable()
            throw error
        }
    }

    private func nextReply() async throws -> FTPReply {
        while true {
            try Task.checkCancellation()
            if let reply = FTPReply.next(in: &received) {
                // The server ends the connection on its own account.
                guard reply.code != 421 else {
                    markUnusable()
                    throw reply.error
                }
                return reply
            }
            guard let data = try await control.read() else {
                markUnusable()
                throw URLError(.networkConnectionLost)
            }
            received.append(data)
        }
    }

    /// The reply after any that only report progress.
    private func finalReply() async throws -> FTPReply {
        while true {
            let reply = try await nextReply()
            if reply.code >= 200 { return reply }
        }
    }
}
