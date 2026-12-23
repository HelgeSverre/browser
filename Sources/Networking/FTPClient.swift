import Foundation

/// FTP by RFC 959, with the data connections of RFC 2428 and the TLS of RFC 4217. The client opens every data
/// connection (passive mode).
final class FTPClient: FileServerClient {
    private let address: FileServerAddress
    private let connect: StreamConnector
    private let control: any ByteStream
    private var received = Data()
    private var data: (any ByteStream)?
    private var listsFacts = false

    private init(_ address: FileServerAddress, _ connect: @escaping StreamConnector) throws {
        self.address = address
        self.connect = connect
        let security: StreamSecurity =
            switch address.service {
            case .ftps: .tls
            case .ftpes: .explicitTLS
            default: .none
            }
        control = try connect(address.host, address.port, security)
    }

    deinit {
        data?.close()
        control.close()
    }

    static func logIn(
        to address: FileServerAddress,
        as login: ServerLogin,
        over connect: @escaping StreamConnector
    ) async throws -> FTPClient {
        let client = try FTPClient(address, connect)
        try await client.logIn(login)
        return client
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
                saying: reply.text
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
        listsFacts =
            features.isPositive
            && features.text.split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("MLST")
            }
        let binary = try await send("TYPE I")
        guard binary.isPositive else { throw binary.error }
    }

    // MARK: Files

    func open(_ path: Data) async throws -> FileServerItem {
        if path.isEmpty || path.last == UInt8(ascii: "/") { return try await list(path) }
        let size = try await send("SIZE", path)
        try await openDataConnection()
        let reply = try await send("RETR", path)
        if (100..<200).contains(reply.code) {
            return .file(size: size.code == 213 ? Int64(size.text.trimmingCharacters(in: .whitespaces)) : nil)
        }
        closeDataConnection()
        // A link or a typed address may name a directory without the slash.
        guard try await send("CWD", path).isPositive else { throw reply.error }
        return .directory(path: path.asDirectory, try await listCurrentDirectory())
    }

    func read(_ deliver: (Data) throws -> Void) async throws {
        guard let data else { return }
        do {
            while let part = try await data.read() { try deliver(part) }
        } catch is URLError {
            // Many servers drop a data connection without ending TLS. Their reply says whether all was sent.
            try Task.checkCancellation()
        }
        closeDataConnection()
        let reply = try await finalReply()
        guard reply.isPositive else { throw reply.error }
    }

    private func list(_ path: Data) async throws -> FileServerItem {
        if !path.isEmpty {
            let reply = try await send("CWD", path)
            guard reply.isPositive else { throw reply.error }
        }
        return .directory(path: path, try await listCurrentDirectory())
    }

    private func listCurrentDirectory() async throws -> FileListing {
        try await openDataConnection()
        let reply = try await send(listsFacts ? "MLSD" : "LIST")
        var listing = Data()
        if (100..<200).contains(reply.code) {
            try await read { listing.append($0) }
        } else {
            closeDataConnection()
            // Some servers refuse to list an empty directory.
            guard reply.isPositive || reply.code == 450 else { throw reply.error }
        }
        return listsFacts ? FileListing(facts: listing) : FileListing(text: listing)
    }

    // MARK: Connections

    private func openDataConnection() async throws {
        var reply = try await send("EPSV")
        if reply.code != 229 { reply = try await send("PASV") }
        guard let port = reply.dataPort else { throw reply.error }
        data = try connect(address.host, port, address.service == .ftp ? .none : .tls)
    }

    private func closeDataConnection() {
        data?.close()
        data = nil
    }

    private func send(_ command: String, _ path: Data? = nil) async throws -> FTPReply {
        var line = Data(command.utf8)
        if let path { line += Data(" ".utf8) + path }
        try await control.write(line + Data("\r\n".utf8))
        return try await nextReply()
    }

    private func nextReply() async throws -> FTPReply {
        while true {
            if let reply = FTPReply.next(in: &received) {
                // The server ends the connection on its own account.
                guard reply.code != 421 else { throw reply.error }
                return reply
            }
            guard let data = try await control.read() else { throw URLError(.networkConnectionLost) }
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
