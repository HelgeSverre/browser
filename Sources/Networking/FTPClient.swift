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

    private init(_ address: FileServerAddress, _ connect: @escaping StreamConnector) throws {
        self.address = address
        self.connect = connect
        let security: StreamSecurity =
            switch address.service {
            case .ftps: .tls
            case .ftpes: .explicitTLS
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
        over connect: @escaping StreamConnector
    ) async throws -> FTPClient {
        let client = try FTPClient(address, connect)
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
        } catch is URLError {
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
        let stream = try connect(address.host, port, address.service == .ftp ? .none : .tls)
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
