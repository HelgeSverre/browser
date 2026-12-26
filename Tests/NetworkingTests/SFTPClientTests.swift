import CryptoKit
import Foundation
import Testing

@testable import Networking

struct SFTPClientTests {
    private static let login = ServerLogin(user: "name", password: "secret")

    private func logIn(to server: SSHServer, as login: ServerLogin = login) async throws -> SFTPClient {
        let address = try #require(URL(string: "sftp://example.test").flatMap(FileServerAddress.init))
        return try await SFTPClient.logIn(to: address, as: login) { _, _, _ in server }
    }

    @Test(arguments: ["password", "keyboard-interactive"])
    func aFileArrivesWholeWhileTheServerChangesItsKeys(method: String) async throws {
        // More than one round of requests, and not a multiple of their size.
        let file = Data((0..<3_000_001).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let server = SSHServer(login: Self.login, method: method, file: file)
        let client = try await logIn(to: server)
        guard case .file(let size) = try await client.open(Data("/file".utf8)) else {
            Issue.record("Expected a file")
            return
        }
        #expect(size == Int64(file.count))
        var received = Data()
        try await client.read { received.append($0) }
        #expect(received == file)
        #expect(server.keyExchanges == 2)
    }

    @Test func theLoginDirectoryIsListedUnderItsFullPath() async throws {
        let server = SSHServer(login: Self.login, file: Data())
        guard case .directory(let path, let listing) = try await logIn(to: server).open(Data()) else {
            Issue.record("Expected a directory")
            return
        }
        #expect(path == Data("/home/".utf8))
        #expect(listing.entries.map(\.name) == [Data("file".utf8), Data("sub".utf8)])
        #expect(listing.entries.map(\.kind) == [.file, .directory])
        #expect(listing.entries.allSatisfy { $0.modified == .instant(Date(timeIntervalSince1970: 60)) })
        #expect(listing.entries.map(\.mode) == [0o644, 0o755])
        // Only the line for people has names. The numbers stand in when a server leaves it out.
        #expect(listing.entries.map(\.owner) == ["owner", "501"])
        #expect(listing.entries.map(\.group) == ["group", "20"])
        // The protocol reports no rights, and the mode does not decide them.
        #expect(listing.entries.allSatisfy { $0.access == .unknown })
    }

    @Test func aWrongPasswordAndAMissingFileAreToldApart() async throws {
        let wrong = await #expect(throws: URLError.self) {
            try await logIn(
                to: SSHServer(login: Self.login, file: Data()),
                as: ServerLogin(user: "name", password: "wrong")
            )
        }
        #expect(wrong?.code == .userAuthenticationRequired)
        let client = try await logIn(to: SSHServer(login: Self.login, file: Data()))
        let missing = await #expect(throws: URLError.self) { try await client.open(Data("/none".utf8)) }
        #expect(missing?.code == .fileDoesNotExist && missing?.localizedDescription == "Not here")
    }

    @Test func versionExtensionsHandlesAndSpaceQueryWorkAcrossReusedConnection() async throws {
        let file = Data("hello world".utf8)
        let server = SSHServer(
            login: Self.login,
            file: file,
            extensions: [
                "posix-rename@openssh.com": "1",
                "statvfs@openssh.com": "2",
                "copy-data": "1",
            ],
            availableSpace: (fragmentSize: 4096, availableBlocks: 1000)
        )
        let client = try await logIn(to: server)
        #expect(client.capabilities.sftpVersion == 3)
        #expect(client.capabilities.supportsPosixRename)
        #expect(client.capabilities.supportsAvailableSpace)
        #expect(client.capabilities.supportsCopyData)
        #expect(client.capabilities.hasExtension("posix-rename@openssh.com"))

        // Opening three directories on one connection logs in once and closes each handle.
        for _ in 0..<3 {
            guard case .directory(let path, _) = try await client.open(Data()) else {
                Issue.record("Expected a directory")
                return
            }
            #expect(path == Data("/home/".utf8))
        }
        #expect(server.closedHandles.count == 3)
        #expect(try await client.availableSpace(at: Data("/home".utf8)) == 4_096_000)

        // Reading a file and throwing early from the consumer still sends SSH_FXP_CLOSE.
        guard case .file = try await client.open(Data("/file".utf8)) else {
            Issue.record("Expected a file")
            return
        }
        struct Stop: Error {}
        await #expect(throws: Stop.self) {
            try await client.read { _ in throw Stop() }
        }
        #expect(server.closedHandles.count == 4)
        #expect(client.isUsable)

        // A directory read error also closes its handle without poisoning the connection.
        server.failNextReadDir = (3, "Denied")
        await #expect(throws: URLError.self) { _ = try await client.open(Data()) }
        #expect(server.closedHandles.count == 5)
        #expect(client.isUsable)
    }

    @Test func poolReusesSFTPConnectionReconnectsOnDropAndIsolatesAccounts() async throws {
        let serverState = SSHPoolHarness()
        let poolA = FileServerPool(connect: serverState.connect)
        let poolB = FileServerPool(connect: serverState.connect)
        let address = try #require(URL(string: "sftp://example.test").flatMap(FileServerAddress.init))
        let alice = ServerLogin(user: "alice", password: "one")
        let bob = ServerLogin(user: "bob", password: "two")

        for _ in 0..<3 {
            let result = try await poolA.list(address, login: alice)
            #expect(result.path == Data("/home/".utf8))
        }
        #expect(serverState.loginCount == 1)

        // Dropped idle connection reconnects transparently on the next read.
        serverState.dropAll()
        let afterDrop = try await poolA.list(address, login: alice)
        #expect(afterDrop.path == Data("/home/".utf8))
        #expect(serverState.loginCount == 2)

        // Second account gets its own connection.
        _ = try await poolA.list(address, login: bob)
        #expect(serverState.loginCount == 3)
        #expect(await poolA.openConnectionCount() == 2)

        // A separate pool (different BrowserSession) shares no connection.
        _ = try await poolB.list(address, login: alice)
        #expect(serverState.loginCount == 4)

        // Mutating command failing due to dropped connection is never retried automatically.
        let calls = Counter()
        serverState.dropNextStatOnActive()
        await #expect(throws: URLError.self) {
            try await poolA.withWrite(for: address, login: alice) { client in
                calls.increment()
                _ = try await client.open(Data("/file".utf8))
            }
        }
        #expect(calls.value == 1)

        // Cancelled SFTP command closes/discards the connection so the next command succeeds cleanly.
        let cancelled = Task {
            try await poolA.withRead(for: address, login: alice) { client in
                withUnsafeCurrentTask { $0?.cancel() }
                return try await client.open(Data())
            }
        }
        _ = try? await cancelled.value
        let recovered = try await poolA.list(address, login: alice)
        #expect(recovered.path == Data("/home/".utf8))
    }
}

private final class Counter: @unchecked Sendable {
    private var count = 0
    var value: Int { count }
    func increment() { count += 1 }
}

private final class SSHPoolHarness: @unchecked Sendable {
    private(set) var loginCount = 0
    private var servers: [SSHServer] = []

    var connect: StreamConnector {
        { _, _, _ in
            self.loginCount += 1
            let server = SSHServer(
                login: ServerLogin(user: "alice", password: "one"),
                file: Data("data".utf8),
                acceptAnyLogin: true
            )
            self.servers.append(server)
            return server
        }
    }

    func dropAll() {
        for server in servers { server.close() }
    }

    func dropNextStatOnActive() {
        for server in servers { server.dropNextStat() }
    }
}

/// An SSH server with one file and one directory. It answers each write at once, so a read never waits.
private final class SSHServer: ByteStream, @unchecked Sendable {
    private static let version = "SSH-2.0-Test"

    private(set) var keyExchanges = 0
    private(set) var closedHandles: [Data] = []
    var failNextReadDir: (UInt32, String)?
    private let login: ServerLogin
    private let method: String
    private let file: Data
    private let extensions: [String: String]
    private let availableSpace: (fragmentSize: UInt64, availableBlocks: UInt64)?
    private let acceptAnyLogin: Bool
    private var dropOnNextStat: Bool
    private var closed = false
    private var handleSequence = 0

    private var input = Data()
    private var output = Data("A line before the version\r\n\(version)\r\n".utf8)
    private var clientVersion: Data?
    private var ourOffer = Data()
    private var theirOffer = Data()
    private var identifier = Data()
    private var incoming: SSHCipher?
    private var outgoing: SSHCipher?
    private var nextIncoming: SSHCipher?
    /// Messages that wait for the end of a key exchange.
    private var held: [Data]?
    private var channelInput = Data()
    private var listedHandles: Set<Data> = []

    init(
        login: ServerLogin,
        method: String = "password",
        file: Data,
        extensions: [String: String] = [:],
        availableSpace: (fragmentSize: UInt64, availableBlocks: UInt64)? = nil,
        acceptAnyLogin: Bool = false,
        dropOnNextStat: Bool = false
    ) {
        self.login = login
        self.method = method
        self.file = file
        self.extensions = extensions
        self.availableSpace = availableSpace
        self.acceptAnyLogin = acceptAnyLogin
        self.dropOnNextStat = dropOnNextStat
    }

    func close() {
        closed = true
        output = Data()
    }

    func dropNextStat() {
        dropOnNextStat = true
    }

    func read() async throws -> Data? {
        if closed { return nil }
        defer { output = Data() }
        return output.isEmpty ? nil : output
    }

    func write(_ data: Data) async throws {
        if closed { throw URLError(.networkConnectionLost) }
        input.append(data)
        if clientVersion == nil, let end = input.firstIndex(of: 0x0A) {
            clientVersion = Data(input[..<end].dropLast())
            input = Data(input[input.index(after: end)...])
            offerKeys()
        }
        while clientVersion != nil, let payload = try nextPacket() {
            var body = SSHReader(payload.dropFirst())
            try answer(SSHMessage(rawValue: payload[0]), &body, payload)
        }
    }

    // MARK: Transport

    private func nextPacket() throws -> Data? {
        guard input.count >= 4 else { return nil }
        let prefix = Data(input.prefix(4))
        var header = SSHReader(prefix)
        let size = Int(try header.uint32()) + (incoming == nil ? 0 : SSHCipher.tagSize)
        guard input.count >= 4 + size else { return nil }
        var body = Data(input.dropFirst(4).prefix(size))
        input = Data(input.dropFirst(4 + size))
        body = try incoming?.open(body, length: prefix) ?? body
        return Data(body.dropFirst().dropLast(Int(body[body.startIndex])))
    }

    private func send(_ message: SSHWriter, duringKeyExchange: Bool = false) throws {
        if held != nil, !duringKeyExchange {
            held?.append(message.data)
        } else {
            try send(message.data)
        }
    }

    private func send(_ payload: Data) throws {
        var padding = 4
        while (1 + payload.count + padding + (outgoing == nil ? 4 : 0)) % 16 != 0 { padding += 1 }
        let body = Data([UInt8(padding)]) + payload + Data(count: padding)
        var length = SSHWriter()
        length.uint32(UInt32(body.count))
        output += length.data + (try outgoing?.seal(body, length: length.data) ?? body)
    }

    private func offerKeys() {
        var offer = SSHWriter(.keyExchangeInit)
        for _ in 0..<16 { offer.byte(0) }
        let cipher = ["other", "aes128-gcm@openssh.com"]
        for names in [
            ["curve25519-sha256"], ["ssh-ed25519"], cipher, cipher, [], [], ["none"], ["none"], [], [],
        ] { offer.names(names) }
        offer.bool(false)
        offer.uint32(0)
        ourOffer = offer.data
        try? send(offer.data)
        held = []
    }

    private func exchangeKeys(with theirPoint: Data) throws {
        keyExchanges += 1
        let key = Curve25519.KeyAgreement.PrivateKey()
        let ourPoint = key.publicKey.rawRepresentation
        let hostKey = Data("key".utf8)
        var reply = SSHWriter(.keyExchangeECDHReply)
        for part in [hostKey, ourPoint, Data("signature".utf8)] { reply.string(part) }
        try send(reply, duringKeyExchange: true)
        try send(SSHWriter(.newKeys), duringKeyExchange: true)

        let secret = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirPoint))
        var transcript = SSHWriter()
        for part in [
            clientVersion ?? Data(), Data(Self.version.utf8), theirOffer, ourOffer, hostKey, theirPoint,
            ourPoint,
        ] { transcript.string(part) }
        var shared = SSHWriter()
        shared.number(secret.withUnsafeBytes { Data($0) })
        let hash = Data(SHA256.hash(data: transcript.data + shared.data))
        if identifier.isEmpty { identifier = hash }
        func derive(_ letter: String, _ size: Int) -> Data {
            Data(SHA256.hash(data: shared.data + hash + Data(letter.utf8) + identifier)).prefix(size)
        }
        outgoing = SSHCipher(key: derive("D", 16), nonce: derive("B", 12))
        nextIncoming = SSHCipher(key: derive("C", 16), nonce: derive("A", 12))
    }

    // MARK: Messages

    private func answer(_ kind: SSHMessage?, _ body: inout SSHReader, _ payload: Data) throws {
        switch kind {
        case .keyExchangeInit: theirOffer = payload
        case .keyExchangeECDHInit: try exchangeKeys(with: body.string())
        case .newKeys:
            incoming = nextIncoming
            let waiting = held ?? []
            held = nil
            for message in waiting { try send(message) }
        case .serviceRequest:
            var accept = SSHWriter(.serviceAccept)
            accept.string(try body.string())
            try send(accept)
        case .userAuthRequest:
            let user = try body.text()
            _ = try body.string()
            switch try body.text() {
            case "password" where method == "password":
                _ = try body.bool()
                let password = try body.text()
                try finishLogin(acceptAnyLogin || (user == login.user && password == login.password))
            case "keyboard-interactive" where method == "keyboard-interactive":
                var question = SSHWriter(.userAuthInfoRequest)
                for _ in 0..<3 { question.string("") }
                question.uint32(1)
                question.string("Password:")
                question.bool(false)
                try send(question)
            default: try finishLogin(false)
            }
        case .userAuthInfoResponse:
            _ = try body.uint32()
            try finishLogin(body.text() == login.password)
        case .channelOpen:
            var confirmation = SSHWriter(.channelOpenConfirmation)
            for number: UInt32 in [0, 7, 1 << 20, 1 << 15] { confirmation.uint32(number) }
            try send(confirmation)
        case .channelRequest:
            var success = SSHWriter(.channelSuccess)
            success.uint32(0)
            try send(success)
        case .channelData:
            _ = try body.uint32()
            channelInput += try body.string()
            while channelInput.count >= 4 {
                var reader = SSHReader(channelInput)
                let size = Int(try reader.uint32())
                guard channelInput.count >= 4 + size else { return }
                var request = SSHReader(try reader.take(size))
                channelInput = Data(channelInput.dropFirst(4 + size))
                try serve(&request)
            }
        default: break
        }
    }

    private func finishLogin(_ isRight: Bool) throws {
        var reply = SSHWriter(isRight ? .userAuthSuccess : .userAuthFailure)
        if !isRight {
            reply.names([method])
            reply.bool(false)
        }
        try send(reply)
    }

    // MARK: Files

    private func serve(_ request: inout SSHReader) throws {
        let kind = try request.byte()
        let number = try request.uint32()
        func reply(_ kind: UInt8, _ write: (inout SSHWriter) -> Void) throws {
            var packet = SSHWriter()
            packet.byte(kind)
            packet.uint32(number)
            write(&packet)
            // The packet starts with its length, and the message with that of the whole.
            var framed = SSHWriter()
            framed.string(packet.data)
            var message = SSHWriter(.channelData)
            message.uint32(0)
            message.string(framed.data)
            try send(message)
        }
        func fail(_ code: UInt32, _ text: String) throws {
            try reply(101) {
                $0.uint32(code)
                $0.string(text)
                $0.string("")
            }
        }
        func attributes(_ writer: inout SSHWriter, isDirectory: Bool) {
            writer.uint32(1 | 2 | 4 | 8)
            writer.uint64(isDirectory ? 0 : UInt64(file.count))
            writer.uint32(501)
            writer.uint32(20)
            writer.uint32(isDirectory ? 0o040755 : 0o100644)
            writer.uint32(60)
            writer.uint32(60)
        }
        switch kind {
        case 1:
            // The number is the version, followed by optional extension name/data pairs.
            try reply(2) { writer in
                for (name, value) in extensions.sorted(by: { $0.key < $1.key }) {
                    writer.string(name)
                    writer.string(value)
                }
            }
        case 4:
            let handle = try request.string()
            closedHandles.append(handle)
            listedHandles.remove(handle)
            try fail(0, "OK")
        case 16:
            try reply(104) {
                $0.uint32(1)
                $0.string("/home")
                $0.string("")
                $0.uint32(0)
            }
        case 17:
            if dropOnNextStat {
                dropOnNextStat = false
                close()
                throw URLError(.networkConnectionLost)
            }
            let path = try request.text()
            guard path == "/file" || path == "/home" else { return try fail(2, "Not here") }
            try reply(105) { attributes(&$0, isDirectory: path == "/home") }
        case 3:
            handleSequence += 1
            let handle = Data("file-\(handleSequence)".utf8)
            try reply(102) { $0.string(handle) }
            offerKeys()
        case 11:
            handleSequence += 1
            let handle = Data("dir-\(handleSequence)".utf8)
            try reply(102) { $0.string(handle) }
        case 12:
            let handle = try request.string()
            if let failure = failNextReadDir {
                failNextReadDir = nil
                return try fail(failure.0, failure.1)
            }
            guard listedHandles.insert(handle).inserted else { return try fail(1, "End") }
            try reply(104) {
                $0.uint32(2)
                for name in ["file", "sub"] {
                    $0.string(name)
                    $0.string(name == "file" ? "-rw-r--r-- 1 owner group 0 Jan 1 1970 file" : "")
                    attributes(&$0, isDirectory: name == "sub")
                }
            }
        case 5:
            _ = try request.string()
            let start = Int(try request.uint64())
            let count = Int(try request.uint32())
            guard start < file.count else { return try fail(1, "End") }
            // A server may send less than was asked for.
            let part = file.dropFirst(start).prefix(min(count, 30_000))
            try reply(103) { $0.string(part) }
        case 200:
            let name = try request.text()
            guard name == "statvfs@openssh.com", let space = availableSpace else {
                return try fail(8, "Unsupported")
            }
            try reply(201) { writer in
                writer.uint64(4096)  // f_bsize
                writer.uint64(space.fragmentSize)  // f_frsize
                writer.uint64(10_000)  // f_blocks
                writer.uint64(space.availableBlocks)  // f_bfree
                writer.uint64(space.availableBlocks)  // f_bavail
                for _ in 0..<6 { writer.uint64(0) }
            }
        default: try fail(0, "")
        }
    }
}
